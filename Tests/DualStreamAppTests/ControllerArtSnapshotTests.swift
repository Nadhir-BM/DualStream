import XCTest
import SwiftUI
@testable import DualStream

/// Renders the bindings board for each controller to PNG files (DS_SNAPSHOT_DIR=… to run).
@MainActor
final class ControllerArtSnapshotTests: XCTestCase {
    func testRenderBoards() throws {
        guard let dir = ProcessInfo.processInfo.environment["DS_SNAPSHOT_DIR"] else { throw XCTSkip("set DS_SNAPSHOT_DIR") }
        for (schemeName, scheme) in [("dark", ColorScheme.dark), ("light", ColorScheme.light)] {
        NSAppearance.current = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        for model in ControllerModel.allCases {
            let lights: [(String, ArtRGB)] = [("red", ArtRGB(LightBarColor(r: 255, g: 0, b: 0))),
                                              ("violet", ArtRGB(LightBarColor(r: 165, g: 80, b: 167)))]
            for (lightName, light) in lights {
                let profile = ControlProfile.keyboardMouse()
                let ambient = model.hasColorableLight ? light : .xboxGreen
                let board = ZStack(alignment: .top) {
                    Color(nsColor: .windowBackgroundColor)
                    VStack(spacing: 6) {
                        SpatialTabBar(tab: .constant(.commands), tint: ambient)
                            .padding(.top, 14)
                        SpatialBoard(model: model, profile: profile, selectedSpotID: "dpad",
                                     listening: nil, pressed: [.cross, .touchpad, .l1, .options, .dpadUp, .dpadLeft, .ps], light: light, tint: ambient, floating: false, linkDrawn: true,
                                     onSelect: { _ in }, onListen: { _ in }, onUnbind: { _ in })
                    }
                }
                .frame(width: 1280, height: 680)
                .environment(\.colorScheme, scheme)
                let r = ImageRenderer(content: board)
                r.scale = 2
                let image = try XCTUnwrap(r.nsImage)
                let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
                let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(model.rawValue)-\(lightName)-\(schemeName).png"))
            }
        }
        }
    }
}
