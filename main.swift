// Both Bars: shows an app bar on every screen that doesn't have the real Dock.
import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI

struct BarItem: Identifiable, Equatable {
    let id: String      // bundle identifier, or the path if there is none
    let name: String
    let url: URL
    let running: Bool
    let pinned: Bool
}

final class BarModel: ObservableObject {
    @Published var items: [BarItem] = []
    private var icons: [String: NSImage] = [:]
    /// The icon style from System Settings, such as ClearLight. Empty for the default.
    @Published private var style = ""

    /// The icon in the Mac's current style, drawn at the exact number of pixels it
    /// covers on screen so it is never stretched.
    func icon(for item: BarItem, size: CGFloat, scale: CGFloat) -> NSImage {
        let pixels = Int((size * scale).rounded())
        let key = "\(item.url.path)@\(pixels)"
        if let icon = icons[key] { return icon }
        let source = NSWorkspace.shared.icon(forFile: item.url.path)
        let icon = IconArt.draw(source, pixels: pixels, points: size, glass: style.hasPrefix("Clear"))
            ?? source
        icons[key] = icon
        return icon
    }

    /// Apps kept in the real Dock come first, then anything else that is open.
    func refresh() {
        let global = kCFPreferencesAnyApplication
        CFPreferencesAppSynchronize(global)
        let now = CFPreferencesCopyAppValue("AppleIconAppearanceTheme" as CFString, global) as? String ?? ""
        if now != style {
            icons = [:]
            style = now
        }
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
        }
        let runningIDs = Set(running.compactMap { $0.bundleIdentifier })
        var list: [BarItem] = []
        var seen = Set<String>()

        func add(_ url: URL, id: String?, name: String?, pinned: Bool, isRunning: Bool? = nil) {
            let key = id ?? url.path
            guard seen.insert(key).inserted else { return }
            let label = name ?? url.deletingPathExtension().lastPathComponent
            list.append(BarItem(id: key, name: label, url: url,
                                running: isRunning ?? runningIDs.contains(key), pinned: pinned))
        }

        add(URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"),
            id: "com.apple.finder", name: "Finder", pinned: true)

        let dock = "com.apple.dock" as CFString
        CFPreferencesAppSynchronize(dock)
        let saved = CFPreferencesCopyAppValue("persistent-apps" as CFString, dock) as? [[String: Any]] ?? []
        for entry in saved {
            guard let tile = entry["tile-data"] as? [String: Any],
                  let file = tile["file-data"] as? [String: Any],
                  let text = file["_CFURLString"] as? String,
                  let url = URL(string: text), url.isFileURL,
                  FileManager.default.fileExists(atPath: url.path) else { continue }
            add(url, id: tile["bundle-identifier"] as? String ?? Bundle(url: url)?.bundleIdentifier,
                name: tile["file-label"] as? String, pinned: true)
        }
        for app in running {
            guard let url = app.bundleURL else { continue }
            add(url, id: app.bundleIdentifier, name: app.localizedName, pinned: false, isRunning: true)
        }
        if list != items { items = list }
    }

    /// Opens an app, and puts any window it opens on the screen that was clicked.
    func open(_ item: BarItem, on display: CGDirectDisplayID) {
        let running = apps(item).first?.processIdentifier
        let area = WindowMover.area(of: display)
        DispatchQueue.global(qos: .userInitiated).async {
            let before = running.map(WindowMover.windows) ?? []
            let options = NSWorkspace.OpenConfiguration()
            options.activates = true
            NSWorkspace.shared.openApplication(at: item.url, configuration: options) { app, _ in
                guard let app, let area else { return }
                WindowMover.follow(app.processIdentifier, ignoring: before, to: area)
            }
        }
    }

    func apps(_ item: BarItem) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: item.id)
    }
}

/// Moves newly opened windows to a screen. Needs the Accessibility permission.
/// Positions here count down from the top left of the main screen.
enum WindowMover {
    static func area(of display: CGDirectDisplayID) -> CGRect? {
        guard let main = NSScreen.screens.first,
              let screen = NSScreen.screens.first(where: { $0.displayID == display }) else { return nil }
        let free = screen.visibleFrame
        return CGRect(x: free.minX, y: main.frame.maxY - free.maxY,
                      width: free.width, height: free.height)
    }

    static func windows(_ pid: pid_t) -> [AXUIElement] {
        guard AXIsProcessTrusted() else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    /// Watches an app for a few seconds and moves each new window once,
    /// so a window dragged somewhere else afterward stays there.
    static func follow(_ pid: pid_t, ignoring before: [AXUIElement], to area: CGRect) {
        guard AXIsProcessTrusted() else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            var done = before
            let end = Date().addingTimeInterval(12)
            while Date() < end, kill(pid, 0) == 0 {
                for window in windows(pid) where !done.contains(where: { CFEqual($0, window) }) {
                    if move(window, to: area) { done.append(window) }
                }
                Thread.sleep(forTimeInterval: 0.15)
            }
        }
    }

    /// Where a window should go: the middle of the screen, shrunk if it doesn't fit.
    static func target(for size: CGSize, in area: CGRect) -> CGRect {
        let fit = CGSize(width: min(size.width, area.width), height: min(size.height, area.height))
        return CGRect(x: (area.midX - fit.width / 2).rounded(),
                      y: (area.midY - fit.height / 2).rounded(), width: fit.width, height: fit.height)
    }

    /// Returns false if the window isn't ready yet and should be tried again.
    static func move(_ window: AXUIElement, to area: CGRect) -> Bool {
        if value(window, "AXFullScreen") as? Bool == true { return true }
        var origin = CGPoint.zero, size = CGSize.zero
        guard let p = value(window, kAXPositionAttribute), let s = value(window, kAXSizeAttribute),
              AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size), size.width > 1 else { return false }
        let middle = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
        if area.contains(middle) { return true }
        let goal = target(for: size, in: area)
        var newOrigin = goal.origin, newSize = goal.size
        let moved = AXUIElementSetAttributeValue(
            window, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &newOrigin)!)
        if newSize != size {
            AXUIElementSetAttributeValue(
                window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &newSize)!)
        }
        return moved == .success
    }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}

enum IconArt {
    /// Draws an icon at an exact pixel size. With `glass`, the flat gray that macOS
    /// gives apps for Clear icons becomes see-through, and the symbol stays white.
    static func draw(_ source: NSImage, pixels: Int, points: CGFloat, glass: Bool) -> NSImage? {
        // Work large, then shrink once with good smoothing.
        let big = max(pixels, 512)
        guard let large = context(big) else { return nil }
        let box = NSRect(x: 0, y: 0, width: big, height: big)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: large, flipped: false)
        source.draw(in: box, from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()

        if glass, let data = large.data {
            let base = 0.49     // the gray used for the tile behind each symbol
            let bytes = data.bindMemory(to: UInt8.self, capacity: large.bytesPerRow * big)
            for y in 0..<big {
                for x in 0..<big {
                    let p = bytes + y * large.bytesPerRow + x * 4
                    let alpha = Double(p[3]) / 255
                    guard alpha > 0 else { continue }
                    let light = (0.3 * Double(p[0]) + 0.59 * Double(p[1]) + 0.11 * Double(p[2])) / 255 / alpha
                    let solid = light <= base
                        ? 0.24 * light / base
                        : 0.24 + 0.76 * min(1, (light - base) / 0.38)
                    let value = UInt8((min(1, alpha * solid) * 255).rounded())
                    p[0] = value; p[1] = value; p[2] = value; p[3] = value
                }
            }
        }
        guard let image = large.makeImage(), let small = context(pixels) else { return nil }
        small.interpolationQuality = .high
        small.draw(image, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        return small.makeImage().map { NSImage(cgImage: $0, size: NSSize(width: points, height: points)) }
    }

    private static func context(_ side: Int) -> CGContext? {
        CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
}

struct IconButton: View {
    let item: BarItem
    let size: CGFloat
    let display: CGDirectDisplayID
    @ObservedObject var model: BarModel
    @State private var hovering = false
    @Environment(\.displayScale) private var scale

    var body: some View {
        Button { model.open(item, on: display) } label: {
            VStack(spacing: 2) {
                Image(nsImage: model.icon(for: item, size: size, scale: scale))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size, height: size)
                    .scaleEffect(hovering ? 1.12 : 1, anchor: .bottom)
                    .animation(.easeOut(duration: 0.12), value: hovering)
                Circle()
                    .fill(Color.primary.opacity(item.running ? 0.7 : 0))
                    .frame(width: 4, height: 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(item.name)
        .accessibilityLabel(item.name)
        .contextMenu {
            Button("Open \(item.name)") { model.open(item, on: display) }
            if item.running {
                Button("Hide") { model.apps(item).forEach { $0.hide() } }
                if item.id != "com.apple.finder" {
                    Divider()
                    Button("Quit") { model.apps(item).forEach { $0.terminate() } }
                }
            }
        }
    }
}

struct Blur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// Liquid Glass on macOS 26 and newer, a plain blur on older versions.
struct Glass: ViewModifier {
    private let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.clear, in: shape)
        } else {
            content
                .background(Blur().clipShape(shape))
                .overlay(shape.strokeBorder(Color.white.opacity(0.2)))
        }
    }
}

let gap: CGFloat = 8

struct BarView: View {
    @ObservedObject var model: BarModel
    let size: CGFloat
    let display: CGDirectDisplayID

    var body: some View {
        let pinned = model.items.filter(\.pinned)
        let others = model.items.filter { !$0.pinned }
        HStack(spacing: gap) {
            ForEach(pinned) { IconButton(item: $0, size: size, display: display, model: model) }
            if !others.isEmpty {
                Rectangle().fill(Color.primary.opacity(0.25)).frame(width: 1, height: size * 0.8)
                ForEach(others) { IconButton(item: $0, size: size, display: display, model: model) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .modifier(Glass())
        .fixedSize()
    }
}

/// Lets a click work straight away, without first clicking to focus the bar.
final class BarHost: NSHostingView<BarView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class BarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let model = BarModel()
    var panels: [CGDirectDisplayID: BarPanel] = [:]
    var status: NSStatusItem!
    let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")

    let accessItem = NSMenuItem(title: "Allow Opening Apps on the Clicked Screen…",
                                action: #selector(askForAccess), keyEquivalent: "")

    func applicationDidFinishLaunching(_ note: Notification) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "dock.rectangle",
                                       accessibilityDescription: "Both Bars")
        let menu = NSMenu()
        menu.delegate = self
        loginItem.target = self
        accessItem.target = self
        menu.addItem(accessItem)
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Both Bars",
                     action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        status.menu = menu

        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            center.addObserver(self, selector: #selector(update), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(dockLaunch),
                           name: NSWorkspace.willLaunchApplicationNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(update),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // Notices when the Dock moves to another screen or its apps change.
        let timer = Timer(timeInterval: 1.5, target: self, selector: #selector(update),
                          userInfo: nil, repeats: true)
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        update()
        if !AXIsProcessTrusted() { askForAccess() }
    }

    /// Shows the Mac's own permission message. Only the user can turn it on.
    @objc func askForAccess() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
    }

    /// An app started with the pointer over the real Dock opens on the Dock's screen.
    /// Apps started any other way, like from Spotlight, are left alone.
    @objc func dockLaunch(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let screen = NSScreen.screens.first(where: {
                  NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }),
              hasDock(screen),
              !NSMouseInRect(NSEvent.mouseLocation, screen.visibleFrame, false),
              NSEvent.mouseLocation.y < screen.visibleFrame.maxY,
              let id = screen.displayID, let area = WindowMover.area(of: id) else { return }
        WindowMover.follow(app.processIdentifier, ignoring: [], to: area)
    }

    func menuWillOpen(_ menu: NSMenu) {
        accessItem.isHidden = AXIsProcessTrusted()
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// The Dock takes space from the bottom or a side of the screen it is on.
    func hasDock(_ screen: NSScreen) -> Bool {
        let full = screen.frame, free = screen.visibleFrame
        return free.minY - full.minY > 5 || free.minX - full.minX > 5 || full.maxX - free.maxX > 5
    }

    @objc func update() {
        model.refresh()
        var wanted = Set<CGDirectDisplayID>()
        for screen in NSScreen.screens where !hasDock(screen) {
            guard let id = screen.displayID else { continue }
            wanted.insert(id)
            let panel = panels[id] ?? makePanel()
            panels[id] = panel
            place(panel, on: screen, id: id)
        }
        for (id, panel) in panels where !wanted.contains(id) {
            panel.orderOut(nil)
            panels[id] = nil
        }
    }

    func makePanel() -> BarPanel {
        let panel = BarPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        panel.title = "Both Bars"
        panel.level = .init(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        return panel
    }

    func place(_ panel: BarPanel, on screen: NSScreen, id: CGDirectDisplayID) {
        let dock = "com.apple.dock" as CFString
        let saved = (CFPreferencesCopyAppValue("tilesize" as CFString, dock) as? NSNumber)?.doubleValue
        let count = CGFloat(max(model.items.count, 1))
        let room = (screen.frame.width - 70) / count - gap
        let size = max(16, min(CGFloat(saved ?? 48), room)).rounded(.down)

        let host: BarHost
        if let old = panel.contentView as? BarHost {
            host = old
            if host.rootView.size != size { host.rootView = BarView(model: model, size: size, display: id) }
        } else {
            host = BarHost(rootView: BarView(model: model, size: size, display: id))
            panel.contentView = host
        }
        host.layoutSubtreeIfNeeded()
        let fit = host.fittingSize
        let frame = NSRect(x: (screen.frame.midX - fit.width / 2).rounded(),
                           y: screen.frame.minY + 4, width: fit.width, height: fit.height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
