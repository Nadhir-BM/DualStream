import Foundation
import CoreImage
import CoreVideo
import UniformTypeIdentifiers

/// Writes a console frame to disk exactly as the console sent it: SDR as PNG, HDR10 as a
/// 10-bit HEIC that keeps its HDR (a PNG would look washed out).
enum ScreenshotWriter {
    enum Failure: Error, LocalizedError {
        case folder(String)
        case encode

        var errorDescription: String? {
            switch self {
            case .folder(let path): return L("Impossible d'écrire dans %@", path)
            case .encode: return L("Impossible d'encoder l'image")
            }
        }
    }

    /// Default folder: ~/Pictures/DualStream.
    static var defaultFolder: URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
        return pictures.appendingPathComponent("DualStream", isDirectory: true)
    }

    /// "PS5 2026-12-19 à 10.41.32" (the time separators are dots, as macOS names its own screenshots).
    static func fileName(console: String, date: Date, isHDR: Bool) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd 'à' HH.mm.ss"
        let safe = console
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = (safe.isEmpty ? "DualStream" : safe) + " " + f.string(from: date)
        return base + (isHDR ? ".heic" : ".png")
    }

    /// A name that does not overwrite an earlier capture taken in the same second.
    static func uniqueURL(in folder: URL, name: String) -> URL {
        var url = folder.appendingPathComponent(name)
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(stem) (\(n)).\(ext)")
            n += 1
        }
        return url
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func write(_ pixelBuffer: CVPixelBuffer, isHDR: Bool, console: String, folder: URL, date: Date = Date()) throws -> URL {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw Failure.folder(folder.path)
        }
        let url = uniqueURL(in: folder, name: fileName(console: console, date: date, isHDR: isHDR))
        // Core Image reads the buffer's own colour attachments (BT.709, or BT.2020 PQ for HDR10).
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        if isHDR, let space = CGColorSpace(name: CGColorSpace.itur_2100_PQ) {
            try context.writeHEIF10Representation(of: image, to: url, colorSpace: space, options: [:])
        } else {
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            try context.writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: space, options: [:])
        }
        guard FileManager.default.fileExists(atPath: url.path) else { throw Failure.encode }
        return url
    }
}
