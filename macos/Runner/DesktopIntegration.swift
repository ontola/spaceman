import Cocoa
import FlutterMacOS
import ServiceManagement

/// The menu bar icon. With it on, closing the window keeps SpaceMan running
/// (and recording performance) without a Dock icon until the window is
/// opened again from the menu bar.
final class DesktopIntegration: NSObject {
  static private(set) var shared: DesktopIntegration?

  private let window: NSWindow
  private let channel: FlutterMethodChannel
  private var statusItem: NSStatusItem?
  /// The graphs the menu bar shows, as named in Dart's MenuBarMetric.
  /// Empty shows only the icon.
  private var shown: Set<String> = ["cpu"]
  private static let metrics = [
    ("cpu", "CPU"), ("gpu", "GPU"), ("memory", "Memory"), ("disk", "Disk"),
    ("network", "Network"), ("icon", "Icon only"),
  ]

  var keepsRunning: Bool { statusItem != nil }

  /// Whether macOS opened SpaceMan as a login item. Known once launching
  /// finished, before Dart asks.
  private var launchedAtLogin = false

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
    for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
      NotificationCenter.default.addObserver(
        self, selector: #selector(fullScreenChanged(_:)), name: name, object: window)
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(windowWillClose),
      name: NSWindow.willCloseNotification, object: window)
    NotificationCenter.default.addObserver(
      self, selector: #selector(didFinishLaunching),
      name: NSApplication.didFinishLaunchingNotification, object: nil)
  }

  @objc private func fullScreenChanged(_ notification: Notification) {
    sendFullScreenState()
  }

  private func sendFullScreenState() {
    channel.invokeMethod("windowFullScreen", arguments: window.styleMask.contains(.fullScreen))
  }

  // Posted while macOS handles the open event, which says whether this is
  // a login launch.
  @objc private func didFinishLaunching(_ notification: Notification) {
    guard let event = NSAppleEventManager.shared().currentAppleEvent else { return }
    launchedAtLogin =
      event.eventID == kAEOpenApplication
      && event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
        == keyAELaunchedAsLogInItem
  }

  private func handle(_ call: FlutterMethodCall, result: FlutterResult) {
    switch call.method {
    case "initialize":
      sendFullScreenState()  // The window may have been restored in full screen.
      setStatusItem(call.arguments as? Bool == true)
      // Opened at login with the menu bar icon on: start quietly in the
      // menu bar, like closing the window would.
      let background = launchedAtLogin && keepsRunning
      if background {
        window.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
      }
      result(background)
    case "canStartAtLogin":
      if #available(macOS 13, *) { result(true) } else { result(false) }
    case "configure":
      guard let settings = call.arguments as? [String: Any],
        let tray = settings["tray"] as? Bool
      else {
        result(FlutterError(code: "settings", message: "Missing settings.", details: nil))
        return
      }
      do {
        try setLoginItem(settings["startWithWindows"] as? Bool == true)
      } catch {
        result(FlutterError(
          code: "login", message: error.localizedDescription, details: nil))
        return
      }
      setStatusItem(tray)
      result(nil)
    case "setStatus":
      let status = call.arguments as? [String: Any]
      let readings = (status?["readings"] as? [[String: Any]] ?? []).map { r in
        Reading(
          title: r["title"] as? String ?? "",
          label: r["label"] as? String ?? "",
          history: (r["history"] as? [NSNumber])?.map(\.doubleValue) ?? [],
          icon: (r["icon"] as? NSNumber)?.uint32Value)
      }
      shown = Set((status?["readings"] as? [[String: Any]] ?? []).compactMap {
        $0["metric"] as? String
      })
      showStatus(readings)
      result(nil)
    // SpaceMan's own title bar.
    case "startDrag":
      if let event = NSApp.currentEvent { window.performDrag(with: event) }
      result(nil)
    case "toggleMaximize":
      // Double-clicking a title bar does what the user chose in Settings.
      switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
      case "Minimize": window.performMiniaturize(nil)
      case "None": break
      default: window.performZoom(nil)
      }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Registers SpaceMan as a login item (macOS 13+). Older macOS has no
  /// option for it, and Dart hides the switch there.
  private func setLoginItem(_ enabled: Bool) throws {
    guard #available(macOS 13, *) else { return }
    let service = SMAppService.mainApp
    if enabled {
      if service.status != .enabled { try service.register() }
    } else if service.status == .enabled || service.status == .requiresApproval {
      try service.unregister()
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
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    item.button?.imagePosition = .imageOnly
    // A plain click toggles the window. Right-click or Control-click shows the menu.
    item.button?.target = self
    item.button?.action = #selector(statusItemClicked)
    item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    statusItem = item
    showStatus([])
  }

  /// One graph in the menu bar, with the icon SpaceMan uses for it.
  private struct Reading {
    let title: String
    let label: String
    let history: [Double]
    /// A Material Icons code point.
    let icon: UInt32?
  }

  /// Draw each reading and its history together so the menu bar stays compact.
  private func showStatus(_ readings: [Reading]) {
    guard let button = statusItem?.button else { return }
    let description = readings.isEmpty
      ? "SpaceMan"
      : "SpaceMan · " + readings.map { "\($0.title) \($0.label)" }.joined(separator: ", ")
    button.image = readings.isEmpty ? Self.icon() : Self.graphs(readings)
    button.toolTip = description
    button.setAccessibilityLabel(description)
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
    let heading = NSMenuItem(title: "Show in Menu Bar", action: nil, keyEquivalent: "")
    heading.isEnabled = false
    menu.addItem(heading)
    for (id, title) in Self.metrics {
      let item = NSMenuItem(title: title, action: #selector(chooseMetric), keyEquivalent: "")
      item.target = self
      item.representedObject = id
      item.state = (id == "icon" ? shown.isEmpty : shown.contains(id)) ? .on : .off
      item.indentationLevel = 1
      menu.addItem(item)
    }
    menu.addItem(.separator())
    menu.addItem(quit)
    return menu
  }

  @objc private func chooseMetric(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? String else { return }
    // Graphs add up; Icon only takes them all away.
    if id == "icon" {
      shown = []
      channel.invokeMethod("setMenuBarMetric", arguments: id)
    } else {
      if shown.contains(id) { shown.remove(id) } else { shown.insert(id) }
      channel.invokeMethod("toggleMenuBarMetric", arguments: id)
    }
  }

  @objc private func statusItemClicked() {
    guard let item = statusItem, let button = item.button else { return }
    let event = NSApp.currentEvent
    if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
      // A menu set only for this click, so a plain click stays a click.
      item.menu = menu()
      button.performClick(nil)
      item.menu = nil
    } else if window.isVisible && !window.isMiniaturized && !NSApp.isHidden && window.isOnActiveSpace {
      // Use the same close-to-menu-bar path as the red window button.
      window.performClose(nil)
    } else {
      open(performance: false)
    }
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
  /// menu bars: the logo's astronaut, a helmet with ear pieces on a collar
  /// and the treemap in the visor.
  private static func icon() -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
      guard let context = NSGraphicsContext.current else { return false }
      NSColor.black.set()
      func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) {
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r)
          .fill()
      }
      // Ear pieces, then the helmet, cut flat just above the collar.
      rect(0.6, 7.6, 2.2, 4.6, 1)
      rect(15.2, 7.6, 2.2, 4.6, 1)
      NSGraphicsContext.saveGraphicsState()
      NSRect(x: 0, y: 4.4, width: 18, height: 14).clip()
      NSBezierPath(ovalIn: NSRect(x: 2, y: 3.2, width: 14, height: 14.4)).fill()
      NSGraphicsContext.restoreGraphicsState()
      rect(3.2, 0.4, 11.6, 3.2, 1.5)
      // The visor is see-through, with the treemap tiles inside.
      context.compositingOperation = .clear
      rect(4.2, 6.4, 9.6, 7.6, 2.6)
      context.compositingOperation = .sourceOver
      rect(5.3, 7.5, 3.8, 5.4, 0.9)
      rect(9.9, 10.3, 2.8, 2.6, 0.7)
      rect(9.9, 7.5, 2.8, 2.0, 0.6)
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "SpaceMan"
    return image
  }

  /// The Material Icons font from the Flutter assets, so the menu bar uses
  /// the same icons as the app. Nil if it can't be found.
  private static let iconFont: NSFont? = {
    guard
      let app = Bundle.main.privateFrameworksURL?.appendingPathComponent("App.framework"),
      let resources = Bundle(url: app)?.resourceURL,
      let descriptors = CTFontManagerCreateFontDescriptorsFromURL(
        resources.appendingPathComponent("flutter_assets/fonts/MaterialIcons-Regular.otf")
          as CFURL) as? [CTFontDescriptor],
      let descriptor = descriptors.first
    else { return nil }
    return CTFontCreateWithFontDescriptor(descriptor, 14, nil) as NSFont
  }()

  /// The graphs side by side, each after its icon, in one template image.
  private static func graphs(_ readings: [Reading]) -> NSImage {
    let gap: CGFloat = 6
    let parts: [(icon: NSAttributedString?, graph: NSImage)] = readings.map { r in
      let icon = r.icon.flatMap { Unicode.Scalar($0) }.flatMap { scalar in
        iconFont.map {
          NSAttributedString(string: String(Character(scalar)), attributes: [.font: $0])
        }
      }
      return (icon, graph(r.history, label: r.label))
    }
    let iconWidth: CGFloat = 15
    let width = parts.reduce(-gap) {
      $0 + gap + ($1.icon == nil ? 0 : iconWidth) + $1.graph.size.width
    }
    let image = NSImage(size: NSSize(width: width, height: 18), flipped: false) { rect in
      var x: CGFloat = 0
      for part in parts {
        if let icon = part.icon {
          let size = icon.size()
          icon.draw(at: NSPoint(
            x: x + (iconWidth - 1 - size.width) / 2, y: rect.midY - size.height / 2))
          x += iconWidth
        }
        // Each graph clips and cuts out its digits: keep that to its own box.
        NSGraphicsContext.saveGraphicsState()
        part.graph.draw(in: NSRect(origin: NSPoint(x: x, y: 0), size: part.graph.size))
        NSGraphicsContext.restoreGraphicsState()
        x += part.graph.size.width + gap
      }
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = readings.map { "\($0.title) \($0.label)" }
      .joined(separator: ", ")
    return image
  }

  /// A translucent template, so it suits either appearance, with the
  /// digits solid on top. A cut-out halo keeps them clear of the graph.
  private static func graph(_ history: [Double], label: String) -> NSImage {
    let percent = label.hasSuffix("%")
    let value = percent ? String(label.dropLast()) : label
    let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .bold)
    let text = NSAttributedString(string: value, attributes: [.font: font])
    let halo = NSAttributedString(string: value, attributes: [
      .font: font, .strokeColor: NSColor.black, .strokeWidth: 30,
    ])
    let bounds = text.size()
    let size = NSSize(width: percent ? 23 : max(60, ceil(bounds.width) + 6), height: 18)
    let image = NSImage(size: size, flipped: false) { rect in
      guard let context = NSGraphicsContext.current else { return false }
      let frame = rect.insetBy(dx: 0, dy: 1)
      NSBezierPath(roundedRect: frame, xRadius: 3.5, yRadius: 3.5).addClip()
      NSColor.black.withAlphaComponent(0.22).setFill()
      frame.fill()

      if history.count > 1 {
        let step = frame.width / CGFloat(history.count - 1)
        let line = NSBezierPath()
        line.lineWidth = 1
        line.lineJoinStyle = .round
        // Keep the entire stroke visible at both 0% and 100%.
        let plot = frame.insetBy(dx: 0, dy: line.lineWidth / 2)
        for (i, value) in history.enumerated() {
          let y = plot.minY + plot.height * CGFloat(min(max(value, 0), 100) / 100)
          let point = NSPoint(x: plot.minX + step * CGFloat(i), y: y)
          if i == 0 { line.move(to: point) } else { line.line(to: point) }
        }
        NSColor.black.withAlphaComponent(0.6).setStroke()
        line.stroke()
      }

      let origin = NSPoint(x: rect.midX - bounds.width / 2, y: rect.midY - bounds.height / 2)
      context.cgContext.setBlendMode(.destinationOut)
      halo.draw(at: origin)
      context.cgContext.setBlendMode(.normal)
      text.draw(at: origin)
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = label
    return image
  }
}
