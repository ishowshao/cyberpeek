import AppKit
import OSLog

private let windowLog = Logger(subsystem: "com.hyoldman.cyberpeek", category: "WindowPlacement")

struct WindowDisplay {
    let id: String
    let visibleFrame: CGRect

    init(id: String, visibleFrame: CGRect) {
        self.id = id
        self.visibleFrame = visibleFrame
    }

    init?(_ screen: NSScreen) {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        self.init(id: CFUUIDCreateString(nil, uuid) as String, visibleFrame: screen.visibleFrame)
    }

    static func containing(_ frame: CGRect, in connected: [Self], reportedID: String?) -> Self? {
        var best = connected.first { $0.id == reportedID }
        var largest: CGFloat = 0
        for display in connected {
            let overlap = display.visibleFrame.intersection(frame)
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if area > largest || (area == largest && display.id == reportedID) {
                best = display
                largest = area
            }
        }
        return best
    }
}

struct DisplayWindowLayout: Codable {
    // Logical points from the top-left of this display's usable desktop.
    var topLeft: CGPoint
    var size: CGSize
    var sidebarWidth: CGFloat

    init(frame: CGRect, display: WindowDisplay, sidebarWidth: CGFloat) {
        topLeft = CGPoint(x: frame.minX - display.visibleFrame.minX, y: display.visibleFrame.maxY - frame.maxY)
        size = frame.size
        self.sidebarWidth = sidebarWidth
    }

    func frame(on display: WindowDisplay) -> CGRect {
        let visible = display.visibleFrame
        let width = min(size.width, visible.width), height = min(size.height, visible.height)
        let x = min(max(0, topLeft.x), visible.width - width)
        let y = min(max(0, topLeft.y), visible.height - height)
        return CGRect(x: visible.minX + x, y: visible.maxY - y - height, width: width, height: height)
    }
}

struct WindowLayout: Codable {
    private(set) var preferredDisplay: String?
    private(set) var lastDisplay: String?
    var displays: [String: DisplayWindowLayout] = [:]

    func destination(in connected: [WindowDisplay]) -> WindowDisplay? {
        connected.first { $0.id == preferredDisplay }
            ?? connected.first { $0.id == lastDisplay }
            ?? connected.first { displays[$0.id] != nil }
            ?? connected.first
    }

    func destinationScreen() -> NSScreen? {
        let screens = NSScreen.screens
        guard let target = destination(in: screens.compactMap(WindowDisplay.init)) else { return nil }
        return screens.first { WindowDisplay($0)?.id == target.id }
    }

    // Moving between connected screens is a new choice. A system move off a
    // disconnected screen, or continuing to use its fallback, preserves that choice.
    mutating func arrive(on id: String, connected: [WindowDisplay]) {
        if preferredDisplay == nil || (lastDisplay != id && connected.contains { $0.id == lastDisplay }) {
            preferredDisplay = id
        }
        lastDisplay = id
    }

    mutating func selectForRestore(in connected: [WindowDisplay]) -> WindowDisplay? {
        guard let display = destination(in: connected) else { return nil }
        // Selecting a fallback at launch does not change the preferred display.
        lastDisplay = display.id
        return display
    }

    func placement(on display: WindowDisplay, defaultSize: CGSize) -> DisplayWindowLayout {
        if let layout = displays[display.id] { return layout }
        let visible = display.visibleFrame
        let frame = CGRect(x: visible.midX - defaultSize.width / 2, y: visible.midY - defaultSize.height / 2,
                           width: defaultSize.width, height: defaultSize.height)
        return DisplayWindowLayout(frame: frame, display: display, sidebarWidth: 260)
    }
}

extension Workbench {
    // Frame notifications can arrive in a burst during display reconfiguration.
    // Read the final screen and geometry together after AppKit has processed them.
    func scheduleLayoutCapture() {
        guard window.isVisible, !applyingWindowLayout, !layoutCaptureScheduled else { return }
        layoutCaptureScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.layoutCaptureScheduled = false
            if self.window.isVisible { self.captureWindowLayout() }
        }
    }

    func captureWindowLayout() {
        guard !applyingWindowLayout, !verifyingStartupPlacement else { return }
        let connected = NSScreen.screens.compactMap(WindowDisplay.init)
        let reported = window.screen.flatMap(WindowDisplay.init)
        guard let display = WindowDisplay.containing(window.frame, in: connected, reportedID: reported?.id) else { return }
        let lostScreen = windowLayout.lastDisplay.map { previous in
            previous != display.id && !connected.contains { $0.id == previous }
        } ?? false
        windowLayout.arrive(on: display.id, connected: connected)
        if lostScreen {
            // Keep the disconnected screen's normal geometry and presentation intact.
            if frameBeforeFullScreen != nil || window.styleMask.contains(.fullScreen) {
                applyAfterFullScreenExit = true
                if window.styleMask.contains(.fullScreen), !exitingFullScreen { window.toggleFullScreen(nil) }
            } else {
                applyNormalFrame(on: display)
            }
            return
        }
        guard frameBeforeFullScreen == nil, !window.styleMask.contains(.fullScreen) else { return }
        windowLayout.displays[display.id] = DisplayWindowLayout(frame: window.frame, display: display, sidebarWidth: sidebarWidth)
    }

    func restoreWindowLayout(_ saved: WindowLayout?) -> Bool {
        guard var layout = saved, let display = layout.selectForRestore(in: NSScreen.screens.compactMap(WindowDisplay.init)) else {
            return false
        }
        windowLayout = layout
        windowLog.notice("Restore preferred=\(layout.preferredDisplay ?? "none", privacy: .public) selected=\(display.id, privacy: .public)")
        applyNormalFrame(on: display)
        return true
    }

    func showRestoredWindow() {
        guard let target = windowLayout.lastDisplay else {
            window.makeKeyAndOrderFront(nil)
            return
        }
        // Ordering and activation can reposition a newly visible window. Do not
        // record that intermediate screen as a user move or lose the intended frame.
        verifyingStartupPlacement = true
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer { self.verifyingStartupPlacement = false }
            guard self.window.isVisible, !self.window.inLiveResize, self.frameBeforeFullScreen == nil,
                  let display = NSScreen.screens.compactMap(WindowDisplay.init).first(where: { $0.id == target }) else { return }
            let expected = self.windowLayout.placement(on: display, defaultSize: Self.defaultWindowSize).frame(on: display)
            let presented = self.window.screen.flatMap(WindowDisplay.init)?.id
            if presented != target || self.window.frame != expected {
                self.applyNormalFrame(on: display)
            }
            let final = self.window.screen.flatMap(WindowDisplay.init)?.id ?? "none"
            windowLog.notice("Presented screen=\(presented ?? "none", privacy: .public) final=\(final, privacy: .public) activeSpace=\(self.window.isOnActiveSpace) frame=\(NSStringFromRect(self.window.frame), privacy: .public)")
        }
    }

    func logSavedWindowPlacement() {
        windowLog.notice("Save preferred=\(self.windowLayout.preferredDisplay ?? "none", privacy: .public) current=\(self.windowLayout.lastDisplay ?? "none", privacy: .public) frame=\(NSStringFromRect(self.window.frame), privacy: .public)")
    }

    private func applyNormalFrame(on display: WindowDisplay) {
        let placement = windowLayout.placement(on: display, defaultSize: Self.defaultWindowSize)
        applyingWindowLayout = true
        window.setFrame(placement.frame(on: display), display: false)
        setSidebarWidth(placement.sidebarWidth)
        applyingWindowLayout = false
    }

    func windowDidMove(_ notification: Notification) { scheduleLayoutCapture() }
    func windowDidResize(_ notification: Notification) { scheduleLayoutCapture() }
    func windowDidChangeScreen(_ notification: Notification) { scheduleLayoutCapture() }

    func windowWillEnterFullScreen(_ notification: Notification) {
        captureWindowLayout()
        frameBeforeFullScreen = window.frameDescriptor
    }

    func windowWillExitFullScreen(_ notification: Notification) { exitingFullScreen = true }

    func windowDidExitFullScreen(_ notification: Notification) {
        exitingFullScreen = false
        frameBeforeFullScreen = nil
        // AppKit can reinstate the original unconstrained window width on a
        // smaller desktop. Apply the ordinary frame using this display's bounds.
        if let screen = window.screen, let display = WindowDisplay(screen),
           applyAfterFullScreenExit || windowLayout.displays[display.id] != nil {
            applyNormalFrame(on: display)
        }
        applyAfterFullScreenExit = false
        captureWindowLayout()
        completeFullScreenExitForQuit()
    }

    func completeFullScreenExitForQuit() {
        let done = onLeavingFullScreenForQuit
        onLeavingFullScreenForQuit = nil
        done?()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        frameBeforeFullScreen = nil
        applyAfterFullScreenExit = false
        captureWindowLayout()
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        // A disconnect can already be taking the window out of its Space.
        // Retain the fallback geometry until AppKit delivers the successful exit.
        exitingFullScreen = false
        completeFullScreenExitForQuit()
    }
}
