import Foundation

/// Keeps Apple Wireless Direct Link (`awdl0`, used by AirDrop / Handoff / AirPlay) down while
/// DualStream is open on Wi-Fi. When AWDL is active the Wi-Fi radio leaves the router's channel for
/// ~100 ms about twice a second: video and audio then arrive in bursts, which forces large buffers
/// (latency) or causes stutter.
///
/// Turning AWDL off needs root. A small system service (a launchd daemon running a shell script) is
/// installed once, with the administrator password; after that no password is asked again. The service only
/// switches `awdl0`: down while a DualStream process runs and the default route goes through Wi-Fi, back up
/// as soon as DualStream quits. The app can pause it (button "Réactiver", or the setting turned off) by
/// creating a flag file: that file can only keep AirDrop on, never turn it off.
@MainActor
final class AWDLSuppressor {
    static let label = "com.nadhir.dualstream.awdl"
    static let scriptPath = "/Library/PrivilegedHelperTools/\(label).sh"
    static let plistPath = "/Library/LaunchDaemons/\(label).plist"
    /// While this file exists, the service leaves AirDrop on.
    static let pauseFlagPath = "/private/tmp/\(label)-paused"
    /// Raised when the script changes: an older installed service is replaced (one more password).
    static let version = 1

    private var isPrompting = false

    /// The service installed, in the version this app expects.
    var isInstalled: Bool {
        guard let script = try? String(contentsOfFile: Self.scriptPath, encoding: .utf8) else { return false }
        return script.contains(Self.versionMarker) && FileManager.default.fileExists(atPath: Self.plistPath)
    }

    var isPaused: Bool { FileManager.default.fileExists(atPath: Self.pauseFlagPath) }

    static var versionMarker: String { "# DualStream AWDL service, version \(version)" }

    /// The root script. `IFCONFIG`, `PAUSE` and `ONCE` can be set in the environment by tests.
    static var script: String {
        """
        #!/bin/sh
        \(versionMarker)
        # Keeps AirDrop / Handoff (awdl0) off while DualStream is open on Wi-Fi, and turns it back on after.
        IFCONFIG="${IFCONFIG:-/sbin/ifconfig}"
        PAUSE="${PAUSE:-\(pauseFlagPath)}"
        down=0
        restore() { if [ "$down" = 1 ]; then "$IFCONFIG" awdl0 up 2>/dev/null; down=0; fi; }
        trap 'restore; exit 0' TERM INT HUP
        while :; do
          want=0
          if /usr/bin/pgrep -qx DualStream && [ ! -e "$PAUSE" ]; then
            wifi=$(/usr/sbin/networksetup -listallhardwareports 2>/dev/null | /usr/bin/awk '/Wi-Fi|AirPort/{getline; print $2; exit}')
            route=$(/sbin/route -n get default 2>/dev/null | /usr/bin/awk '/interface:/{print $2}')
            if [ -n "$wifi" ]; then
              case "$route" in
                "$wifi") want=1 ;;
                utun*|ipsec*|ppp*) /usr/sbin/ipconfig getifaddr "$wifi" >/dev/null 2>&1 && want=1 ;;
              esac
            fi
          fi
          if [ "$want" = 1 ]; then
            "$IFCONFIG" awdl0 down 2>/dev/null; down=1
            [ -n "$ONCE" ] && exit 0
            /bin/sleep 0.5
          else
            restore
            [ -n "$ONCE" ] && exit 0
            /bin/sleep 2
          fi
        done

        """
    }

    static var plist: String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(label)</string>
            <key>ProgramArguments</key><array><string>/bin/sh</string><string>\(scriptPath)</string></array>
            <key>RunAtLoad</key><true/>
            <key>KeepAlive</key><true/>
            <key>ProcessType</key><string>Background</string>
        </dict>
        </plist>

        """
    }

    /// Installs (or replaces) the service: asks for the administrator password once. Returns an error message.
    func install() -> String? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dualstream-awdl-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Self.script.write(to: folder.appendingPathComponent("s.sh"), atomically: true, encoding: .utf8)
            try Self.plist.write(to: folder.appendingPathComponent("d.plist"), atomically: true, encoding: .utf8)
        } catch {
            return L("Impossible de préparer le service AirDrop.")
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let src = Self.quoted(folder.path)
        let shell = "/bin/mkdir -p /Library/PrivilegedHelperTools"
            + " && /usr/bin/install -o root -g wheel -m 755 \(src)/s.sh \(Self.quoted(Self.scriptPath))"
            + " && /usr/bin/install -o root -g wheel -m 644 \(src)/d.plist \(Self.quoted(Self.plistPath))"
            + " && { /bin/launchctl bootout system/\(Self.label) 2>/dev/null; true; }"
            + " && /bin/launchctl bootstrap system \(Self.quoted(Self.plistPath))"
        return runAsAdministrator(shell, prompt: L("DualStream veut installer un petit service qui coupe AirDrop / Handoff tant que DualStream est ouvert en Wi-Fi, pour supprimer les micro-coupures. Le mot de passe ne sera plus demandé ensuite."))
    }

    /// Removes the service and turns AirDrop back on (one administrator password).
    func uninstall() -> String? {
        let shell = "{ /bin/launchctl bootout system/\(Self.label) 2>/dev/null; true; }"
            + " && /bin/rm -f \(Self.quoted(Self.plistPath)) \(Self.quoted(Self.scriptPath))"
            + " && /sbin/ifconfig awdl0 up"
        return runAsAdministrator(shell, prompt: L("DualStream veut retirer son service qui coupe AirDrop / Handoff."))
    }

    /// Leaves AirDrop on until `resume()` (no password: the service reads the flag within 2 s).
    func pause() {
        FileManager.default.createFile(atPath: Self.pauseFlagPath, contents: Data())
    }

    func resume() {
        try? FileManager.default.removeItem(atPath: Self.pauseFlagPath)
    }

    private static func quoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func runAsAdministrator(_ shell: String, prompt: String) -> String? {
        guard !isPrompting else { return L("Opération annulée.") }
        isPrompting = true
        defer { isPrompting = false }
        func escape(_ s: String) -> String {
            s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        let source = "do shell script \"\(escape(shell))\" with administrator privileges with prompt \"\(escape(prompt))\""
        var errorInfo: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return L("Script AWDL invalide") }
        script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            let code = errorInfo[NSAppleScript.errorNumber] as? Int ?? 0
            if code == -128 { return L("Opération annulée.") }
            return (errorInfo[NSAppleScript.errorMessage] as? String) ?? L("Impossible de couper AWDL.")
        }
        return nil
    }
}
