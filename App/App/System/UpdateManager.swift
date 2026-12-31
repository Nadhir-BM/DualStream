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
import Security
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

    /// Hook invoked right before terminating the app to apply a staged update (flushes settings, stops active session, restores AWDL).
    public var onBeforeTerminateForUpdate: (() -> Void)?

    @Published public private(set) var state: UpdateState = .idle
    @Published public private(set) var lastChecked: Date? {
        didSet {
            if let lastChecked {
                UserDefaults.standard.set(lastChecked, forKey: Self.lastCheckDateKey)
            }
        }
    }
    /// Notes of the latest GitHub release and its label ("1.0.6 (build 37)"), kept between launches so the
    /// Updates panel can show them even when the app is up to date or offline.
    @Published public private(set) var latestReleaseNotes: String {
        didSet { UserDefaults.standard.set(latestReleaseNotes, forKey: Self.latestNotesKey) }
    }
    @Published public private(set) var latestReleaseLabel: String {
        didSet { UserDefaults.standard.set(latestReleaseLabel, forKey: Self.latestLabelKey) }
    }
    private static let latestNotesKey = "DualStreamLatestReleaseNotes"
    private static let latestLabelKey = "DualStreamLatestReleaseLabel"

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
    private var periodicTimer: Timer?
    private var isCheckingInProgress = false

    override private init() {
        if UserDefaults.standard.object(forKey: Self.autoCheckKey) == nil {
            self.autoCheckEnabled = true
        } else {
            self.autoCheckEnabled = UserDefaults.standard.bool(forKey: Self.autoCheckKey)
        }
        self.lastChecked = UserDefaults.standard.object(forKey: Self.lastCheckDateKey) as? Date
        self.latestReleaseNotes = UserDefaults.standard.string(forKey: Self.latestNotesKey) ?? ""
        self.latestReleaseLabel = UserDefaults.standard.string(forKey: Self.latestLabelKey) ?? ""
        super.init()

        setupNotifications()
        scheduleAutomaticChecks()
    }

    // MARK: - Notifications macOS

    private func setupNotifications() {
        // Outside an app (tests), macOS refuses notifications with an exception.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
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
            try? await Task.sleep(nanoseconds: 1_200_000_000)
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

    public nonisolated static func isSameVersion(_ a: String, _ b: String) -> Bool {
        !isRemoteVersionNewer(a, than: b) && !isRemoteVersionNewer(b, than: a)
    }

    /// A release republished under the same version carries its build in its name, e.g. "DualStream v1.0.6 (build 30)".
    public nonisolated static func remoteBuild(fromReleaseName name: String?) -> Int? {
        guard let name,
              let range = name.range(of: #"build\s*(\d+)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return Int(name[range].filter(\.isNumber))
    }

    public nonisolated static func isRemoteBuildNewer(releaseName: String?, than localBuild: Int) -> Bool {
        guard let remote = remoteBuild(fromReleaseName: releaseName) else { return false }
        return remote > localBuild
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
                NSLocalizedDescriptionKey: L("GitHub ne répond pas pour le moment (code %ld).", Int(lastHttpCode))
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
                state = manual ? .error(message: L("GitHub n'a donné aucune information sur la version.")) : .idle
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
                || (Self.isSameVersion(cleanRemoteVersion, currentVersion)
                    && Self.isRemoteBuildNewer(releaseName: json["name"] as? String, than: currentAppBuild))

            lastChecked = Date()
            // Shown everywhere (settings, banner, notifications) so a newer build of the same version is visible as such.
            let remoteLabel = Self.versionLabel(cleanRemoteVersion, build: Self.remoteBuild(fromReleaseName: json["name"] as? String))
            if !releaseNotes.isEmpty {
                latestReleaseNotes = releaseNotes
                latestReleaseLabel = remoteLabel
            }

            if isNewer {
                let targetUrl = directAssetUrl ?? htmlUrl
                state = .updateAvailable(version: remoteLabel, notes: releaseNotes, downloadUrl: targetUrl)
                if !manual {
                    sendNotification(
                        identifier: "dualstream.update.available.\(remoteLabel)",
                        title: L("Mise à jour disponible"),
                        subtitle: "Version \(cleanRemoteVersion)",
                        body: L("Une nouvelle version de DualStream est disponible. Cliquez pour mettre à jour.")
                    )
                }
            } else {
                clearUpdateNotifications(forVersion: remoteLabel)
                if manual {
                    state = .upToDate(version: installedVersionLabel)
                    scheduleUpToDateDismiss(forVersion: installedVersionLabel)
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

    public var currentAppBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
    }

    /// "1.0.6 (build 32)", or "1.0.6" when the build is unknown.
    public nonisolated static func versionLabel(_ version: String, build: Int?) -> String {
        guard let build, build > 0 else { return version }
        return "\(version) (build \(build))"
    }

    /// "1.0.6 (build 32)" → "1.0.6": the notices of an update name the version only.
    public nonisolated static func withoutBuild(_ label: String) -> String {
        label.replacingOccurrences(of: #"(?i)\s*(-|\()?\s*build\s+\d+\)?$"#, with: "", options: .regularExpression)
    }

    public var installedVersionLabel: String {
        Self.versionLabel(currentAppVersion, build: currentAppBuild)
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
        if isApiFallback || targetUrl.host == "api.github.com" {
            // GitHub REST asset endpoints require exact `application/octet-stream` to redirect to the binary.
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        } else {
            request.setValue("application/octet-stream, application/x-apple-diskimage, application/zip, */*", forHTTPHeaderField: "Accept")
        }
        request.timeoutInterval = 90

        let session = URLSession(configuration: .default)
        let task = session.downloadTask(with: request) { [weak self] tempUrl, response, error in
            defer { session.finishTasksAndInvalidate() }
            guard let self = self else { return }

            if let nsErr = error as? NSError, nsErr.domain == NSURLErrorDomain, nsErr.code == NSURLErrorCancelled {
                return
            }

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
                    self?.state = .error(message: L("Le téléchargement a échoué : %@", error.localizedDescription))
                }
                return
            }

            if !isSuccessfulHttp {
                Task { @MainActor [weak self] in
                    self?.state = .error(message: L("GitHub a renvoyé une erreur (HTTP %ld).", Int(httpStatus)))
                }
                return
            }

            guard let tempUrl = tempUrl, validFile else {
                Task { @MainActor [weak self] in
                    self?.state = .error(message: L("Le téléchargement est incomplet."))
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
                    self?.state = .error(message: L("Impossible de préparer la mise à jour : %@", error.localizedDescription))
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
                guard let self else { return }
                if case .downloading = self.state {
                    self.state = .downloading(progress: progress.fractionCompleted)
                }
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
                guard ditto.terminationStatus == 0 else {
                    throw NSError(domain: "UpdateManager", code: Int(ditto.terminationStatus), userInfo: [
                        NSLocalizedDescriptionKey: L("Impossible de décompresser la mise à jour (code %ld).", Int(ditto.terminationStatus))
                    ])
                }
            } else if fileExtension == "dmg" {
                let mountPoint = tempDir.appendingPathComponent("MountPoint")
                try fileManager.createDirectory(at: mountPoint, withIntermediateDirectories: true)

                let hdiutil = Process()
                hdiutil.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                hdiutil.arguments = ["attach", archiveDest.path, "-mountpoint", mountPoint.path, "-nobrowse", "-readonly", "-quiet"]
                try hdiutil.run()
                hdiutil.waitUntilExit()
                guard hdiutil.terminationStatus == 0 else {
                    throw NSError(domain: "UpdateManager", code: Int(hdiutil.terminationStatus), userInfo: [
                        NSLocalizedDescriptionKey: L("Impossible de monter l'image disque DMG (code %ld).", Int(hdiutil.terminationStatus))
                    ])
                }

                defer {
                    let detach = Process()
                    detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                    detach.arguments = ["detach", mountPoint.path, "-force", "-quiet"]
                    // Waiting for a tool that could not be started raises an exception.
                    if (try? detach.run()) != nil { detach.waitUntilExit() }
                }

                if let mountedApp = findAppBundle(in: mountPoint) {
                    let destApp = extractedAppDir.appendingPathComponent("DualStream.app")
                    let ditto = Process()
                    ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    ditto.arguments = [mountedApp.path, destApp.path]
                    try ditto.run()
                    ditto.waitUntilExit()
                    guard ditto.terminationStatus == 0 else {
                        throw NSError(domain: "UpdateManager", code: Int(ditto.terminationStatus), userInfo: [
                            NSLocalizedDescriptionKey: L("Impossible de copier DualStream.app depuis l'image disque (code %ld).", Int(ditto.terminationStatus))
                        ])
                    }
                }
            }

            guard let newAppURL = findAppBundle(in: extractedAppDir) else {
                try? fileManager.removeItem(at: tempDir)
                await MainActor.run {
                    self.state = .error(message: L("DualStream.app introuvable ou invalide dans l'archive téléchargée."))
                }
                return
            }

            var targetPath = Bundle.main.bundleURL.path
            if targetPath.hasPrefix("/Volumes/") || targetPath.contains("DerivedData") || targetPath.contains("/var/folders/") || !fileManager.fileExists(atPath: targetPath) {
                targetPath = "/Applications/DualStream.app"
            }
            let finalTargetAppPath = targetPath

            await MainActor.run {
                if let oldTemp = self.stagedUpdateContext?.tempDir, oldTemp != tempDir {
                    try? FileManager.default.removeItem(at: oldTemp)
                }
                self.stagedUpdateContext = (tempDir, newAppURL, finalTargetAppPath)
                self.state = .readyToRestart(version: version)
                self.sendNotification(
                    identifier: "dualstream.update.ready.\(version)",
                    title: L("Prêt à redémarrer"),
                    subtitle: "Version \(Self.withoutBuild(version))",
                    body: L("La mise à jour est téléchargée. Cliquez pour redémarrer.")
                )
            }
        } catch {
            try? fileManager.removeItem(at: tempDir)
            await MainActor.run {
                self.state = .error(message: L("Impossible d'ouvrir la mise à jour téléchargée : %@", error.localizedDescription))
            }
        }
    }

    private nonisolated func isValidAppBundle(_ appURL: URL) -> Bool {
        Self.isTrustedUpdateBundle(appURL, expectedBundleID: Bundle.main.bundleIdentifier)
    }

    /// An update may only replace DualStream with DualStream: same bundle identifier, an executable,
    /// and a code signature whose seal is intact (a truncated or altered download fails here).
    nonisolated static func isTrustedUpdateBundle(_ appURL: URL, expectedBundleID: String?) -> Bool {
        let fm = FileManager.default
        let infoPlist = appURL.appendingPathComponent("Contents/Info.plist")
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS")
        guard fm.fileExists(atPath: infoPlist.path),
              let plist = NSDictionary(contentsOf: infoPlist),
              let execName = plist["CFBundleExecutable"] as? String,
              !execName.isEmpty else {
            return false
        }
        if let expectedBundleID, plist["CFBundleIdentifier"] as? String != expectedBundleID {
            return false
        }
        let execURL = macOSDir.appendingPathComponent(execName)
        guard fm.isExecutableFile(atPath: execURL.path) else { return false }
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode) == errSecSuccess, let staticCode else {
            return false
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(staticCode, flags, nil) == errSecSuccess
    }

    private nonisolated func findAppBundle(in directory: URL) -> URL? {
        let fileManager = FileManager.default
        let directCandidate = directory.appendingPathComponent("DualStream.app")
        if isValidAppBundle(directCandidate) {
            return directCandidate
        }
        guard let subpaths = try? fileManager.subpathsOfDirectory(atPath: directory.path) else {
            return nil
        }
        var fallbackCandidate: URL?
        for subpath in subpaths {
            let components = subpath.split(separator: "/")
            if components.contains(where: { $0 == "__MACOSX" || $0.hasPrefix(".") }) {
                continue
            }
            guard subpath.hasSuffix(".app") else { continue }
            // Skip nested .app bundles inside another .app bundle
            if components.dropLast().contains(where: { $0.hasSuffix(".app") }) {
                continue
            }
            let candidate = directory.appendingPathComponent(subpath)
            guard isValidAppBundle(candidate) else { continue }
            if candidate.lastPathComponent == "DualStream.app" {
                return candidate
            }
            if fallbackCandidate == nil {
                fallbackCandidate = candidate
            }
        }
        return fallbackCandidate
    }

    /// Shown by the install script when it cannot replace the app. It sits inside a single-quoted
    /// shell argument and an AppleScript string, so straight quotes are swapped for curly ones.
    nonisolated static var installFailedDialogText: String {
        L("La mise à jour automatique n’a pas pu remplacer DualStream dans Applications.\n\nLa nouvelle version a été placée dans votre dossier Téléchargements : glissez-la dans Applications pour remplacer l’ancienne.")
            .replacingOccurrences(of: "'", with: "’")
            .replacingOccurrences(of: "\"", with: "”")
            .replacingOccurrences(of: "\\", with: "")
    }

    private nonisolated static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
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

        let qLogPath = Self.shellSingleQuoted(logPath)
        let qNewApp = Self.shellSingleQuoted(context.newAppURL.path)
        let qTargetApp = Self.shellSingleQuoted(context.targetAppPath)
        let qTempDir = Self.shellSingleQuoted(context.tempDir.path)
        let qBundleID = Self.shellSingleQuoted(bundleID)
        let qFallback = Self.shellSingleQuoted(fallbackCopy)

        let scriptContent = """
        #!/bin/bash
        exec > \(qLogPath) 2>&1
        set -x
        date

        PID=\(currentPID)
        NEW_APP=\(qNewApp)
        TARGET_APP=\(qTargetApp)
        STAGED_APP="${TARGET_APP%.app}.update-$$.app"
        OLD_APP="${TARGET_APP%.app}.old-$$.app"
        TEMP_DIR=\(qTempDir)
        BUNDLE_ID=\(qBundleID)
        FALLBACK=\(qFallback)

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
            if ! /usr/bin/codesign --verify --deep --strict "$FALLBACK" 2>/dev/null; then
                /usr/bin/codesign --force --deep --sign - --preserve-metadata=entitlements,requirements,flags,runtime --identifier "$BUNDLE_ID" "$FALLBACK" 2>/dev/null || true
            fi
            /usr/bin/osascript -e 'display dialog "\(Self.installFailedDialogText)" buttons {"OK"} default button 1 with title "DualStream"' 2>/dev/null || true
            /usr/bin/open -R "$FALLBACK"
            if [ -d "$OLD_APP" ] && [ ! -d "$TARGET_APP" ]; then mv "$OLD_APP" "$TARGET_APP"; fi
            rm -rf "$TEMP_DIR"
            exit 1
        }

        # 1. Copy the new version next to the old one (the old app is untouched if this fails)
        rm -rf "$STAGED_APP"
        /usr/bin/ditto "$NEW_APP" "$STAGED_APP" || install_failed
        if ! /usr/bin/codesign --verify --deep --strict "$STAGED_APP" 2>/dev/null; then
            /usr/bin/codesign --force --deep --sign - --preserve-metadata=entitlements,requirements,flags,runtime -r='designated => identifier "'"$BUNDLE_ID"'"' --identifier "$BUNDLE_ID" "$STAGED_APP" 2>/dev/null || true
        fi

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

            // Flush app settings, stop Remote Play session cleanly, and restore AWDL before terminating.
            onBeforeTerminateForUpdate?()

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
            state = .error(message: L("DualStream n'a pas pu redémarrer : %@", error.localizedDescription))
        }
    }

    public func cancelDownload() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        downloadObservation = nil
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
        // A friend's alert only opens the app: it must not start an update.
        if !response.notification.request.identifier.hasPrefix("dualstream.friend.") { onOpen() }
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

/// GitHub release notes (Markdown) cut into simple blocks the app can lay out and translate.
public struct ReleaseNotes: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case heading, bullet, paragraph }
    public struct Block: Equatable, Sendable, Identifiable {
        public var id: Int
        public var kind: Kind
        /// Bold lead of a bullet ("**Lead**: rest"), without the markers.
        public var lead: String?
        /// Text without Markdown markers.
        public var text: String
    }

    public var blocks: [Block]

    /// Keeps only the "### Build N" sections newer than the installed build (all of them when none is).
    public static func parse(_ markdown: String, newerThanBuild installed: Int? = nil) -> ReleaseNotes {
        var blocks: [Block] = []
        var keep = true
        var anyBuildHeading = false
        var keptSomething = false
        for raw in markdown.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, line != "---" else { continue }
            if line.hasPrefix("#") {
                let title = clean(String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces))
                if let installed, let build = buildNumber(inHeading: title) {
                    anyBuildHeading = true
                    keep = build > installed
                }
                if keep { blocks.append(Block(id: blocks.count, kind: .heading, lead: nil, text: title)); keptSomething = true }
                continue
            }
            guard keep else { continue }
            if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                let body = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                let (lead, rest) = splitLead(body)
                blocks.append(Block(id: blocks.count, kind: .bullet, lead: lead, text: rest))
            } else {
                blocks.append(Block(id: blocks.count, kind: .paragraph, lead: nil, text: clean(line)))
            }
            keptSomething = true
        }
        if anyBuildHeading && !keptSomething {
            return parse(markdown, newerThanBuild: nil)
        }
        return ReleaseNotes(blocks: blocks)
    }

    /// The same notes with no build in the headings: "Build 36 — Profile card" → "Profile card", and "Build 5" alone goes.
    var withoutBuilds: ReleaseNotes {
        var kept: [Block] = []
        for var block in blocks {
            if block.kind == .heading {
                block.text = block.text.replacingOccurrences(of: #"(?i)^build\s+\d+\s*[—–:-]?\s*"#, with: "", options: .regularExpression)
                if block.text.isEmpty { continue }
            }
            block.id = kept.count
            kept.append(block)
        }
        return ReleaseNotes(blocks: kept)
    }

    static func buildNumber(inHeading title: String) -> Int? {
        guard let range = title.range(of: #"(?i)\bbuild\s+(\d+)"#, options: .regularExpression) else { return nil }
        return Int(title[range].filter(\.isNumber))
    }

    /// "**Lead**: rest" → ("Lead", "rest"); anything else → (nil, text).
    static func splitLead(_ body: String) -> (String?, String) {
        guard body.hasPrefix("**"), let end = body.range(of: "**", range: body.index(body.startIndex, offsetBy: 2)..<body.endIndex) else {
            return (nil, clean(body))
        }
        let lead = String(body[body.index(body.startIndex, offsetBy: 2)..<end.lowerBound])
        var rest = String(body[end.upperBound...]).trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix(":") { rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces) }
        return (clean(lead), clean(rest))
    }

    /// Removes inline Markdown markers (bold, italics, code, links) and keeps the words.
    static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        for marker in ["**", "__", "`"] { t = t.replacingOccurrences(of: marker, with: "") }
        return t.trimmingCharacters(in: .whitespaces)
    }
}
