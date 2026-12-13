import Accelerate
import AppKit
import CoreVideo
import os
import QuartzCore
import XCTest
@testable import DualStream

/// 16-bit floats, without `Float16` (missing on Intel Macs).
enum HalfFloat {
    static func encode(_ values: [Float]) -> [UInt16] {
        var input = values, output = [UInt16](repeating: 0, count: values.count)
        input.withUnsafeMutableBytes { i in output.withUnsafeMutableBytes { o in
            var a = vImage_Buffer(data: i.baseAddress, height: 1, width: vImagePixelCount(values.count), rowBytes: i.count)
            var b = vImage_Buffer(data: o.baseAddress, height: 1, width: vImagePixelCount(values.count), rowBytes: o.count)
            vImageConvert_PlanarFtoPlanar16F(&a, &b, 0)
        } }
        return output
    }

    static func decode(_ values: [UInt16]) -> [Float] {
        var input = values, output = [Float](repeating: 0, count: values.count)
        input.withUnsafeMutableBytes { i in output.withUnsafeMutableBytes { o in
            var a = vImage_Buffer(data: i.baseAddress, height: 1, width: vImagePixelCount(values.count), rowBytes: i.count)
            var b = vImage_Buffer(data: o.baseAddress, height: 1, width: vImagePixelCount(values.count), rowBytes: o.count)
            vImageConvert_Planar16FtoPlanarF(&a, &b, 0)
        } }
        return output
    }
}

/// Code used on Intel Macs and on macOS 13, run here on whatever Mac builds the app.
final class CompatibilityTests: XCTestCase {
    // MARK: macOS 13 refresh clock

    func testNextRefreshAndRate() {
        XCTAssertEqual(VSyncClock.nextVSync(announced: 10.030, now: 10.005, period: 0.020), 10.010, accuracy: 1e-9)
        XCTAssertEqual(VSyncClock.nextVSync(announced: 10.000, now: 10.005, period: 0.020), 10.020, accuracy: 1e-9, "announced too late")
        XCTAssertEqual(VSyncClock.stride(fps: 60, screenFPS: 60), 1)
        XCTAssertEqual(VSyncClock.stride(fps: 60, screenFPS: 120), 2)
        XCTAssertEqual(VSyncClock.stride(fps: 30, screenFPS: 60), 2)
        XCTAssertEqual(VSyncClock.stride(fps: 120, screenFPS: 60), 1)
    }

    func testRefreshClockTicksAtTheScreenRate() throws {
        guard let screen = NSScreen.main, let id = screen.displayID else { throw XCTSkip("no screen") }
        for divider in [1, 2] {
            let calls = OSAllocatedUnfairLock(initialState: (targets: [CFTimeInterval](), late: 0))
            let clock = try XCTUnwrap(VSyncClock(display: id) { timestamp, target in
                let late = CACurrentMediaTime() > target || timestamp >= target
                calls.withLock { $0.targets.append(target); if late { $0.late += 1 } }
            })
            let hz = Double(screen.maximumFramesPerSecond)
            clock.setRate(hz / Double(divider), screenFPS: hz)
            clock.start()
            Thread.sleep(forTimeInterval: 1)
            clock.stop()
            Thread.sleep(forTimeInterval: 0.1)
            let (targets, late) = calls.withLock { $0 }
            let count = targets.count
            let steps = zip(targets.dropFirst(), targets).map { $0 - $1 }.sorted()
            try XCTSkipIf(count == 0, "screen asleep")
            print("COMPAT clock /\(divider): \(count) calls in 1 s, \(late) late, median step \(steps[steps.count / 2] * 1000) ms")
            XCTAssertEqual(Double(count), hz / Double(divider), accuracy: hz / Double(divider) * 0.15)
            XCTAssertLessThan(Double(late), Double(count) * 0.05)
            Thread.sleep(forTimeInterval: 0.2)
            XCTAssertEqual(calls.withLock { $0.targets.count }, count, "stopped")
        }
    }

    // MARK: Motion search on GPUs without 32-lane SIMD groups

    private func frame(_ w: Int, _ h: Int, shift: Int) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<h { for x in 0..<w {
            let u = Double(x - shift), v = Double(y)
            let l = 128 + 60 * sin(u / 9) * cos(v / 13) + 40 * sin((u + 2 * v) / 31)
            for c in 0..<3 { base[y * row + x * 4 + c] = UInt8(max(0, min(255, l))) }
            base[y * row + x * 4 + 3] = 255
        } }
        return buffer
    }

    private func inBetween(portable: Bool) throws -> [UInt8] {
        MetalOpticalFlowFrameGenerator.forcePortableSearch = portable
        defer { MetalOpticalFlowFrameGenerator.forcePortableSearch = false }
        let w = 320, h = 192
        guard let g = MetalOpticalFlowFrameGenerator(width: w, height: h, count: 1) else { throw XCTSkip("Metal unavailable") }
        let done = expectation(description: "generated")
        var result: [CVPixelBuffer]?
        g.generate(previous: try frame(w, h, shift: 0), current: try frame(w, h, shift: 6), count: 1) { result = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        let out = try XCTUnwrap(result?.first)
        CVPixelBufferLockBaseAddress(out, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(out)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(out)
        return (0..<h).flatMap { y in (0..<w).map { base[y * row + $0 * 4] } }
    }

    func testPortableMotionSearchGivesTheSamePicture() throws {
        let apple = try inBetween(portable: false), portable = try inBetween(portable: true)
        let worst = zip(apple, portable).map { abs(Int($0) - Int($1)) }.max() ?? 255
        XCTAssertLessThanOrEqual(worst, 1)
        XCTAssertGreaterThan(Set(apple).count, 50, "a real picture, not a flat one")
    }

    // MARK: Intel Macs

    func testIntelMacsStartWithLightSettings() {
        var caps = MacVideoCapabilities(chipName: "Intel(R) Core(TM) i5-8210Y", productName: "MacBook Air", gpuFamily: 0, memoryGB: 16,
                                        isProClass: false, metalFXSpatial: false)
        caps.intelGPUName = "Intel UHD Graphics 617"
        let screen = DisplayInfo(panelWidth: 2560, panelHeight: 1600, backingWidth: 2880, backingHeight: 1800, maxFPS: 60)
        let light = VideoQualityAdvisor.recommendation(for: caps, display: screen)
        XCTAssertEqual(light.profile, .performance)
        XCTAssertEqual(VideoQualityAdvisor.stepDown(from: light.output, display: screen), .p1080)
        caps.hasDedicatedGPU = true
        XCTAssertEqual(VideoQualityAdvisor.recommendation(for: caps, display: screen).profile, .balanced)
        XCTAssertEqual(MacVideoCapabilities.productName(forModel: "MacBookPro16,1"), "MacBook Pro")
        XCTAssertEqual(MacVideoCapabilities.productName(forModel: "iMac18,3"), "iMac")
    }
}
