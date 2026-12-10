import XCTest
import DualStreamKit
@testable import DualStream

/// Keyboard / mouse profiles: built-ins, GTA 6, bindings and conflicts, migration, import / export,
/// mouse → stick, stick tuning, controller models and coexistence with physical controllers.
@MainActor
final class ControlProfileTests: XCTestCase {

    // MARK: Built-in profiles

    func testBuiltInsAndBlankGTA6() {
        let profiles = ControlProfile.builtIns(standardKeyMap: SettingsStore.defaultKeyMap)
        XCTAssertEqual(profiles.map(\.kind), [.standard, .keyboardMouse, .fps, .gta6, .custom])
        let gta = profiles.first { $0.kind == .gta6 }!
        XCTAssertEqual(gta.name, "GTA 6")
        XCTAssertTrue(gta.bindings.isEmpty, "GTA 6 must ship without any binding")
        XCTAssertTrue(gta.triggerTable.isEmpty)
        XCTAssertEqual(gta.mouse.moveTarget, .none, "no mouse behaviour is assumed for GTA 6 either")
        // Fresh install: GTA 6 is there and the default profile is active.
        let prefs = SettingsStore.StoredPreferences()
        XCTAssertTrue(prefs.controlProfiles.contains { $0.name == "GTA 6" && $0.bindings.isEmpty })
        XCTAssertEqual(prefs.activeControlProfile.kind, .standard)
        // Reset keeps it blank.
        var edited = gta
        edited.bind(.key(13), to: .cross)
        XCTAssertEqual(edited.factoryReset(standardKeyMap: SettingsStore.defaultKeyMap)?.bindings, [:])
    }

    func testStandardProfileMatchesPreviousKeyMap() {
        let p = ControlProfile.standard(from: SettingsStore.defaultKeyMap)
        for (code, action) in SettingsStore.defaultKeyMap {
            XCTAssertEqual(p.triggerTable[.key(code)]?.rawValue, action)
        }
    }

    func testKeyboardMouseProfileHasNoInternalConflict() {
        for p in ControlProfile.builtIns(standardKeyMap: SettingsStore.defaultKeyMap) {
            var seen = Set<InputTrigger>()
            for triggers in p.bindings.values {
                XCTAssertLessThanOrEqual(triggers.count, ControlProfile.maxTriggersPerAction, p.name)
                for t in triggers { XCTAssertTrue(seen.insert(t).inserted, "\(p.name): \(t.rawValue) used twice") }
            }
        }
    }

    // MARK: Bindings

    func testBindReplaceSwapAndSlots() {
        var p = ControlProfile(name: "T", kind: .user)
        p.bind(.key(13), to: .cross)
        p.bind(.mouse(0), to: .cross, slot: 1)
        XCTAssertEqual(p.triggers(for: .cross), [.key(13), .mouse(0)])

        // Replace: the key leaves its previous action.
        p.bind(.key(1), to: .circle)
        p.bind(.key(1), to: .square, resolution: .replace)
        XCTAssertEqual(p.triggers(for: .circle), [])
        XCTAssertEqual(p.triggers(for: .square), [.key(1)])

        // Swap: the other action receives this slot's previous key.
        p.bind(.key(13), to: .square, slot: 0, resolution: .swap)
        XCTAssertEqual(p.triggers(for: .square), [.key(13)])
        XCTAssertEqual(p.triggers(for: .cross), [.key(1), .mouse(0)])

        // Same action, other slot: the trigger moves instead of being duplicated.
        p.bind(.mouse(0), to: .cross, slot: 0)
        XCTAssertEqual(p.triggers(for: .cross), [.mouse(0), .key(1)])

        p.unbind(.cross, slot: 0)
        XCTAssertEqual(p.triggers(for: .cross), [.key(1)])
        p.unbind(.cross)
        XCTAssertNil(p.bindings["cross"])
    }

    func testRandomEditsKeepTriggersUnique() {
        var rng = SystemRandomNumberGenerator()
        var p = ControlProfile.keyboardMouse()
        let triggers: [InputTrigger] = (0..<40).map { .key(UInt16($0)) } + (0..<5).map { .mouse($0) } + [.scrollUp, .scrollDown]
        for _ in 0..<20_000 {
            let t = triggers.randomElement(using: &rng)!
            let a = PSAction.allCases.randomElement(using: &rng)!
            switch Int.random(in: 0..<10, using: &rng) {
            case 0: p.unbind(a)
            case 1: p.unbind(a, slot: Int.random(in: 0...1, using: &rng))
            default: p.bind(t, to: a, slot: Int.random(in: 0...1, using: &rng), resolution: Bool.random(using: &rng) ? .swap : .replace)
            }
        }
        var seen = Set<InputTrigger>()
        for list in p.bindings.values {
            XCTAssertFalse(list.isEmpty)
            XCTAssertLessThanOrEqual(list.count, 2)
            for t in list { XCTAssertTrue(seen.insert(t).inserted) }
        }
    }

    func testTriggerRawValues() {
        for t: InputTrigger in [.key(0), .key(126), .mouse(0), .mouse(4), .scrollUp, .scrollDown] {
            XCTAssertEqual(InputTrigger(rawValue: t.rawValue), t)
        }
        XCTAssertNil(InputTrigger(rawValue: "key:x"))
        XCTAssertNil(InputTrigger(rawValue: "joystick:1"))
        XCTAssertNil(InputTrigger(rawValue: "scroll:left"))
    }

    // MARK: Saving, migration, import / export

    func testProfilesSurviveSaveAndLoad() throws {
        var prefs = SettingsStore.StoredPreferences()
        var gta = prefs.controlProfiles.first { $0.kind == .gta6 }!
        gta.bind(.key(14), to: .triangle)
        gta.mouse.sensitivity = 2.5
        gta.sticks.rightDeadZone = 0.1
        prefs.activeControlProfile = gta
        let data = try JSONEncoder().encode(prefs)
        let loaded = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: data)
        XCTAssertEqual(loaded.activeControlProfile, gta)
        XCTAssertEqual(loaded.controlProfiles.count, prefs.controlProfiles.count)
        // Other profiles are untouched by GTA 6 edits.
        XCTAssertEqual(loaded.controlProfiles.first { $0.kind == .fps }, ControlProfile.fps())
    }

    func testOlderSettingsMigrateKeysAndGainGTA6() throws {
        var old = SettingsStore.StoredPreferences()
        old.keyMap = [13: "cross", 0: "circle"]
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
        json.removeValue(forKey: "controlProfiles")
        json.removeValue(forKey: "activeControlProfileID")
        let loaded = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(loaded.activeControlProfile.kind, .standard)
        XCTAssertEqual(loaded.activeControlProfile.triggers(for: .cross), [.key(13)])
        XCTAssertEqual(loaded.activeControlProfile.triggers(for: .circle), [.key(0)])
        XCTAssertTrue(loaded.controlProfiles.contains { $0.kind == .gta6 })

        // Saved list missing a built-in (e.g. from a test build): it is added back.
        let partial = SettingsStore.StoredPreferences.ensuringBuiltIns([ControlProfile.fps()], keyMap: [:])
        XCTAssertEqual(Set(partial.map(\.kind)), [.standard, .keyboardMouse, .fps, .gta6, .custom])
    }

    func testImportExport() throws {
        var p = ControlProfile.fps()
        p.name = "Mon FPS"
        let data = try p.exportData()
        let imported = try ControlProfile.importing(data)
        XCTAssertNotEqual(imported.id, p.id, "an import never overwrites an existing profile")
        XCTAssertEqual(imported.kind, .user)
        XCTAssertEqual(imported.name, "Mon FPS")
        XCTAssertEqual(imported.bindings, p.bindings)
        XCTAssertEqual(imported.mouse, p.mouse)
        XCTAssertThrowsError(try ControlProfile.importing(Data("{\"format\":\"other\",\"version\":1,\"profile\":{}}".utf8)))
        XCTAssertThrowsError(try ControlProfile.importing(Data("not json".utf8)))
    }

    func testProfileChangeReappliesInput() {
        let old = SettingsStore.StoredPreferences()
        var new = old
        new.activeControlProfileID = ControlProfile.keyboardMouse().id
        XCTAssertTrue(PreferenceChanges(old: old, new: new).input)
        new = old
        var p = new.activeControlProfile
        p.mouse.invertY = true
        new.activeControlProfile = p
        XCTAssertTrue(PreferenceChanges(old: old, new: new).input)
    }

    // MARK: Keyboard / mouse → controller state

    func testKeysMakeNormalisedSticksAndTriggerPressure() {
        var tuning = StickTuning()
        var s = KeyboardMouseMapper.makeState(actions: [.leftStickUp, .leftStickRight, .r2, .cross],
                                              sticks: tuning, mouseTarget: .none, mouseStick: (0, 0))
        XCTAssertTrue(s.buttons.contains(.cross))
        XCTAssertEqual(s.r2Analog, 255)
        XCTAssertEqual(s.l2Analog, 0)
        // Diagonal stays on the unit circle (≈ 0.707 per axis), not a 141 % corner.
        XCTAssertEqual(Double(s.leftStickX) / 32767, 0.7071, accuracy: 0.001)
        XCTAssertEqual(Double(s.leftStickY) / 32767, -0.7071, accuracy: 0.001)

        tuning.keyTriggerPressure = 0.5
        tuning.keyStickAmount = 0.5
        s = KeyboardMouseMapper.makeState(actions: [.leftStickUp, .l2], sticks: tuning, mouseTarget: .none, mouseStick: (0, 0))
        XCTAssertEqual(s.l2Analog, 128)
        XCTAssertEqual(s.leftStickY, -16384)

        // Opposite keys cancel out.
        s = KeyboardMouseMapper.makeState(actions: [.rightStickLeft, .rightStickRight], sticks: StickTuning(), mouseTarget: .none, mouseStick: (0, 0))
        XCTAssertEqual(s.rightStickX, 0)
    }

    func testMouseDrivesChosenStick() {
        var s = KeyboardMouseMapper.makeState(actions: [.rightStickUp], sticks: StickTuning(), mouseTarget: .rightStick, mouseStick: (0.5, 0.25))
        XCTAssertEqual(s.rightStickX, 16384)
        XCTAssertEqual(s.rightStickY, 8192)
        s = KeyboardMouseMapper.makeState(actions: [], sticks: StickTuning(), mouseTarget: .leftStick, mouseStick: (-1, 0))
        XCTAssertEqual(s.leftStickX, -32767)
        XCTAssertEqual(s.rightStickX, 0)
        // Mouse still: keys keep the stick.
        s = KeyboardMouseMapper.makeState(actions: [.rightStickUp], sticks: StickTuning(), mouseTarget: .rightStick, mouseStick: (0, 0))
        XCTAssertEqual(s.rightStickY, -32767)
    }

    func testMouseFilter() {
        var settings = MouseSettings()
        settings.smoothing = 0
        settings.deadZone = 0.1
        var f = MouseStickFilter(settings: settings)
        XCTAssertEqual(f.sample(dt: 0.008).x, 0)

        f.feed(dx: 4, dy: 0)                       // slow move to the right
        let slow = f.sample(dt: 0.008)
        XCTAssertGreaterThan(slow.x, 0.1, "jumps over the dead zone at once")
        XCTAssertEqual(slow.y, 0, accuracy: 1e-9)

        f.feed(dx: 400, dy: 0)                     // fast flick: full deflection
        XCTAssertEqual(f.sample(dt: 0.008).x, 1, accuracy: 1e-9)

        _ = f.sample(dt: 0.008)
        XCTAssertEqual(f.sample(dt: 0.008).x, 0, "stops when the mouse stops")

        settings.invertY = true
        f.settings = settings
        f.feed(dx: 0, dy: 5)
        XCTAssertLessThan(f.sample(dt: 0.008).y, 0)

        // Higher sensitivity → further for the same movement.
        var low = MouseStickFilter(settings: settings), high = MouseStickFilter(settings: { var s = settings; s.sensitivity = 3; return s }())
        low.feed(dx: 3, dy: 0); high.feed(dx: 3, dy: 0)
        XCTAssertGreaterThan(high.sample(dt: 0.008).x, low.sample(dt: 0.008).x)
    }

    func testLongSessionStaysBounded() {
        var settings = MouseSettings()
        settings.acceleration = 3
        settings.sensitivity = 5
        var f = MouseStickFilter(settings: settings)
        var rng = SystemRandomNumberGenerator()
        // ~25 minutes of 125 Hz sampling with random bursts and pauses.
        for i in 0..<187_500 {
            if i % 7 != 0 { f.feed(dx: Double.random(in: -900...900, using: &rng), dy: Double.random(in: -900...900, using: &rng)) }
            let v = f.sample(dt: Double.random(in: 0.001...0.05, using: &rng))
            XCTAssertFalse(v.x.isNaN || v.y.isNaN)
            XCTAssertLessThanOrEqual(abs(v.x), 1)
            XCTAssertLessThanOrEqual(abs(v.y), 1)
            if i % 50_000 == 0 {
                let s = KeyboardMouseMapper.makeState(actions: Set(PSAction.allCases), sticks: StickTuning(), mouseTarget: .rightStick, mouseStick: v)
                XCTAssertLessThanOrEqual(abs(Int(s.rightStickX)), 32767)
            }
        }
    }

    // MARK: Stick tuning (physical controllers)

    func testStickTuning() {
        var phys = DSGamepadState()
        phys.leftStickX = 16000; phys.rightStickY = -3000; phys.l2Analog = 40; phys.r2Analog = 200
        XCTAssertEqual(StickTuning().apply(to: phys).leftStickX, 16000, "identity leaves values untouched")

        var t = StickTuning()
        t.rightDeadZone = 0.15
        t.triggerThreshold = 0.2
        t.invertRightY = true
        t.leftSensitivity = 1.5
        let out = t.apply(to: phys)
        XCTAssertEqual(out.rightStickY, 0, "inside the dead zone")
        XCTAssertEqual(out.l2Analog, 0, "under the trigger threshold")
        XCTAssertGreaterThan(out.r2Analog, 0)
        XCTAssertLessThan(out.r2Analog, 255, "trigger stays analog")
        XCTAssertGreaterThan(out.leftStickX, 16000)
        XCTAssertLessThan(out.leftStickX, 32767, "stick stays analog")

        phys.rightStickY = -20000
        XCTAssertGreaterThan(t.apply(to: phys).rightStickY, 0, "inverted")
    }

    func testPhysicalControllerAndKeyboardCoexist() {
        let router = InputRouter()
        let pad = ObjectIdentifier(NSObject())
        var phys = DSGamepadState()
        phys.buttons = [.cross]
        phys.leftStickX = 20000
        router.controllerChanged(pad, physical: phys)
        var keys = DSGamepadState()
        keys.buttons = [.triangle]
        keys.rightStickX = -32767
        router.keyboardChanged(keys)
        var merged = router.mergedState()
        XCTAssertEqual(merged.buttons, [.cross, .triangle])
        XCTAssertEqual(merged.leftStickX, 20000)
        XCTAssertEqual(merged.rightStickX, -32767)

        var t = StickTuning()
        t.leftDeadZone = 0.7
        router.setStickTuning(t)
        merged = router.mergedState()
        XCTAssertEqual(merged.leftStickX, 0, "tuning applies to the physical pad")
        XCTAssertEqual(merged.rightStickX, -32767, "but not to keyboard values")

        router.controllerRemoved(pad)
        XCTAssertEqual(router.mergedState().buttons, [.triangle])
    }

    func testLateReportFromDisconnectedControllerIsIgnored() {
        let router = InputRouter()
        let pad = ObjectIdentifier(NSObject())
        var phys = DSGamepadState()
        phys.buttons = [.cross]
        router.controllerAdded(pad)
        router.controllerChanged(pad, physical: phys)
        router.controllerRemoved(pad)
        // A report still queued when the controller went away: the button must not come back.
        router.controllerChanged(pad, physical: phys)
        XCTAssertEqual(router.mergedState().buttons, [])
        // Reconnected (same id): its reports count again.
        router.controllerAdded(pad)
        router.controllerChanged(pad, physical: phys)
        XCTAssertEqual(router.mergedState().buttons, [.cross])
    }

    // MARK: Controller models

    func testModelDetection() {
        XCTAssertEqual(ControllerModel.detect(productCategory: "DualSense", vendorName: "DualSense Wireless Controller"), .dualSense)
        XCTAssertEqual(ControllerModel.detect(productCategory: "DualShock 4", vendorName: "Wireless Controller"), .dualShock4)
        XCTAssertEqual(ControllerModel.detect(productCategory: "Xbox One", vendorName: "Xbox Wireless Controller"), .xbox)
        XCTAssertNil(ControllerModel.detect(productCategory: "Generic", vendorName: "8BitDo"))
    }

    func testXboxNamesFollowFunctionAndWarnForTouchpad() {
        let x = ControllerModel.xbox
        XCTAssertEqual(x.buttonName(.cross), "A")
        XCTAssertEqual(x.buttonName(.circle), "B")
        XCTAssertEqual(x.buttonName(.square), "X")
        XCTAssertEqual(x.buttonName(.triangle), "Y")
        XCTAssertEqual(x.buttonName(.l2), "LT")
        XCTAssertEqual(x.buttonName(.share), "View")
        XCTAssertEqual(x.buttonName(.options), "Menu")
        XCTAssertEqual(x.missingActions(), [.touchpad])
        XCTAssertEqual(ControllerModel.dualSense.buttonName(.share), "Create")
        XCTAssertEqual(ControllerModel.dualShock4.buttonName(.share), "Share")
        XCTAssertTrue(ControllerModel.dualSense.missingActions().isEmpty)
    }

    func testEveryActionHasOneCalloutPerModel() {
        for model in ControllerModel.allCases {
            let g = ControllerGeometry.of(model)
            let spots = BindingSpot.spots(for: model)
            let actions = spots.flatMap(\.actions)
            XCTAssertEqual(actions.count, Set(actions).count, "\(model): action drawn twice")
            XCTAssertEqual(Set(actions), Set(PSAction.allCases).subtracting(model.missingActions()), "\(model): action missing")
            if model == .xbox { XCTAssertFalse(actions.contains(.touchpad), "no touchpad callout on Xbox") }
            for spot in spots {
                if model.missingActions().contains(spot.actions[0]) {
                    XCTAssertNil(spot.anchor(in: g), "no fake control drawn for \(spot.id)")
                    continue
                }
                guard let a = spot.anchor(in: g) else { return XCTFail("\(model) \(spot.id) has no anchor") }
                XCTAssertTrue(CGRect(origin: .zero, size: ControllerGeometry.canvas).contains(a))
                XCTAssertTrue(g.bodyPath.boundingRect.insetBy(dx: -40, dy: -80).contains(a), "\(model) \(spot.id) off the controller")
            }
        }
    }

    func testOnlyPlayStationLightsAreColourable() {
        XCTAssertTrue(ControllerModel.dualSense.hasColorableLight)
        XCTAssertTrue(ControllerModel.dualShock4.hasColorableLight)
        XCTAssertFalse(ControllerModel.xbox.hasColorableLight)
        XCTAssertTrue(ArtRGB(LightBarColor(r: 0, g: 0, b: 0)).isOff, "a switched-off light gives no glow")
        XCTAssertFalse(ArtRGB(LightBarColor(r: 150, g: 0, b: 255)).isOff)
        XCTAssertEqual(ArtRGB(LightBarColor(r: 255, g: 0, b: 0)), ArtRGB(r: 1, g: 0, b: 0))
        // Each family has its own renderer and geometry.
        for model in ControllerModel.allCases {
            XCTAssertEqual(ControllerArt.renderer(for: model).geometry.model, model)
        }
    }
}
