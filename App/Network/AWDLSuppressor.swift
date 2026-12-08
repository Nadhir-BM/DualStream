import Foundation

/// Keeps Apple Wireless Direct Link (`awdl0`, used by AirDrop / Handoff / AirPlay) down while
/// DualStream runs. When AWDL is active the Wi-Fi radio leaves the router's channel for ~100 ms
/// about twice a second: video and audio then arrive in bursts, which forces large buffers
/// (latency) or causes stutter.
///
/// Opt-in only. macOS asks for an administrator password once; a small root watcher keeps
/// `awdl0` down (macOS tends to bring it back) and turns it back on as soon as DualStream quits
/// or the user clicks "Réactiver" (no password needed for that: it just drops a flag file).
@MainActor
final class AWDLSuppressor {
    private(set) var isActive = false
    private var isPrompting = false
    private var activeStopFlagPath: String?

    /// Asks for the administrator password and starts the watcher. Returns an error message on failure.
    func activate() -> String? {
        guard !isActive, !isPrompting else { return nil }
        isPrompting = true
        defer { isPrompting = false }

        // Each watcher session gets its own stop flag file so a rapid restore() + activate()
        // never unlinks the previous watcher's stop signal before it exits.
        let sessionFlagPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("dualstream-awdl-restore-\(UUID().uuidString)")
        try? FileManager.default.removeItem(atPath: sessionFlagPath)

        let pid = ProcessInfo.processInfo.processIdentifier
        let flag = sessionFlagPath.replacingOccurrences(of: "'", with: "'\\''")
        let loop = "while /bin/kill -0 \(pid) 2>/dev/null && [ ! -e '\(flag)' ]; do "
            + "/sbin/ifconfig awdl0 down 2>/dev/null; /bin/sleep 0.3; done; "
            + "/sbin/ifconfig awdl0 up 2>/dev/null; /bin/rm -f '\(flag)'"
        let shell = "/sbin/ifconfig awdl0 down; /usr/bin/nohup /bin/sh -c \"\(loop)\" >/dev/null 2>&1 &"
        let escaped = shell
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let prompt = L("DualStream veut couper AirDrop / AWDL pendant le jeu pour supprimer les micro-coupures Wi-Fi. Il sera réactivé à la fermeture de DualStream.")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges with prompt \"\(prompt)\""

        var errorInfo: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return L("Script AWDL invalide") }
        script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            let code = errorInfo[NSAppleScript.errorNumber] as? Int ?? 0
            if code == -128 { return L("Opération annulée.") }
            return (errorInfo[NSAppleScript.errorMessage] as? String) ?? L("Impossible de couper AWDL.")
        }
        activeStopFlagPath = sessionFlagPath
        isActive = true
        return nil
    }

    /// Turns AWDL back on (the root watcher sees its unique flag within ~0.3 s and exits).
    func restore() {
        guard isActive else { return }
        if let flagPath = activeStopFlagPath {
            FileManager.default.createFile(atPath: flagPath, contents: Data())
            activeStopFlagPath = nil
        }
        isActive = false
    }
}
