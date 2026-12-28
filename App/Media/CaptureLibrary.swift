import Foundation

extension Notification.Name {
    /// A picture or a video has just been written.
    static let captureSaved = Notification.Name("DualStreamCaptureSaved")
}

/// One picture or video of the gallery.
struct CaptureItem: Identifiable, Hashable, Sendable {
    let url: URL
    let kind: ScreenshotWriter.Kind
    /// Name of the console's folder.
    let console: String
    let date: Date
    var id: URL { url }
    var isVideo: Bool { kind != .photo }
}

/// Reads the capture folder: <folder>/<console>/Photos|Vidéos|Clips.
enum CaptureLibrary {
    /// Both languages: the folders keep the name they had when they were created.
    private static let folders: [String: ScreenshotWriter.Kind] = ["Photos": .photo, "Vidéos": .video, "Videos": .video, "Clips": .clip]
    private static let pictures: Set<String> = ["png", "heic", "gif", "jpg", "jpeg"], videos: Set<String> = ["mp4"]

    /// Newest first. `recordingSince`: the video being written now cannot be opened yet and is left out.
    static func scan(_ folder: URL, recordingSince: Date? = nil) -> [CaptureItem] {
        var items: [CaptureItem] = []
        for console in contents(of: folder) where isFolder(console) {
            let name = console.lastPathComponent
            for entry in contents(of: console) {
                if let kind = folders[entry.lastPathComponent.precomposedStringWithCanonicalMapping], isFolder(entry) {
                    for file in contents(of: entry) where (kind == .photo ? pictures : videos).contains(file.pathExtension.lowercased()) {
                        items.append(CaptureItem(url: file, kind: kind, console: name, date: date(of: file)))
                    }
                } else if pictures.contains(entry.pathExtension.lowercased()), entry.lastPathComponent.hasPrefix(name + " "), dateInName(entry) != nil {
                    // Before the three folders, pictures were saved here. The user may have chosen a folder that
                    // holds other things: only files named by DualStream are taken.
                    items.append(CaptureItem(url: entry, kind: .photo, console: name, date: date(of: entry)))
                }
            }
        }
        if let recordingSince { items.removeAll { $0.kind == .video && $0.date >= recordingSince.addingTimeInterval(-2) } }
        return items.sorted { $0.date != $1.date ? $0.date > $1.date : $0.url.lastPathComponent > $1.url.lastPathComponent }
    }

    private static func contents(of folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey], options: [.skipsHiddenFiles])) ?? []
    }

    private static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    private static func date(of file: URL) -> Date {
        dateInName(file) ?? (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }

    /// "PS5 2026-12-19 à 10.41.32.png": still right after a copy to another disk.
    static func dateInName(_ file: URL) -> Date? {
        guard let match = file.lastPathComponent.firstMatch(of: #/(\d{4})-(\d{2})-(\d{2}) \D{1,4} (\d{2})\.(\d{2})\.(\d{2})/#) else { return nil }
        let o = match.output
        return Calendar(identifier: .gregorian).date(from: DateComponents(year: Int(o.1), month: Int(o.2), day: Int(o.3),
                                                                         hour: Int(o.4), minute: Int(o.5), second: Int(o.6)))
    }

    /// New file next to the original, which is never changed.
    static func copyURL(of url: URL, suffix: String, type: String = "mp4") -> URL {
        ScreenshotWriter.uniqueURL(in: url.deletingLastPathComponent(),
                                   name: url.deletingPathExtension().lastPathComponent + " " + suffix + "." + type)
    }

    /// A picture taken from a video, `seconds` after its start: next to the photos of the same console.
    static func pictureURL(of video: URL, at seconds: Double, type: String) throws -> URL {
        let console = video.deletingLastPathComponent().deletingLastPathComponent()
        let folder = ScreenshotWriter.folder(for: .photo, in: console.deletingLastPathComponent(), console: console.lastPathComponent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = ScreenshotWriter.fileName(console: console.lastPathComponent, date: (dateInName(video) ?? Date()).addingTimeInterval(seconds), isHDR: false)
        return ScreenshotWriter.uniqueURL(in: folder, name: (name as NSString).deletingPathExtension + "." + type)
    }
}
