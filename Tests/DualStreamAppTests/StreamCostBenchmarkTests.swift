import XCTest
import AppKit
import CoreVideo
import CoreMedia
import VideoToolbox
import Metal
@testable import DualStream

/// What a stream costs this Mac, decode included: a real-time HEVC 1080p60 stream (Annex-B, as the console sends
/// it) goes through the app's own `VideoToolboxRenderer` and `MetalVideoPresenter` into a real window.
/// Measured: process CPU, GPU time per frame, memory footprint, threads, latency (decoded → on screen).
///   DS_BENCH_COST=30 swift test -c release -Xswiftc -enable-testing --filter StreamCostBenchmarkTests
/// DS_BENCH_COST_PROFILE=performance|high (default high: FSR 1, artifacts low, sharpness 0.5, as "Haute qualité").
final class StreamCostBenchmarkTests: XCTestCase {

    /// One looped stream: an IDR every `frames.count` frames, parameter sets in front of each IDR.
    static func annexBStream(frames count: Int, width: Int, height: Int, bitrate: Int) throws -> [Data] {
        let refW = 2560, refH = 1440, step = 8
        let strip = try XCTUnwrap(VideoQualityBenchmarkTests.loadReferenceStrip(width: refW + count * step, height: refH))
        var session: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
                                         encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary,
                                         imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                         compressionSessionOut: &session) == noErr, let session else { throw XCTSkip("no HEVC encoder") }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 60 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: count as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        nonisolated(unsafe) var out: [Data] = []
        let lock = NSLock()
        for i in 0..<count {
            let pb = try XCTUnwrap(VideoQualityBenchmarkTests.bgraBuffer(from: strip, offsetX: i * step, refW: refW, refH: refH, outW: width, outH: height))
            let props: CFDictionary? = i == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 60),
                                            duration: CMTime(value: 1, timescale: 60), frameProperties: props, infoFlagsOut: nil) { st, _, sb in
                guard st == noErr, let sb, let block = CMSampleBufferGetDataBuffer(sb), let fmt = CMSampleBufferGetFormatDescription(sb) else { return }
                var annexB = Data()
                let start: [UInt8] = [0, 0, 0, 1]
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]]
                let isKey = !((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
                if isKey {
                    var n = 0
                    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &n, nalUnitHeaderLengthOut: nil)
                    for k in 0..<n {
                        var p: UnsafePointer<UInt8>?; var size = 0
                        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: k, parameterSetPointerOut: &p, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                        if let p { annexB.append(contentsOf: start); annexB.append(p, count: size) }
                    }
                }
                let length = CMBlockBufferGetDataLength(block)
                var bytes = [UInt8](repeating: 0, count: length)
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &bytes)
                var o = 0
                while o + 4 <= length {
                    let n = Int(bytes[o]) << 24 | Int(bytes[o + 1]) << 16 | Int(bytes[o + 2]) << 8 | Int(bytes[o + 3])
                    annexB.append(contentsOf: start); annexB.append(contentsOf: bytes[(o + 4)..<(o + 4 + n)])
                    o += 4 + n
                }
                lock.withLock { out.append(annexB) }
            }
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 60))
        }
        VTCompressionSessionInvalidate(session)
        return out
    }

    static func cpuSeconds() -> Double {
        var u = rusage(); getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6 + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
    }

    static func threadCount() -> Int {
        var list: thread_act_array_t?; var n: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &n) == KERN_SUCCESS, let list else { return 0 }
        for i in 0..<Int(n) { mach_port_deallocate(mach_task_self_, list[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(n) * MemoryLayout<thread_act_t>.stride))
        return Int(n)
    }

    @MainActor
    func testStreamCost() throws {
        guard let secondsText = ProcessInfo.processInfo.environment["DS_BENCH_COST"], let seconds = Double(secondsText) else {
            throw XCTSkip("set DS_BENCH_COST=<seconds>")
        }
        let high = ProcessInfo.processInfo.environment["DS_BENCH_COST_PROFILE"] != "performance"
        let stream = try Self.annexBStream(frames: 120, width: 1920, height: 1080, bitrate: 30_000_000)
        XCTAssertEqual(stream.count, 120)

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let screen = NSScreen.main!
        let rect = NSRect(x: 60, y: 60, width: min(1280, screen.frame.width - 120), height: min(720, screen.frame.height - 120))
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let view = VideoContainerNSView(frame: NSRect(origin: .zero, size: rect.size))
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))

        var s = FrameEnhancementSettings(upscaler: high ? .fsr1 : .off, sharpness: high ? 0.5 : 0.3)
        s.artifactReduction = high ? .low : .off
        s.strongPacing = true
        let presenter = try XCTUnwrap(MetalVideoPresenter())
        presenter.streamFPS = 60
        presenter.screenMaxFPS = screen.maximumFramesPerSecond
        presenter.configure(s)
        presenter.reset()
        let lock = NSLock()
        nonisolated(unsafe) var latencies: [Double] = []
        presenter.onSourcePresented = { received, presented in lock.withLock { latencies.append((presented - received) * 1000) } }
        view.setPresenter(presenter, displayMode: .fit)
        let renderer = VideoToolboxRenderer(codec: .hevc)
        renderer.metalPresenter = presenter

        nonisolated(unsafe) var stop = false
        let feeder = Thread {
            let start = CACurrentMediaTime()
            var i = 0
            while !stop {
                let due = start + Double(i) / 60
                let wait = due - CACurrentMediaTime()
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                let frame = stream[i % stream.count]
                frame.withUnsafeBytes { raw in
                    _ = renderer.pushAnnexBFrame(buffer: raw.bindMemory(to: UInt8.self).baseAddress!, size: frame.count, framesLost: 0)
                }
                i += 1
            }
        }
        feeder.qualityOfService = .userInteractive
        feeder.start()
        RunLoop.main.run(until: Date().addingTimeInterval(3))   // warm-up
        lock.withLock { latencies.removeAll() }
        let c0 = Self.cpuSeconds(), t0 = CACurrentMediaTime()
        var footprints: [Double] = [], threads: [Int] = [], gpu: [Double] = []
        let d0 = presenter.diagnostics
        while CACurrentMediaTime() - t0 < seconds {
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            footprints.append(AppState.physicalFootprintMB())
            threads.append(Self.threadCount())
            gpu.append(presenter.diagnostics.processedGPUMs)
        }
        let cpu = (Self.cpuSeconds() - c0) / (CACurrentMediaTime() - t0) * 100
        let d = presenter.diagnostics
        stop = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        view.setPresenter(nil, displayMode: .fit)
        renderer.metalPresenter = nil
        presenter.releaseGPUResources()
        window.orderOut(nil)
        let l = lock.withLock { latencies }.sorted()
        func median(_ v: [Double]) -> Double { v.isEmpty ? .nan : v.sorted()[v.count / 2] }
        let line = String(format: "COST profil %@ • %.0f s • CPU process %.1f %% • GPU/image %.2f ms (médiane) • mémoire %.0f→%.0f Mo (max %.0f) • threads %d–%d • latence médiane %.1f ms, p95 %.1f • affichées %.0f/s • abandonnées %d • fenêtre %@ %@",
                          high ? "Haute qualité" : "Performance", seconds, cpu, median(gpu), footprints.first ?? 0, footprints.last ?? 0, footprints.max() ?? 0,
                          threads.min() ?? 0, threads.max() ?? 0, l.isEmpty ? .nan : l[l.count / 2], l.isEmpty ? .nan : l[l.count * 95 / 100],
                          d.sourcePresentedFPS, d.droppedFrames - d0.droppedFrames, window.occlusionState.contains(.visible) ? "visible" : "masquée",
                          app.isActive ? "active" : "inactive")
        print(line)
        if let out = ProcessInfo.processInfo.environment["DS_BENCH_OUT"] {
            try? (line + "\n").write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
}
