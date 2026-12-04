// TrackSnap - trackpad gesture window manager for macOS (Swish-style).
// Two-finger gestures while the pointer is over a window's title bar:
//   swipe left / right        -> left / right half
//   swipe up                  -> maximize
//   swipe down                -> restore (if TrackSnap resized it) or minimize
//   swipe diagonally          -> quarter (top-left, top-right, bottom-left, bottom-right)
//   pinch in                  -> close window
//   pinch out                 -> toggle full screen
// The same swipes over an app's icon in the Dock act on that app's window (swipe up opens + maximizes).

import Cocoa
import ApplicationServices
import ServiceManagement

// MARK: - Settings

enum Settings {
    private static let d = UserDefaults.standard
    static var enabled: Bool {
        get { d.object(forKey: "enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "enabled") }
    }
    static var showHUD: Bool {
        get { d.object(forKey: "showHUD") as? Bool ?? true }
        set { d.set(newValue, forKey: "showHUD") }
    }
    static var haptics: Bool {
        get { d.object(forKey: "haptics") as? Bool ?? true }
        set { d.set(newValue, forKey: "haptics") }
    }
    /// Height (points) of the area at the top of a window that counts as the title bar.
    static var titleBarHeight: Double {
        get { d.object(forKey: "titleBarHeight") as? Double ?? 52 }
        set { d.set(newValue, forKey: "titleBarHeight") }
    }
    /// Swipe distance as a fraction of the trackpad (smaller = more sensitive).
    static var swipeThreshold: Double {
        get { d.object(forKey: "swipeThreshold") as? Double ?? 0.10 }
        set { d.set(newValue, forKey: "swipeThreshold") }
    }
}

// MARK: - Log (~/Library/Logs/TrackSnap.log)

enum Log {
    private static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/TrackSnap.log")
    private static let q = DispatchQueue(label: "tracksnap.log")
    private static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()
    static func write(_ msg: String) {
        let line = "\(fmt.string(from: Date())) \(msg)\n"
        q.async {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
            } else {
                try? line.data(using: .utf8)!.write(to: url)
            }
        }
    }
}

// MARK: - Private MultitouchSupport bridge

typealias MTContactCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32

final class Multitouch {
    static let shared = Multitouch()

    private typealias CreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    private typealias RegisterFn = @convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void
    private typealias StartFn = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
    private typealias StopFn = @convention(c) (UnsafeMutableRawPointer) -> Void

    private var handle: UnsafeMutableRawPointer?
    private var devices: [UnsafeMutableRawPointer] = []
    private var deviceList: CFArray?

    /// Raw layout of one touch record (96 bytes): identifier @16, state @20, normalized x @32, y @36.
    static let touchStride = 96

    static let callback: MTContactCallback = { _, data, count, timestamp, _ in
        var points: [CGPoint] = []
        if let data = data, count > 0 {
            for i in 0..<Int(count) {
                let base = data.advanced(by: i * Multitouch.touchStride)
                let state = base.load(fromByteOffset: 20, as: Int32.self)
                // 3 = hovering, 4 = making contact, 5 = touching; 6/7 = lifting
                if state >= 3 && state <= 5 {
                    let x = base.load(fromByteOffset: 32, as: Float.self)
                    let y = base.load(fromByteOffset: 36, as: Float.self)
                    points.append(CGPoint(x: CGFloat(x), y: CGFloat(y)))
                }
            }
        }
        GestureEngine.shared.handle(points)
        return 0
    }

    @discardableResult
    func start() -> Bool {
        stop()
        if handle == nil {
            handle = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
        }
        guard let h = handle,
              let c = dlsym(h, "MTDeviceCreateList"),
              let r = dlsym(h, "MTRegisterContactFrameCallback"),
              let s = dlsym(h, "MTDeviceStart") else { return false }
        let createList = unsafeBitCast(c, to: CreateListFn.self)
        let register = unsafeBitCast(r, to: RegisterFn.self)
        let startDev = unsafeBitCast(s, to: StartFn.self)

        guard let list = createList()?.takeRetainedValue() else { return false }
        deviceList = list
        for i in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
            let dev = UnsafeMutableRawPointer(mutating: raw)
            register(dev, Multitouch.callback)
            startDev(dev, 0)
            devices.append(dev)
        }
        return !devices.isEmpty
    }

    func stop() {
        guard let h = handle, let s = dlsym(h, "MTDeviceStop") else { devices.removeAll(); return }
        let stopDev = unsafeBitCast(s, to: StopFn.self)
        for dev in devices { stopDev(dev) }
        devices.removeAll()
        deviceList = nil
    }

    var deviceCount: Int { devices.count }
}

// MARK: - Gesture recognition (runs on the multitouch thread)

enum Gesture: String {
    case left = "Left half", right = "Right half", up = "Maximize", down = "Restore / Minimize"
    case upLeft = "Top-left quarter", upRight = "Top-right quarter"
    case downLeft = "Bottom-left quarter", downRight = "Bottom-right quarter"
    case pinchIn = "Close window", pinchOut = "Full screen"
}

final class GestureEngine {
    static let shared = GestureEngine()

    private var tracking = false
    private var blocked = false      // set when 3+ fingers appear; cleared when all fingers lift
    private var fired = false
    private var prevCount = 0
    private var startCentroid = CGPoint.zero
    private var startDistance: CGFloat = 0

    private let pinchInRatio: CGFloat = 0.62
    private let pinchOutRatio: CGFloat = 1.55

    func handle(_ pts: [CGPoint]) {
        let n = pts.count
        defer { prevCount = n }

        if n == 0 { tracking = false; blocked = false; fired = false; return }
        if n > 2 { blocked = true; tracking = false; return }
        if n != 2 || blocked { tracking = false; return }

        let c = CGPoint(x: (pts[0].x + pts[1].x) / 2, y: (pts[0].y + pts[1].y) / 2)
        let dist = hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y)

        if !tracking {
            // Only start a gesture when two fingers land (not when going from 3 down to 2).
            guard prevCount < 2 else { return }
            tracking = true; fired = false
            startCentroid = c; startDistance = max(dist, 0.0001)
            return
        }
        guard !fired, Settings.enabled else { return }

        let ratio = dist / startDistance
        let dx = c.x - startCentroid.x
        let dy = c.y - startCentroid.y          // trackpad y grows upward
        let moved = hypot(dx, dy)

        var g: Gesture?
        if ratio < pinchInRatio && moved < 0.15 { g = .pinchIn }
        else if ratio > pinchOutRatio && moved < 0.15 { g = .pinchOut }
        else if moved > CGFloat(Settings.swipeThreshold) && ratio > 0.8 && ratio < 1.25 {
            let ax = abs(dx), ay = abs(dy)
            if ax > ay * 2 { g = dx < 0 ? .left : .right }
            else if ay > ax * 2 { g = dy > 0 ? .up : .down }
            else { g = dy > 0 ? (dx < 0 ? .upLeft : .upRight) : (dx < 0 ? .downLeft : .downRight) }
        }
        if let g = g {
            fired = true
            Log.write("gesture detected: \(g)")
            DispatchQueue.main.async { WindowManager.perform(g) }
        }
    }
}

// MARK: - Window control via Accessibility API

enum WindowManager {
    private static let systemWide = AXUIElementCreateSystemWide()
    private static var savedFrames: [CFHashCode: CGRect] = [:]

    static func perform(_ g: Gesture) {
        guard AXIsProcessTrusted() else {
            Log.write("  not trusted for Accessibility")
            HUD.shared.show("Allow TrackSnap in Accessibility settings"); return
        }
        if handleDock(g) { Log.write("  handled as Dock gesture"); return }
        guard let win = titleBarWindowUnderCursor() else { Log.write("  no title bar / Dock icon under pointer"); return }
        Log.write("  applying to window under pointer")
        apply(g, to: win)
    }

    // Applies a gesture to one window. Shared by title-bar and Dock gestures.
    private static func apply(_ g: Gesture, to win: AXUIElement, label: String? = nil) {
        guard let frame = frame(of: win) else { return }
        let key = CFHash(win)
        let vf = visibleFrameTopLeft()

        switch g {
        case .pinchIn:
            if let btn = element(win, kAXCloseButtonAttribute) {
                AXUIElementPerformAction(btn, kAXPressAction as CFString)
            }
        case .pinchOut:
            let isFull = (copyAttr(win, "AXFullScreen") as? Bool) ?? false
            AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, (isFull ? kCFBooleanFalse : kCFBooleanTrue)!)
        case .down:
            if let old = savedFrames[key] {
                setFrame(win, old); savedFrames[key] = nil
            } else {
                AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            }
        default:
            if savedFrames[key] == nil { savedFrames[key] = frame }
            let halfW = (vf.width / 2).rounded(), halfH = (vf.height / 2).rounded()
            let target: CGRect
            switch g {
            case .left:      target = CGRect(x: vf.minX, y: vf.minY, width: halfW, height: vf.height)
            case .right:     target = CGRect(x: vf.minX + halfW, y: vf.minY, width: vf.width - halfW, height: vf.height)
            case .up:        target = vf
            case .upLeft:    target = CGRect(x: vf.minX, y: vf.minY, width: halfW, height: halfH)
            case .upRight:   target = CGRect(x: vf.minX + halfW, y: vf.minY, width: vf.width - halfW, height: halfH)
            case .downLeft:  target = CGRect(x: vf.minX, y: vf.minY + halfH, width: halfW, height: vf.height - halfH)
            case .downRight: target = CGRect(x: vf.minX + halfW, y: vf.minY + halfH, width: vf.width - halfW, height: vf.height - halfH)
            default: return
            }
            setFrame(win, target)
        }
        feedback(label ?? g.rawValue)
    }

    private static func feedback(_ text: String) {
        if Settings.haptics {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        HUD.shared.show(text)
    }

    // MARK: Dock gestures (pointer over an app icon in the Dock)
    //   swipe up         -> open / show the app and maximize its window
    //   swipe down       -> restore, else minimize its window
    //   swipe left/right -> show the app, snap its window to that half (diagonals: quarters)
    //   pinch out        -> show the app, full screen
    //   pinch in         -> hide the app (never quits)

    private static func handleDock(_ g: Gesture) -> Bool {
        guard let item = dockItemUnderCursor() else { return false }

        guard let app = item.app else {
            // App not running: swipe up launches it, then maximizes the first window.
            if g == .up, let url = item.url {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { app, _ in
                    guard let app = app else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if let w = WindowManager.bringForward(app).window { WindowManager.apply(.up, to: w) }
                    }
                }
                feedback("Opening…")
            }
            return true
        }

        if g == .pinchIn { app.hide(); feedback("Hide app"); return true }
        if g == .down {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            if let w = element(ax, kAXFocusedWindowAttribute) ?? element(ax, kAXMainWindowAttribute) {
                apply(.down, to: w)
            } else { app.hide(); feedback("Hide app") }
            return true
        }

        let r = bringForward(app)
        if let w = r.window {
            // A window coming back from the Dock or from hiding animates first; wait for it.
            let delay = r.wasHiddenOrMinimized ? 0.45 : 0.05
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { WindowManager.apply(g, to: w) }
        } else if let url = app.bundleURL {
            // Running with no windows (e.g. Finder): ask it to reopen one, then act on it.
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    if let w = WindowManager.bringForward(app).window { WindowManager.apply(g, to: w) }
                }
            }
        }
        return true
    }

    private static func dockItemUnderCursor() -> (app: NSRunningApplication?, url: URL?)? {
        let p = cursorTopLeft()
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(p.x), Float(p.y), &hit) == .success,
              var el = hit else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.dock" else { return nil }
        for _ in 0..<5 {
            if (copyAttr(el, kAXRoleAttribute) as? String) == "AXDockItem" { break }
            guard let parent = element(el, kAXParentAttribute) else { return nil }
            el = parent
        }
        guard (copyAttr(el, kAXRoleAttribute) as? String) == "AXDockItem",
              (copyAttr(el, kAXSubroleAttribute) as? String) == "AXApplicationDockItem" else { return nil }

        var url: URL?
        if let u = copyAttr(el, kAXURLAttribute) {
            if CFGetTypeID(u) == CFURLGetTypeID() { url = (u as! CFURL) as URL }
            else if let str = u as? String { url = URL(string: str) }
        }
        let title = copyAttr(el, kAXTitleAttribute) as? String
        let app = NSWorkspace.shared.runningApplications.first { a in
            if let u = url, let b = a.bundleURL { return b.standardizedFileURL.path == u.standardizedFileURL.path }
            return title != nil && a.localizedName == title
        }
        return (app, url)
    }

    private static func bringForward(_ app: NSRunningApplication) -> (window: AXUIElement?, wasHiddenOrMinimized: Bool) {
        var changed = false
        if app.isHidden { app.unhide(); changed = true }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        var win = element(ax, kAXFocusedWindowAttribute) ?? element(ax, kAXMainWindowAttribute)
        if win == nil, let list = copyAttr(ax, kAXWindowsAttribute) as? [AXUIElement] {
            win = list.first(where: { (copyAttr($0, kAXSubroleAttribute) as? String) == "AXStandardWindow" }) ?? list.first
        }
        if let w = win, (copyAttr(w, kAXMinimizedAttribute) as? Bool) == true {
            AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            changed = true
        }
        AXUIElementSetAttributeValue(ax, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if let w = win { AXUIElementPerformAction(w, kAXRaiseAction as CFString) }
        app.activate(options: [])
        return (win, changed)
    }

    // Pointer position in top-left-origin global coordinates (what AX uses).
    private static func cursorTopLeft() -> CGPoint {
        let m = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: m.x, y: primaryHeight - m.y)
    }

    private static func visibleFrameTopLeft() -> CGRect {
        let m = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(m, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        let primaryHeight = NSScreen.screens.first?.frame.height ?? vf.maxY
        return CGRect(x: vf.minX, y: primaryHeight - vf.maxY, width: vf.width, height: vf.height)
    }

    private static func titleBarWindowUnderCursor() -> AXUIElement? {
        let p = cursorTopLeft()
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(p.x), Float(p.y), &hit) == .success,
              var el = hit else { return nil }
        var window: AXUIElement?
        for _ in 0..<20 {
            if (copyAttr(el, kAXRoleAttribute) as? String) == (kAXWindowRole as String) { window = el; break }
            if let w = element(el, kAXWindowAttribute) { window = w; break }
            guard let parent = element(el, kAXParentAttribute) else { break }
            el = parent
        }
        guard let w = window, let f = frame(of: w) else { return nil }
        guard p.y >= f.minY && p.y <= f.minY + CGFloat(Settings.titleBarHeight) else { return nil }
        return w
    }

    private static func copyAttr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    private static func element(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = copyAttr(e, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private static func frame(of w: AXUIElement) -> CGRect? {
        guard let p = copyAttr(w, kAXPositionAttribute), let s = copyAttr(w, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    private static func setFrame(_ w: AXUIElement, _ r: CGRect) {
        var pos = r.origin, size = r.size
        guard let pv = AXValueCreate(.cgPoint, &pos), let sv = AXValueCreate(.cgSize, &size) else { return }
        // Size, then position, then size again: some apps clamp size to the current screen position.
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
        AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
    }
}

// MARK: - On-screen feedback

final class HUD {
    static let shared = HUD()
    private var panel: NSPanel?
    private let label = NSTextField(labelWithString: "")
    private var hideWork: DispatchWorkItem?

    func show(_ text: String) {
        guard Settings.showHUD else { return }
        let p = panel ?? makePanel()
        label.stringValue = text
        label.sizeToFit()
        let w = label.frame.width + 32, h: CGFloat = 36
        let m = NSEvent.mouseLocation
        p.setFrame(NSRect(x: m.x - w / 2, y: m.y + 26, width: w, height: h), display: true)
        label.frame = NSRect(x: 16, y: (h - label.frame.height) / 2, width: label.frame.width, height: label.frame.height)
        p.alphaValue = 1
        p.orderFrontRegardless()
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak p] in
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                p?.animator().alphaValue = 0
            }, completionHandler: { p?.orderOut(nil) })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let bg = NSVisualEffectView()
        bg.material = .hudWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 10
        bg.layer?.masksToBounds = true
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .labelColor
        bg.addSubview(label)
        p.contentView = bg
        panel = p
        return p
    }
}

// MARK: - Menu bar app

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var accItem: NSMenuItem?
    private var restartItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "hand.draw", accessibilityDescription: "TrackSnap")
        rebuildMenu()

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)

        let ok = Multitouch.shared.start()
        Log.write("launch: accessibility=\(AXIsProcessTrusted()) trackpad listener=\(ok) devices=\(Multitouch.shared.deviceCount)")

        // Trackpad callbacks stop after sleep; restart them on wake and on display changes.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { Multitouch.shared.start() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Multitouch.shared.start() }
        }
    }

    private func rebuildMenu() {
        let menu = NSMenu()

        let header = NSMenuItem(title: "TrackSnap", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        menu.addItem(toggle("Gestures enabled", Settings.enabled, #selector(toggleEnabled)))
        menu.addItem(toggle("Show feedback label", Settings.showHUD, #selector(toggleHUD)))
        menu.addItem(toggle("Haptic feedback", Settings.haptics, #selector(toggleHaptics)))

        let sens = NSMenuItem(title: "Swipe sensitivity", action: nil, keyEquivalent: "")
        let sensMenu = NSMenu()
        for (title, value) in [("High", 0.07), ("Medium", 0.10), ("Low", 0.15)] {
            let it = NSMenuItem(title: title, action: #selector(setSensitivity(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = value
            it.state = abs(Settings.swipeThreshold - value) < 0.001 ? .on : .off
            sensMenu.addItem(it)
        }
        sens.submenu = sensMenu
        menu.addItem(sens)

        let tb = NSMenuItem(title: "Title bar area", action: nil, keyEquivalent: "")
        let tbMenu = NSMenu()
        for (title, value) in [("Small (32 pt)", 32.0), ("Normal (52 pt)", 52.0), ("Large (80 pt)", 80.0)] {
            let it = NSMenuItem(title: title, action: #selector(setTitleBar(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = value
            it.state = abs(Settings.titleBarHeight - value) < 0.5 ? .on : .off
            tbMenu.addItem(it)
        }
        tb.submenu = tbMenu
        menu.addItem(tb)

        let help = NSMenuItem(title: "Gestures", action: nil, keyEquivalent: "")
        let helpMenu = NSMenu()
        for line in ["Swipe ← / →  : left / right half", "Swipe ↑  : maximize", "Swipe ↓  : restore, or minimize",
                     "Swipe diagonally  : quarters", "Pinch in  : close window", "Pinch out  : full screen",
                     "(two fingers, pointer on the title bar)",
                     "Dock icon ↑ : open + maximize, ↓ : minimize",
                     "Dock icon ← / → : snap to half, pinch in : hide"] {
            let it = NSMenuItem(title: line, action: nil, keyEquivalent: ""); it.isEnabled = false
            helpMenu.addItem(it)
        }
        help.submenu = helpMenu
        menu.addItem(help)

        menu.addItem(.separator())
        if #available(macOS 13.0, *) {
            menu.addItem(toggle("Launch at login", SMAppService.mainApp.status == .enabled, #selector(toggleLogin)))
        }
        let acc = NSMenuItem(title: AXIsProcessTrusted() ? "Accessibility: allowed ✓" : "Allow Accessibility access…",
                             action: #selector(openAccessibility), keyEquivalent: "")
        acc.target = self
        accItem = acc
        menu.addItem(acc)
        let restart = NSMenuItem(title: "Restart trackpad listener (\(Multitouch.shared.deviceCount) device(s))",
                                 action: #selector(restartListener), keyEquivalent: "")
        restart.target = self
        restartItem = restart
        menu.addItem(restart)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit TrackSnap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.delegate = self
        statusItem.menu = menu
    }

    private func toggle(_ title: String, _ on: Bool, _ sel: Selector) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        it.target = self
        it.state = on ? .on : .off
        return it
    }

    @objc private func toggleEnabled() { Settings.enabled.toggle(); rebuildMenu() }
    @objc private func toggleHUD() { Settings.showHUD.toggle(); rebuildMenu() }
    @objc private func toggleHaptics() { Settings.haptics.toggle(); rebuildMenu() }
    @objc private func setSensitivity(_ s: NSMenuItem) { if let v = s.representedObject as? Double { Settings.swipeThreshold = v }; rebuildMenu() }
    @objc private func setTitleBar(_ s: NSMenuItem) { if let v = s.representedObject as? Double { Settings.titleBarHeight = v }; rebuildMenu() }
    @objc private func restartListener() { Multitouch.shared.start(); rebuildMenu() }

    @objc private func openAccessibility() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleLogin() {
        if #available(macOS 13.0, *) {
            do {
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
                else { try SMAppService.mainApp.register() }
            } catch {
                HUD.shared.show("Could not change login item")
            }
        }
        rebuildMenu()
    }
}

extension AppDelegate: NSMenuDelegate {
    // Refresh status lines (accessibility, device count) each time the menu opens.
    func menuNeedsUpdate(_ menu: NSMenu) {
        accItem?.title = AXIsProcessTrusted() ? "Accessibility: allowed ✓" : "Allow Accessibility access…"
        restartItem?.title = "Restart trackpad listener (\(Multitouch.shared.deviceCount) device(s))"
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
