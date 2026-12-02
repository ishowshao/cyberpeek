import AppKit
import XCTest
@testable import CyberPeek

final class WindowLayoutTests: XCTestCase {
    let builtIn = WindowDisplay(id: "internal", visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))
    let wide = WindowDisplay(id: "wide", visibleFrame: CGRect(x: -3200, y: 200, width: 3200, height: 1720))
    let portrait = WindowDisplay(id: "portrait", visibleFrame: CGRect(x: 1440, y: -480, width: 1080, height: 1880))

    func testUnplugResizeQuitReconnectPreservesPreferredFullScreenAndNormalFrame() throws {
        let connected = [builtIn, wide, portrait]
        var layout = WindowLayout()
        layout.arrive(on: wide.id, connected: connected)
        let large = CGRect(x: -3120, y: 260, width: 2800, height: 1590)
        layout.displays[wide.id] = DisplayWindowLayout(frame: large, display: wide, sidebarWidth: 416, fullScreen: true)
        XCTAssertEqual(layout.destination(in: [builtIn])?.id, builtIn.id)
        let firstUse = layout.placement(on: builtIn, defaultSize: CGSize(width: 1600, height: 1000))
        XCTAssertFalse(firstUse.fullScreen)
        XCTAssertTrue(builtIn.visibleFrame.contains(firstUse.frame(on: builtIn)))
        layout.arrive(on: builtIn.id, connected: [builtIn])
        let small = CGRect(x: 80, y: 100, width: 900, height: 600)
        layout.displays[builtIn.id] = DisplayWindowLayout(frame: small, display: builtIn, sidebarWidth: 205)
        layout.arrive(on: builtIn.id, connected: connected) // reconnect while editing
        let saved = try JSONDecoder().decode(WindowLayout.self, from: JSONEncoder().encode(layout))
        let target = try XCTUnwrap(saved.destination(in: connected))
        XCTAssertEqual(target.id, wide.id)
        let restored = try XCTUnwrap(saved.displays[target.id])
        XCTAssertEqual(restored.frame(on: target), large)
        XCTAssertEqual(restored.sidebarWidth, 416)
        XCTAssertTrue(restored.fullScreen)
        XCTAssertEqual(saved.displays[builtIn.id]?.frame(on: builtIn), small)

        XCTAssertEqual(layout.selectForRestore(in: connected)?.id, wide.id)
        layout.arrive(on: portrait.id, connected: connected)
        XCTAssertEqual(layout.destination(in: connected)?.id, portrait.id)
    }

    func testMissingPreferredDisplayUsesAnAvailableSavedLayoutBeforeAnUnfamiliarScreen() {
        var layout = WindowLayout()
        layout.arrive(on: portrait.id, connected: [wide, portrait])
        layout.displays[portrait.id] = DisplayWindowLayout(frame: portrait.visibleFrame, display: portrait, sidebarWidth: 320)
        layout.arrive(on: wide.id, connected: [wide, portrait])
        XCTAssertEqual(layout.selectForRestore(in: [builtIn, portrait])?.id, portrait.id)
        XCTAssertEqual(layout.preferredDisplay, wide.id)
        XCTAssertNil(layout.selectForRestore(in: []))
        XCTAssertEqual(layout.selectForRestore(in: [builtIn, portrait, wide])?.id, wide.id)
    }

    @MainActor func testWorkspaceQuitOnFallbackScreenKeepsOfflineFullScreenLayout() throws {
        let bench = Workbench()
        bench.root = try makeTestWorkspace()
        let screen = try XCTUnwrap(bench.window.screen ?? NSScreen.main)
        let local = try XCTUnwrap(WindowDisplay(screen))
        let big = DisplayWindowLayout(frame: wide.visibleFrame.insetBy(dx: 40, dy: 60), display: wide,
                                      sidebarWidth: 420, fullScreen: true)
        var layout = WindowLayout()
        layout.arrive(on: wide.id, connected: [wide, local])
        layout.displays[wide.id] = big
        var session = try XCTUnwrap(bench.session)
        session.windowLayout = layout
        bench.restoreSession(session)
        XCTAssertFalse(bench.requestsFullScreen)
        XCTAssertTrue(local.visibleFrame.contains(bench.window.frame))
        let small = CGRect(x: local.visibleFrame.minX + 20, y: local.visibleFrame.minY + 40, width: 844, height: 520)
        bench.window.setFrame(small, display: false)
        let saved = try XCTUnwrap(bench.session?.windowLayout)
        XCTAssertEqual(saved.lastDisplay, local.id)
        XCTAssertEqual(saved.preferredDisplay, wide.id)
        XCTAssertEqual(saved.displays[local.id]?.frame(on: local), small)
        XCTAssertEqual(saved.displays[wide.id]?.frame(on: wide), big.frame(on: wide))
        XCTAssertEqual(saved.displays[wide.id]?.fullScreen, true)
    }

    func testWindowStaysOnSameDisplayAfterRearrangementAndFitsAfterScaling() {
        let position = DisplayWindowLayout(frame: CGRect(x: -3070, y: 850, width: 1400, height: 980),
                                          display: wide, sidebarWidth: 350)
        let moved = WindowDisplay(id: wide.id, visibleFrame: CGRect(x: 1440, y: -44, width: 3200, height: 1720))
        XCTAssertEqual(position.frame(on: moved), CGRect(x: 1570, y: 606, width: 1400, height: 980))
        let scaled = WindowDisplay(id: wide.id, visibleFrame: CGRect(x: -1000, y: 20, width: 1000, height: 700))
        XCTAssertEqual(position.frame(on: scaled), scaled.visibleFrame)
    }
}
