import Cocoa
import FlutterMacOS

/// The menu bar icon. With it on, closing the window keeps SpaceMan running
/// (and recording performance) without a Dock icon until the window is
/// opened again from the menu bar.
final class DesktopIntegration: NSObject {
  static private(set) var shared: DesktopIntegration?

  private let window: NSWindow
  private let channel: FlutterMethodChannel
  private var statusItem: NSStatusItem?

  var keepsRunning: Bool { statusItem != nil }

  static func attach(window: NSWindow, messenger: FlutterBinaryMessenger) {
    shared = DesktopIntegration(window: window, messenger: messenger)
  }

  private init(window: NSWindow, messenger: FlutterBinaryMessenger) {
    self.window = window
    channel = FlutterMethodChannel(name: "spaceman/desktop", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(windowWillClose),
      name: NSWindow.willCloseNotification, object: window)
  }

  private func handle(_ call: FlutterMethodCall, result: FlutterResult) {
    switch call.method {
    case "initialize":
      setStatusItem(call.arguments as? Bool == true)
      // SpaceMan has no login item on macOS, so it always starts visible.
      result(false)
    case "configure":
      guard let settings = call.arguments as? [String: Any],
        let tray = settings["tray"] as? Bool
      else {
        result(FlutterError(code: "settings", message: "Missing settings.", details: nil))
        return
      }
      setStatusItem(tray)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func setStatusItem(_ enabled: Bool) {
    if enabled == keepsRunning { return }
    if !enabled {
      NSStatusBar.system.removeStatusItem(statusItem!)
      statusItem = nil
      if !window.isVisible { open(performance: false) }
      return
    }
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = Self.icon()
    item.button?.toolTip = "SpaceMan"
    item.menu = menu()
    statusItem = item
  }

  private func menu() -> NSMenu {
    let menu = NSMenu()
    let open = NSMenuItem(title: "Open SpaceMan", action: #selector(openApp), keyEquivalent: "")
    let performance = NSMenuItem(
      title: "Open Performance", action: #selector(openPerformance), keyEquivalent: "")
    let quit = NSMenuItem(title: "Quit SpaceMan", action: #selector(quit), keyEquivalent: "q")
    for item in [open, performance, quit] { item.target = self }
    menu.addItem(open)
    menu.addItem(performance)
    menu.addItem(.separator())
    menu.addItem(quit)
    return menu
  }

  @objc private func openApp() { open(performance: false) }
  @objc private func openPerformance() { open(performance: true) }

  // Goes through applicationShouldTerminate, so Flutter can finish
  // outstanding samples and install a pending update.
  @objc private func quit() { NSApp.terminate(nil) }

  func open(performance: Bool) {
    if performance { channel.invokeMethod("openPerformance", arguments: nil) }
    NSApp.setActivationPolicy(.regular)
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  // The window is not released when closed, so it can come back as is.
  @objc private func windowWillClose(_ notification: Notification) {
    if keepsRunning { NSApp.setActivationPolicy(.accessory) }
  }

  /// A template image, so macOS tints it for light, dark and highlighted
  /// menu bars: the helmet with the treemap visor of the logo.
  private static func icon() -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
      NSColor.black.set()
      let helmet = NSBezierPath(ovalIn: NSRect(x: 1.5, y: 1.5, width: 15, height: 15))
      helmet.lineWidth = 1.5
      helmet.stroke()
      // Visor tiles: one large on the left, two stacked on the right.
      let tiles = [
        NSRect(x: 4.5, y: 5, width: 4.5, height: 8),
        NSRect(x: 10, y: 9.5, width: 3.5, height: 3.5),
        NSRect(x: 10, y: 5, width: 3.5, height: 3.5),
      ]
      for tile in tiles {
        NSBezierPath(roundedRect: tile, xRadius: 1, yRadius: 1).fill()
      }
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "SpaceMan"
    return image
  }
}
