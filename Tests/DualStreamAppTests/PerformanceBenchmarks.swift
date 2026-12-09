import XCTest
import SwiftUI
import DualStreamKit
@testable import DualStream

/// Timings of the hot paths (controller input, remapping, keyboard state, controller drawing,
/// bindings board, settings save). Run with DS_BENCH=1; results are printed as `BENCH name: value`.
@MainActor
final class PerformanceBenchmarks: XCTestCase {
    private func bench(_ name: String, iterations: Int, _ body: () -> Void) -> Double {
        body() // warm-up
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations { body() }
        let perCall = (CFAbsoluteTimeGetCurrent() - start) / Double(iterations)
        let text = perCall < 1e-3 ? String(format: "%.0f ns", perCall * 1e9) : String(format: "%.3f ms", perCall * 1e3)
        print("BENCH \(name): \(text) per call (\(iterations) runs)")
        return perCall
    }

    private func requireBench() throws {
        guard ProcessInfo.processInfo.environment["DS_BENCH"] != nil else { throw XCTSkip("set DS_BENCH=1") }
    }

    private var sampleState: DSGamepadState {
        var s = DSGamepadState()
        s.buttons = [.cross, .l1, .dpadUp]
        s.l2Analog = 200
        s.leftStickX = 12000; s.leftStickY = -8000
        s.rightStickX = -3000; s.rightStickY = 20000
        return s
    }

    private let sampleMap = ["cross": "circle", "circle": "cross", "l1": "r1", "dpad_up": "left_stick_up",
                             "l2": "r2", "share": PSActionDisabledID]

    func testInputPaths() throws {
        try requireBench()
        let state = sampleState
        let map = sampleMap
        var sink = 0
        _ = bench("remap (6 bindings)", iterations: 200_000) {
            sink &+= Int(ControllerRemapper.apply(map, to: state).buttons.rawValue)
        }
        let compiled = CompiledControllerMap(map)
        _ = bench("remap compiled (6 bindings)", iterations: 200_000) {
            sink &+= Int(compiled.apply(to: state).buttons.rawValue)
        }
        let router = InputRouter()
        router.setControllerMap(map)
        router.setStickTuning(StickTuning())
        let id = ObjectIdentifier(router)
        _ = bench("router controllerChanged (no session)", iterations: 200_000) {
            router.controllerChanged(id, physical: state)
        }
        let actions: Set<PSAction> = [.cross, .leftStickUp, .leftStickRight, .r2]
        _ = bench("keyboard makeState", iterations: 200_000) {
            sink &+= Int(KeyboardMouseMapper.makeState(actions: actions, sticks: StickTuning(),
                                                       mouseTarget: .rightStick, mouseStick: (0.3, -0.2)).leftStickX)
        }
        XCTAssertNotEqual(sink, 42)
    }

    func testDrawing() throws {
        try requireBench()
        var count = 0
        _ = bench("geometry markables (DualSense)", iterations: 5_000) {
            count &+= ControllerGeometry.dualSense.markables.count
        }
        for model in ControllerModel.allCases {
            _ = bench("controller art render \(model.rawValue)", iterations: 20) {
                let art = ControllerArt(model: model, hovered: [.cross], pressed: [.l1],
                                        light: ArtRGB(LightBarColor(r: 165, g: 80, b: 167)))
                    .frame(width: 1000, height: 640)
                let r = ImageRenderer(content: art)
                r.scale = 2
                count &+= r.cgImage?.width ?? 0
            }
        }
        let profile = ControlProfile.keyboardMouse()
        _ = bench("bindings board render (DualSense)", iterations: 10) {
            let board = SpatialBoard(model: .dualSense, profile: profile, selectedSpotID: "dpad", listening: nil,
                                     pressed: [.cross], light: .systemAccent, tint: .systemAccent, floating: false,
                                     linkDrawn: true, onSelect: { _ in }, onListen: { _ in }, onUnbind: { _ in })
                .frame(width: 1280, height: 680)
            let r = ImageRenderer(content: board)
            r.scale = 2
            count &+= r.cgImage?.width ?? 0
        }
        XCTAssertGreaterThan(count, 0)
    }

    func testSettingsSave() throws {
        try requireBench()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ds-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(directory: dir, useUserDefaults: false)
        var volume: Float = 0
        _ = bench("settings change + save (main thread)", iterations: 50) {
            volume = volume > 0.9 ? 0.1 : volume + 0.01
            store.preferences.audioVolume = volume
            store.flushPendingPersistence()
        }
        // The saved file reads back with the last value.
        let reloaded = SettingsStore(directory: dir, useUserDefaults: false)
        XCTAssertEqual(reloaded.preferences.audioVolume, volume, accuracy: 0.0001)
    }
}

/// The compiled controller map must give exactly what the original text-map algorithm gave.
final class CompiledControllerMapTests: XCTestCase {
    /// The algorithm as it was before the map was compiled (kept here as the reference).
    private func reference(_ map: [String: String], _ state: DSGamepadState) -> DSGamepadState {
        guard !map.isEmpty else { return state }
        var out = state
        out.l2Analog = 0
        out.r2Analog = 0
        let mapped = PSAction.remappableButtons.compactMap { $0.button }.reduce(into: DSGamepadButtons()) { $0.insert($1) }
        out.buttons = state.buttons.subtracting(mapped)
        for physical in PSAction.remappableButtons {
            let v = ControllerRemapper.value(of: physical, in: state)
            guard v > 0 else { continue }
            let targetID = map[physical.rawValue] ?? physical.rawValue
            guard targetID != PSActionDisabledID, let target = PSAction(rawValue: targetID) else { continue }
            switch target {
            case .l2: out.l2Analog = max(out.l2Analog, v)
            case .r2: out.r2Analog = max(out.r2Analog, v)
            case .leftStickUp: out.leftStickY = -32767
            case .leftStickDown: out.leftStickY = 32767
            case .leftStickLeft: out.leftStickX = -32767
            case .leftStickRight: out.leftStickX = 32767
            case .rightStickUp: out.rightStickY = -32767
            case .rightStickDown: out.rightStickY = 32767
            case .rightStickLeft: out.rightStickX = -32767
            case .rightStickRight: out.rightStickX = 32767
            default: if v >= 77, let b = target.button { out.buttons.insert(b) }
            }
        }
        return out
    }

    private func same(_ a: DSGamepadState, _ b: DSGamepadState) -> Bool {
        a.buttons == b.buttons && a.l2Analog == b.l2Analog && a.r2Analog == b.r2Analog
            && a.leftStickX == b.leftStickX && a.leftStickY == b.leftStickY
            && a.rightStickX == b.rightStickX && a.rightStickY == b.rightStickY
    }

    func testMatchesReferenceOnRandomMapsAndStates() {
        var rng = SystemRandomNumberGenerator()
        let targets = PSAction.allCases.map(\.rawValue) + [PSActionDisabledID, "unknown_id"]
        let allButtons = PSAction.allCases.compactMap(\.button)
        for _ in 0..<3_000 {
            var map: [String: String] = [:]
            for physical in PSAction.remappableButtons where Bool.random(using: &rng) {
                map[physical.rawValue] = targets.randomElement(using: &rng)!
            }
            if Int.random(in: 0..<10, using: &rng) == 0 { map = [:] }
            var state = DSGamepadState()
            for b in allButtons where Int.random(in: 0..<4, using: &rng) == 0 { state.buttons.insert(b) }
            state.l2Analog = UInt8.random(in: 0...255, using: &rng)
            state.r2Analog = Bool.random(using: &rng) ? 0 : UInt8.random(in: 0...255, using: &rng)
            state.leftStickX = Int16.random(in: -32767...32767, using: &rng)
            state.rightStickY = Int16.random(in: -32767...32767, using: &rng)
            let expected = reference(map, state)
            XCTAssertTrue(same(ControllerRemapper.apply(map, to: state), expected), "map \(map)")
            XCTAssertTrue(same(CompiledControllerMap(map).apply(to: state), expected), "map \(map)")
        }
    }
}
