//
//  UpdateManager.swift
//  DualStream
//
//  Gestionnaire central des mises à jour logicielles via GitHub Releases
//  avec détection automatique, notifications natives et auto-installation atomique.
//

import AppKit
import Combine
import Foundation
import SwiftUI
import UserNotifications

public enum UpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(version: String)
    case updateAvailable(version: String, notes: String, downloadUrl: URL?)
    case downloading(progress: Double)
    case readyToRestart(version: String)
    case installing
    case error(message: String)

    public var hasUpdateAvailable: Bool {
        switch self {
        case .updateAvailable, .readyToRestart:
            return true
        default:
            return false
        }
    }

    public static func == (lhs: UpdateState, rhs: UpdateState) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.checking, .checking), (.installing, .installing):
            return true
        case (.upToDate(let v1), .upToDate(let v2)):
            return v1 == v2
        case (.updateAvailable(let v1, _, _), .updateAvailable(let v2, _, _)):
            return v1 == v2
        case (.downloading(let p1), .downloading(let p2)):
            return abs(p1 - p2) < 0.001
        case (.readyToRestart(let v1), .readyToRestart(let v2)):
            return v1 == v2
        case (.error(let m1), .error(let m2)):
            return m1 == m2
        default:
            return false
        }
    }
}

@MainActor
public final class UpdateManager: NSObject, ObservableObject {
    public static let shared = UpdateManager()

    public static let repoOwner = "Nadhir-BM"
    public static let repoName = "DualStream"

    private static let autoCheckKey = "DualStreamAutoCheckUpdates"
    private static let lastCheckDateKey = "DualStreamLastUpdateCheckDate"
    private static let lastInstalledVersionKey = "DualStreamLastInstalledVersion"

    @Published public private(set) var state: UpdateState = .idle
    @Published public private(set) var lastChecked: Date? {
        didSet {
            if let lastChecked {
                UserDefaults.standard.set(lastChecked, forKey: Self.lastCheckDateKey)
            }
        }
    }
    @Published public var autoCheckEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoCheckEnabled, forKey: Self.autoCheckKey)
        }
    }

    private var activeDownloadTask: URLSessionDownloadTask?
    private var downloadObservation: NSKeyValueObservation?
    private var pendingApiAssetUrl: URL?
    private var pendingAssetExtension: String = "dmg"
    private var notificationDelegateProxy: UpdateNotificationDelegateProxy?
    private var stagedUpdateContext: (tempDir: URL, newAppURL: URL, targetAppPath: String)?
    private var stagedUpdateVersion: String?
    private var periodicTimer: Timer?
    private var isCheckingInProgress = false

    override private init() {
        if UserDefaults.standard.object(forKey: Self.autoCheckKey) == nil {
            self.autoCheckEnabled = true
        } else {
            self.autoCheckEnabled = UserDefaults.standard.bool(forKey: Self.autoCheckKey)
        }
        self.lastChecked = UserDefaults.standard.object(forKey: Self.lastCheckDateKey) as? Date
        super.init()

        let current = currentAppVersion
        // The running bundle is the source of truth. (Older builds recorded the new version before
        // installing it; if that install failed, the record was ahead of reality.)
        UserDefaults.standard.set(current, forKey: Self.lastInstalledVersionKey)

        setupNotifications()
        scheduleAutomaticChecks()
    }

    // MARK: - Notifications macOS

    private func setupNotifications() {
        let proxy = UpdateNotificationDelegateProxy { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleNotificationClick()
            }
        }
        self.notificationDelegateProxy = proxy
        let center = UNUserNotificationCenter.current()
        center.delegate = proxy
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func handleNotificationClick() {
        if case .readyToRestart = state {
            applyUpdateAndRelaunch()
        } else if case .updateAvailable = state {
            downloadAndInstall()
        }
    }

    private func sendNotification(identifier: String, title: String, subtitle: String? = nil, body: String) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        if let subtitle = subtitle {
            content.subtitle = subtitle
        }
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.add(request) { error in
            if let error = error {
                NSLog("DualStream UpdateManager notification error: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Planification des vérifications automatiques

    private func scheduleAutomaticChecks() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard let self = self, self.autoCheckEnabled else { return }
            self.checkForUpdates(manual: false)
        }

        periodicTimer = Timer.scheduledTimer(withTimeInterval: 43200, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.autoCheckEnabled else { return }
                self.checkForUpdates(manual: false)
            }
        }
    }

    // MARK: - Comparaison sémantique des versions

    public nonisolated static func normalizeVersionComponents(_ version: String) -> [Int] {
        let cleaned = version
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV. \t\n"))
            .split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map(String.init) ?? ""
        var parts = cleaned.split(separator: ".").map { Int($0) ?? 0 }
        while parts.count < 3 {
            parts.append(0)
        }
        return parts
    }

    public nonisolated static func isRemoteVersionNewer(_ remote: String, than local: String) -> Bool {
        let remoteParts = normalizeVersionComponents(remote)
        let localParts = normalizeVersionComponents(local)
        let count = max(remoteParts.count, localParts.count)
        for i in 0..<count {
            let r = i < remoteParts.count ? remoteParts[i] : 0
            let l = i < localParts.count ? localParts[i] : 0
            if r > l { return true }
            if r < l { return false }
        }
        return false
    }

    // MARK: - Vérification des mises à jour

    public func checkForUpdates(manual: Bool = false) {
        guard !isCheckingInProgress else { return }
        switch state {
        case .checking, .downloading, .installing:
            return
        case .readyToRestart where !manual:
            return
        default:
            break
        }

        isCheckingInProgress = true
        if manual {
            state = .checking
        }

        Task {
            await performCheck(manual: manual)
        }
    }

    public static var releasesPageURL: URL {
        URL(string: "https://github.com/\(repoOwner)/\(repoName)/releases/latest")!
    }

    private func fetchLatestRelease() async throws -> [String: Any]? {
        // 1. GitHub Releases API first: always up to date the moment a release is published.
        //    (The raw.githubusercontent.com CDN can keep serving an old version.json for a long time,
        //    which made the app wrongly report "up to date".)
        let apiEndpoints = [
            "https://api.github.com/repos/\(Self.repoOwner)/\(Self.repoName)/releases/latest",
            "https://api.github.com/repos/\(Self.repoOwner)/\(Self.repoName)/releases?per_page=1"
        ]

        var lastHttpCode: Int = 0

        for endpoint in apiEndpoints {
            guard let url = URL(string: endpoint) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 8
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("DualStream/\(currentAppVersion) (macOS)", forHTTPHeaderField: "User-Agent")
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

            for attempt in 1...2 {
                do {
                    let (data, response) = try await URLSession.shared.data(for: request)
                    guard let httpResponse = response as? HTTPURLResponse else { continue }
                    lastHttpCode = httpResponse.statusCode

                    if httpResponse.statusCode == 200 {
                        if let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                           let tag = dict["tag_name"] as? String, !tag.isEmpty {
                            return dict
                        } else if let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
                                  let first = arr.first,
                                  let tag = first["tag_name"] as? String, !tag.isEmpty {
                            return first
                        }
                    }
                } catch {
                    // Nouvel essai après court délai
                }

                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                }
            }
        }

        // 2. Fallback (API quota exceeded / blocked): version.json on the repo, with a cache-buster.
        let buster = Int(Date().timeIntervalSince1970)
        let rawEndpoints = [
            "https://raw.githubusercontent.com/\(Self.repoOwner)/\(Self.repoName)/main/version.json?t=\(buster)",
            "https://github.com/\(Self.repoOwner)/\(Self.repoName)/raw/main/version.json?t=\(buster)"
        ]

        for rawEndpoint in rawEndpoints {
            guard let rawUrl = URL(string: rawEndpoint) else { continue }
            var rawReq = URLRequest(url: rawUrl)
            rawReq.timeoutInterval = 6
            rawReq.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            rawReq.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            rawReq.setValue("DualStream/\(currentAppVersion) (macOS)", forHTTPHeaderField: "User-Agent")

            if let (data, response) = try? await URLSession.shared.data(for: rawReq),
               let httpResponse = response as? HTTPURLResponse,
               (200...299).contains(httpResponse.statusCode),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let tag = json["tag_name"] as? String, !tag.isEmpty {
                return json
            }
        }

        if lastHttpCode > 0 {
            throw NSError(domain: "UpdateManager", code: lastHttpCode, userInfo: [
                NSLocalizedDescriptionKey: L("Serveur GitHub indisponible (code %ld).", Int(lastHttpCode))
            ])
        } else {
            throw NSError(domain: "UpdateManager", code: -1, userInfo: [
                NSLocalizedDescriptionKey: L("Impossible de joindre le serveur. Vérifiez votre connexion internet.")
            ])
        }
    }

    private func scheduleUpToDateDismiss(forVersion expectedVersion: String) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let self = self else { return }
            if case .upToDate(let version) = self.state, version == expectedVersion {
                self.state = .idle
            }
        }
    }

    private func clearUpdateNotifications(forVersion version: String) {
        let center = UNUserNotificationCenter.current()
        let identifiers = [
            "dualstream.update.available.\(version)",
            "dualstream.update.ready.\(version)"
        ]
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    private func performCheck(manual: Bool) async {
        defer { isCheckingInProgress = false }

        do {
            guard let json = try await fetchLatestRelease() else {
                let current = currentAppVersion
                lastChecked = Date()
                if manual {
                    state = .upToDate(version: current)
                    scheduleUpToDateDismiss(forVersion: current)
                } else {
                    state = .idle
                }
                return
            }

            guard let tagName = json["tag_name"] as? String else {
                state = manual ? .error(message: L("Données de version introuvables.")) : .idle
                return
            }

            let releaseNotes = (json["body"] as? String) ?? ""
            let htmlUrlString = (json["html_url"] as? String) ?? ""
            let htmlUrl = URL(string: htmlUrlString)

            var directAssetUrl: URL? = nil
            var directApiUrl: URL? = nil
            var detectedExt = "dmg"

            if let assets = json["assets"] as? [[String: Any]] {
                for asset in assets {
                    if let name = asset["name"] as? String,
                       name.hasSuffix(".dmg"),
                       let downloadStr = asset["browser_download_url"] as? String,
                       let u = URL(string: downloadStr) {
                        directAssetUrl = u
                        detectedExt = "dmg"
                        if let apiStr = asset["url"] as? String {
                            directApiUrl = URL(string: apiStr)
                        }
                        break
                    }
                }

                if directAssetUrl == nil {
                    for asset in assets {
                        if let name = asset["name"] as? String,
                           name.hasSuffix(".zip"),
                           let downloadStr = asset["browser_download_url"] as? String,
                           let u = URL(string: downloadStr) {
                            directAssetUrl = u
                            detectedExt = "zip"
                            if let apiStr = asset["url"] as? String {
                                directApiUrl = URL(string: apiStr)
                            }
                            break
                        }
                    }
                }
            }

            let currentVersion = currentAppVersion
            let cleanRemoteVersion = tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV. \t\n"))

            if directAssetUrl == nil {
                directAssetUrl = URL(string: "https://github.com/\(Self.repoOwner)/\(Self.repoName)/releases/download/v\(cleanRemoteVersion)/DualStream-v\(cleanRemoteVersion).dmg")
                detectedExt = "dmg"
            }

            self.pendingApiAssetUrl = directApiUrl
            self.pendingAssetExtension = detectedExt

            let isNewer = Self.isRemoteVersionNewer(cleanRemoteVersion, than: currentVersion)

            lastChecked = Date()

            if isNewer {
                let targetUrl = directAssetUrl ?? htmlUrl
                state = .updateAvailable(version: cleanRemoteVersion, notes: releaseNotes, downloadUrl: targetUrl)
                if !manual {
                    sendNotification(
                        identifier: "dualstream.update.available.\(cleanRemoteVersion)",
                        title: L("DualStream — Mise à jour disponible"),
                        subtitle: "Version \(cleanRemoteVersion)",
                        body: L("Une nouvelle version de DualStream est disponible. Cliquez pour mettre à jour.")
                    )
                }
            } else {
                clearUpdateNotifications(forVersion: cleanRemoteVersion)
                if manual {
                    state = .upToDate(version: currentVersion)
                    scheduleUpToDateDismiss(forVersion: currentVersion)
                } else {
                    state = .idle
                }
            }
        } catch {
            if manual {
                state = .error(message: error.localizedDescription)
            } else {
                state = .idle
            }
        }
    }

    public var currentAppVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    public var currentBuildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }

    // MARK: - Téléchargement et installation

    public func downloadAndInstall() {
        guard case .updateAvailable(let version, _, let downloadUrl) = state,
              let url = downloadUrl else {
            return
        }

        let ext = url.pathExtension.isEmpty ? self.pendingAssetExtension : url.pathExtension.lowercased()
        if ext != "dmg" && ext != "zip" {
            NSWorkspace.shared.open(url)
            return
        }

        state = .downloading(progress: 0.0)
        let fallbackApi = self.pendingApiAssetUrl
        startDownloadTask(targetUrl: url, isApiFallback: false, ext: ext, version: version, fallbackApiUrl: fallbackApi)
    }

    private func startDownloadTask(targetUrl: URL, isApiFallback: Bool, ext: String, version: String, fallbackApiUrl: URL?) {
        var request = URLRequest(url: targetUrl)
        request.setValue("DualStream-Updater/\(currentAppVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/octet-stream, application/x-apple-diskimage, application/zip, */*", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 90

        let session = URLSession(configuration: .default)
        let task = session.downloadTask(with: request) { [weak self] tempUrl, response, error in
            guard let self = self else { return }

            let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
            let isSuccessfulHttp = (200...299).contains(httpStatus)

            var validFile = false
            if let tempUrl = tempUrl, isSuccessfulHttp, error == nil {
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: tempUrl.path)[.size] as? Int64) ?? 0
                if fileSize >= 200_000 {
                    validFile = true
                }
            }

            if !validFile, !isApiFallback, let fallback = fallbackApiUrl, fallback != targetUrl {
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.startDownloadTask(targetUrl: fallback, isApiFallback: true, ext: ext, version: version, fallbackApiUrl: nil)
                }
                return
            }

            if let error = error {
                Task { @MainActor [weak self] in
                    self?.state = .error(message: L("Échec du téléchargement : %@", error.localizedDescription))
                }
                return
            }

            if !isSuccessfulHttp {
                Task { @MainActor [weak self] in
                    self?.state = .error(message: L("Erreur serveur GitHub (HTTP %ld).", Int(httpStatus)))
                }
                return
            }

            guard let tempUrl = tempUrl, validFile else {
                Task { @MainActor [weak self] in
                    self?.state = .error(message: L("L'archive téléchargée est incomplète."))
                }
                return
            }

            let fileManager = FileManager.default
            let workDir = fileManager.temporaryDirectory.appendingPathComponent("DualStreamUpdate-\(UUID().uuidString)")
            let localArchive = workDir.appendingPathComponent("update.\(ext)")

            do {
                try fileManager.createDirectory(at: workDir, withIntermediateDirectories: true)
                try fileManager.moveItem(at: tempUrl, to: localArchive)
            } catch {
                Task { @MainActor [weak self] in
                    self?.state = .error(message: L("Erreur de préparation : %@", error.localizedDescription))
                }
                return
            }

            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self = self else { return }
                await self.performInPlaceUpdate(archiveDest: localArchive, tempDir: workDir, fileExtension: ext, version: version)
            }
        }

        self.downloadObservation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            Task { @MainActor [weak self] in
                self?.state = .downloading(progress: progress.fractionCompleted)
            }
        }

        self.activeDownloadTask = task
        task.resume()
    }

    private nonisolated func performInPlaceUpdate(archiveDest: URL, tempDir: URL, fileExtension: String, version: String) async {
        let fileManager = FileManager.default
        let extractedAppDir = tempDir.appendingPathComponent("Extracted")

        do {
            try fileManager.createDirectory(at: extractedAppDir, withIntermediateDirectories: true)

            if fileExtension == "zip" {
                let ditto = Process()
                ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                ditto.arguments = ["-x", "-k", archiveDest.path, extractedAppDir.path]
                try ditto.run()
                ditto.waitUntilExit()
            } else if fileExtension == "dmg" {
                let mountPoint = tempDir.appendingPathComponent("MountPoint")
                try fileManager.createDirectory(at: mountPoint, withIntermediateDirectories: true)

                let hdiutil = Process()
                hdiutil.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                hdiutil.arguments = ["attach", archiveDest.path, "-mountpoint", mountPoint.path, "-nobrowse", "-readonly", "-quiet"]
                try hdiutil.run()
                hdiutil.waitUntilExit()

                let mountedApp = mountPoint.appendingPathComponent("DualStream.app")
                if fileManager.fileExists(atPath: mountedApp.path) {
                    let destApp = extractedAppDir.appendingPathComponent("DualStream.app")
                    let ditto = Process()
                    ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    ditto.arguments = [mountedApp.path, destApp.path]
                    try ditto.run()
                    ditto.waitUntilExit()
                }

                let detach = Process()
                detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                detach.arguments = ["detach", mountPoint.path, "-quiet"]
                try? detach.run()
                detach.waitUntilExit()
            }

            let finalNewAppURL = findAppBundle(in: extractedAppDir)

            guard let newAppURL = finalNewAppURL else {
                await MainActor.run {
                    self.state = .error(message: L("DualStream.app introuvable dans l'archive téléchargée."))
                }
                return
            }

            var targetPath = Bundle.main.bundleURL.path
            if targetPath.hasPrefix("/Volumes/") || targetPath.contains("DerivedData") || targetPath.contains("/var/folders/") || !fileManager.fileExists(atPath: targetPath) {
                targetPath = "/Applications/DualStream.app"
            }
            let finalTargetAppPath = targetPath

            await MainActor.run {
                self.stagedUpdateVersion = version
                self.stagedUpdateContext = (tempDir, newAppURL, finalTargetAppPath)
                self.state = .readyToRestart(version: version)
                self.sendNotification(
                    identifier: "dualstream.update.ready.\(version)",
                    title: L("DualStream — Prêt à redémarrer"),
                    subtitle: "Version \(version)",
                    body: L("La mise à jour a été téléchargée avec succès. Cliquez pour redémarrer.")
                )
            }
        } catch {
            await MainActor.run {
                self.state = .error(message: L("Erreur d'extraction : %@", error.localizedDescription))
            }
        }
    }

    private nonisolated func findAppBundle(in directory: URL) -> URL? {
        let fileManager = FileManager.default
        if let subpaths = try? fileManager.subpathsOfDirectory(atPath: directory.path) {
            for subpath in subpaths {
                if subpath.hasSuffix(".app") {
                    return directory.appendingPathComponent(subpath)
                }
            }
        }
        return nil
    }

    public func applyUpdateAndRelaunch() {
        guard let context = stagedUpdateContext else {
            state = .error(message: L("Aucune mise à jour prête à installer."))
            return
        }

        state = .installing

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let bundleID = Bundle.main.bundleIdentifier ?? "com.nadhir.dualstream"
        let scriptURL = context.tempDir.appendingPathComponent("relaunch.sh")
        let logDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DualStream", isDirectory: true)
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logPath = logDir.appendingPathComponent("updater.log").path
        let fallbackCopy = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads/DualStream.app").path

        let scriptContent = """
        #!/bin/bash
        exec > "\(logPath)" 2>&1
        set -x
        date

        PID=\(currentPID)
        NEW_APP="\(context.newAppURL.path)"
        TARGET_APP="\(context.targetAppPath)"
        STAGED_APP="${TARGET_APP%.app}.update-$$.app"
        OLD_APP="${TARGET_APP%.app}.old-$$.app"
        TEMP_DIR="\(context.tempDir.path)"
        BUNDLE_ID="\(bundleID)"
        FALLBACK="\(fallbackCopy)"

        # Wait (max 10 s) for DualStream to quit
        COUNT=0
        while kill -0 "$PID" 2>/dev/null; do
            sleep 0.2
            COUNT=$((COUNT + 1))
            if [ $COUNT -ge 50 ]; then
                kill -9 "$PID" 2>/dev/null || true
                break
            fi
        done

        /usr/bin/xattr -cr "$NEW_APP" 2>/dev/null || true

        install_failed() {
            echo "Installation impossible dans $TARGET_APP, copie dans $FALLBACK"
            rm -rf "$STAGED_APP" "$FALLBACK"
            /usr/bin/ditto "$NEW_APP" "$FALLBACK"
            /usr/bin/codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$FALLBACK" 2>/dev/null || true
            /usr/bin/osascript -e 'display dialog "La mise à jour automatique n’a pas pu remplacer DualStream dans Applications.\n\nLa nouvelle version a été placée dans votre dossier Téléchargements : glissez-la dans Applications pour remplacer l’ancienne." buttons {"OK"} default button 1 with title "DualStream"' 2>/dev/null || true
            /usr/bin/open -R "$FALLBACK"
            if [ -d "$OLD_APP" ] && [ ! -d "$TARGET_APP" ]; then mv "$OLD_APP" "$TARGET_APP"; fi
            rm -rf "$TEMP_DIR"
            exit 1
        }

        # 1. Copy the new version next to the old one (the old app is untouched if this fails)
        rm -rf "$STAGED_APP"
        /usr/bin/ditto "$NEW_APP" "$STAGED_APP" || install_failed
        /usr/bin/codesign --force --deep --sign - -r='designated => identifier "'"$BUNDLE_ID"'"' --identifier "$BUNDLE_ID" "$STAGED_APP" 2>/dev/null || true

        # 2. Swap
        if [ -d "$TARGET_APP" ]; then
            mv "$TARGET_APP" "$OLD_APP" || install_failed
        fi
        mv "$STAGED_APP" "$TARGET_APP" || install_failed
        rm -rf "$OLD_APP"

        /System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister -f -R -trusted "$TARGET_APP" 2>/dev/null || true

        sleep 0.5
        /usr/bin/open -n "$TARGET_APP" || /usr/bin/open "$TARGET_APP"

        rm -rf "$TEMP_DIR"
        echo "Mise à jour terminée"
        """

        do {
            try scriptContent.write(to: scriptURL, atomically: true, encoding: .utf8)

            let chmod = Process()
            chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
            chmod.arguments = ["+x", scriptURL.path]
            try chmod.run()
            chmod.waitUntilExit()

            // Double-fork through /bin/sh so the installer is re-parented to launchd and keeps
            // running after DualStream quits.
            let relaunchProcess = Process()
            relaunchProcess.executableURL = URL(fileURLWithPath: "/bin/sh")
            relaunchProcess.arguments = ["-c", "/usr/bin/nohup /bin/bash \"$0\" >/dev/null 2>&1 &", scriptURL.path]
            try relaunchProcess.run()
            relaunchProcess.waitUntilExit()

            NSApp.terminate(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                exit(0)
            }
        } catch {
            state = .error(message: L("Erreur lors du redémarrage : %@", error.localizedDescription))
        }
    }

    public func cancelDownload() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        downloadObservation = nil
        state = .idle
    }

    public func dismissCurrentState() {
        state = .idle
    }
}

private final class UpdateNotificationDelegateProxy: NSObject, UNUserNotificationCenterDelegate, Sendable {
    private let onOpen: @Sendable () -> Void

    init(onOpen: @escaping @Sendable () -> Void) {
        self.onOpen = onOpen
        super.init()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        onOpen()
        completionHandler()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }
}
