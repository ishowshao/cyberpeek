import AppKit
import XCTest
@testable import CyberPeek

final class WindowLayoutTests: XCTestCase {
    let builtIn = WindowDisplay(id: "internal", visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))
    let wide = WindowDisplay(id: "wide", visibleFrame: CGRect(x: -3200, y: 200, width: 3200, height: 1720))
    let portrait = WindowDisplay(id: "portrait", visibleFrame: CGRect(x: 1440, y: -480, width: 1080, height: 1880))

    @MainActor func testTabStripScrollsHorizontallyWithAMouseWheel() throws {
        let bench = Workbench()
        defer { bench.cancelWorkspaceJobs(); bench.window.orderOut(nil) }
        bench.window.contentView?.layoutSubtreeIfNeeded()
        let scroll = bench.tabScroll
        let content = scroll.contentView
        let width = content.bounds.width
        XCTAssertGreaterThan(width, 0)
        bench.tabs.setFrameSize(NSSize(width: width + 600, height: 35))
        func wheel(_ lines: Int32) throws {
            let cgEvent = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                                                wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0))
            scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cgEvent)))
        }
        try wheel(-1)
        let first = content.bounds.minX
        XCTAssertGreaterThan(first, 0)
        try wheel(-1)
        XCTAssertGreaterThan(content.bounds.minX, first)
        try wheel(1)
        XCTAssertEqual(content.bounds.minX, first, accuracy: 1)
        try wheel(-1000)
        XCTAssertEqual(content.bounds.maxX, bench.tabs.frame.maxX, accuracy: 1)
        try wheel(1000)
        XCTAssertEqual(content.bounds.minX, 0, accuracy: 1)
    }

    func testUnplugResizeQuitReconnectPreservesPreferredDisplayAndNormalFrame() throws {
        let connected = [builtIn, wide, portrait]
        var layout = WindowLayout()
        layout.arrive(on: wide.id, connected: connected)
        let large = CGRect(x: -3120, y: 260, width: 2800, height: 1590)
        layout.displays[wide.id] = DisplayWindowLayout(frame: large, display: wide, sidebarWidth: 416)
        XCTAssertEqual(layout.destination(in: [builtIn])?.id, builtIn.id)
        let firstUse = layout.placement(on: builtIn, defaultSize: CGSize(width: 1600, height: 1000))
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

    @MainActor func testWorkspaceQuitOnFallbackScreenKeepsOfflineLayout() throws {
        let bench = Workbench()
        bench.root = try makeTestWorkspace()
        let screen = try XCTUnwrap(bench.window.screen ?? NSScreen.main)
        let local = try XCTUnwrap(WindowDisplay(screen))
        let big = DisplayWindowLayout(frame: wide.visibleFrame.insetBy(dx: 40, dy: 60), display: wide,
                                      sidebarWidth: 420)
        var layout = WindowLayout()
        layout.arrive(on: wide.id, connected: [wide, local])
        layout.displays[wide.id] = big
        var session = try XCTUnwrap(bench.session)
        session.windowLayout = layout
        bench.restoreSession(session)
        XCTAssertTrue(local.visibleFrame.contains(bench.window.frame))
        let small = CGRect(x: local.visibleFrame.minX + 20, y: local.visibleFrame.minY + 40, width: 844, height: 520)
        bench.window.setFrame(small, display: false)
        let saved = try XCTUnwrap(bench.session?.windowLayout)
        XCTAssertEqual(saved.lastDisplay, local.id)
        XCTAssertEqual(saved.preferredDisplay, wide.id)
        XCTAssertEqual(saved.displays[local.id]?.frame(on: local), small)
        XCTAssertEqual(saved.displays[wide.id]?.frame(on: wide), big.frame(on: wide))
    }

    func testExpandedWindowOnEitherUpperDisplayWinsOverStaleReportedScreen() {
        let left = WindowDisplay(id: "left", visibleFrame: CGRect(x: -1760, y: 900, width: 2560, height: 1410))
        let right = WindowDisplay(id: "right", visibleFrame: CGRect(x: 800, y: 900, width: 2560, height: 1410))
        let screens = [builtIn, left, right]
        for target in [left, right] {
            XCTAssertEqual(WindowDisplay.containing(target.visibleFrame, in: screens, reportedID: builtIn.id)?.id, target.id)
        }
        XCTAssertEqual(WindowDisplay.containing(left.visibleFrame, in: [builtIn], reportedID: builtIn.id)?.id, builtIn.id)
    }

    @MainActor func testFirstPresentationKeepsSavedGeometryAndIgnoresLegacyFullscreenFlag() async throws {
        let bench = Workbench()
        defer { bench.window.orderOut(nil) }
        let target = try XCTUnwrap(WindowDisplay(try XCTUnwrap(NSScreen.main)))
        let intended = target.visibleFrame.insetBy(dx: 75, dy: 70)
        var layout = WindowLayout()
        layout.arrive(on: target.id, connected: [target])
        layout.displays[target.id] = DisplayWindowLayout(frame: intended, display: target, sidebarWidth: 290)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(layout)) as? [String: Any])
        var entries = try XCTUnwrap(json["displays"] as? [String: [String: Any]])
        entries[target.id]?["fullScreen"] = true // v0.1.10
        json["displays"] = entries
        let legacy = try JSONDecoder().decode(WindowLayout.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(bench.restoreWindowLayout(legacy))
        bench.showRestoredWindow()
        // A system move while ordering the window must not become its saved placement.
        bench.window.setFrame(intended.insetBy(dx: 45, dy: 35), display: false)
        bench.captureWindowLayout()
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertEqual(bench.window.frame, intended)
        XCTAssertEqual(bench.windowLayout.displays[target.id]?.frame(on: target), intended)
        XCTAssertFalse(bench.window.styleMask.contains(.fullScreen))
    }

    @MainActor func testQuitCompletesNativeExitAndPreservesOrdinaryGeometry() async throws {
        let bench = Workbench()
        bench.window.makeKeyAndOrderFront(nil)
        defer { bench.window.orderOut(nil) }
        let normal = bench.window.frame
        let entered = expectation(forNotification: NSWindow.didEnterFullScreenNotification, object: bench.window)
        bench.window.toggleFullScreen(nil)
        await fulfillment(of: [entered], timeout: 6)
        XCTAssertTrue(bench.window.styleMask.contains(.fullScreen))
        let ready = expectation(description: "Quit can finish")
        AppDelegate.leaveFullScreenForQuit([bench][...]) { ready.fulfill() }
        await fulfillment(of: [ready], timeout: 5)
        XCTAssertFalse(bench.window.styleMask.contains(.fullScreen))
        XCTAssertEqual(bench.window.frame, normal)
    }

    @MainActor func testUnplugDuringNativeExitKeepsFallbackFrameUntilAppKitFinishes() throws {
        let bench = Workbench()
        let display = try XCTUnwrap(WindowDisplay(try XCTUnwrap(bench.window.screen)))
        let small = CGRect(x: display.visibleFrame.minX + 50, y: display.visibleFrame.minY + 60, width: 900, height: 600)
        bench.window.setFrame(small, display: false)
        bench.captureWindowLayout()
        bench.windowWillEnterFullScreen(Notification(name: NSWindow.willEnterFullScreenNotification))
        bench.window.setFrame(display.visibleFrame, display: false)
        bench.applyAfterFullScreenExit = true
        bench.windowWillExitFullScreen(Notification(name: NSWindow.willExitFullScreenNotification))
        bench.windowDidFailToExitFullScreen(bench.window)
        bench.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification))
        XCTAssertEqual(bench.window.frame, small)
        XCTAssertEqual(bench.windowLayout.displays[display.id]?.frame(on: display), small)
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
