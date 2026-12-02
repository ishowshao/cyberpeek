import AppKit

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
}

struct DisplayWindowLayout: Codable {
    // Logical points from the top-left of this display's usable desktop.
    var topLeft: CGPoint
    var size: CGSize
    var sidebarWidth: CGFloat
    var fullScreen: Bool

    init(frame: CGRect, display: WindowDisplay, sidebarWidth: CGFloat, fullScreen: Bool = false) {
        topLeft = CGPoint(x: frame.minX - display.visibleFrame.minX, y: display.visibleFrame.maxY - frame.maxY)
        size = frame.size
        self.sidebarWidth = sidebarWidth
        self.fullScreen = fullScreen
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
        guard !applyingWindowLayout, let screen = window.screen, let display = WindowDisplay(screen) else { return }
        let connected = NSScreen.screens.compactMap(WindowDisplay.init)
        guard connected.contains(where: { $0.id == display.id }) else { return }
        let lostScreen = windowLayout.lastDisplay.map { previous in
            previous != display.id && !connected.contains { $0.id == previous }
        } ?? false
        windowLayout.arrive(on: display.id, connected: connected)
        if lostScreen {
            // Keep the disconnected screen's normal geometry and presentation intact.
            applyAfterFullScreenExit = window.styleMask.contains(.fullScreen) || fullScreenTransition
            requestPlacement(on: display)
            if window.isVisible { reconcileFullScreen() }
            return
        }
        if fullScreenTransition || requestsFullScreen || window.styleMask.contains(.fullScreen) {
            var placement = windowLayout.placement(on: display, defaultSize: Self.defaultWindowSize)
            if window.styleMask.contains(.fullScreen), !fullScreenTransition {
                placement.sidebarWidth = sidebarWidth
            }
            placement.fullScreen = requestsFullScreen
            windowLayout.displays[display.id] = placement
        } else {
            windowLayout.displays[display.id] = DisplayWindowLayout(frame: window.frame, display: display,
                                                                    sidebarWidth: sidebarWidth)
        }
    }

    func restoreWindowLayout(_ saved: WindowLayout?) -> Bool {
        guard var layout = saved, let display = layout.selectForRestore(in: NSScreen.screens.compactMap(WindowDisplay.init)) else {
            return false
        }
        windowLayout = layout
        requestPlacement(on: display)
        return true
    }

    private func requestPlacement(on display: WindowDisplay) {
        requestsFullScreen = windowLayout.displays[display.id]?.fullScreen ?? false
        if !window.styleMask.contains(.fullScreen), !fullScreenTransition { applyNormalFrame(on: display) }
    }

    private func applyNormalFrame(on display: WindowDisplay) {
        let placement = windowLayout.placement(on: display, defaultSize: Self.defaultWindowSize)
        applyingWindowLayout = true
        window.setFrame(placement.frame(on: display), display: false)
        setSidebarWidth(placement.sidebarWidth)
        applyingWindowLayout = false
    }

    func reconcileFullScreen() {
        guard !fullScreenTransition else { return }
        if window.styleMask.contains(.fullScreen) == requestsFullScreen {
            finishFullScreenRestore()
        } else {
            window.toggleFullScreen(nil)
        }
    }

    func finishFullScreenRestore() {
        let done = onFullScreenRestored
        onFullScreenRestored = nil
        done?()
    }

    func windowDidMove(_ notification: Notification) { scheduleLayoutCapture() }
    func windowDidResize(_ notification: Notification) { scheduleLayoutCapture() }
    func windowDidChangeScreen(_ notification: Notification) { scheduleLayoutCapture() }

    func windowWillEnterFullScreen(_ notification: Notification) {
        if !requestsFullScreen { captureWindowLayout() }
        frameBeforeFullScreen = window.frameDescriptor
        requestsFullScreen = true
        fullScreenTransition = true
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        fullScreenTransition = false
        captureWindowLayout()
        reconcileFullScreen()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        requestsFullScreen = false
        fullScreenTransition = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        fullScreenTransition = false
        frameBeforeFullScreen = nil
        if applyAfterFullScreenExit, let screen = window.screen, let display = WindowDisplay(screen) {
            applyAfterFullScreenExit = false
            applyNormalFrame(on: display)
        }
        captureWindowLayout()
        reconcileFullScreen()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        fullScreenTransition = false
        requestsFullScreen = false
        frameBeforeFullScreen = nil
        captureWindowLayout()
        finishFullScreenRestore()
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        fullScreenTransition = false
        requestsFullScreen = true
        applyAfterFullScreenExit = false
        finishFullScreenRestore()
    }
}
