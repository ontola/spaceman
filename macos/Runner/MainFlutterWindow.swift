import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    var initialFrame = contentRect(forFrameRect: frame)
    self.contentViewController = flutterViewController

    // SpaceMan draws its own title bar: the sidebar runs up to the top,
    // under the traffic lights.
    self.titleVisibility = .hidden
    self.titlebarAppearsTransparent = true
    self.styleMask.insert(.fullSizeContentView)

    // Center the initial window inside the usable screen, leaving room
    // around it even on smaller displays. AppKit can still restore its state.
    if let visible = (screen ?? NSScreen.main)?.visibleFrame {
      let width = min(initialFrame.width, visible.width * 0.94).rounded(.down)
      let height = min(initialFrame.height, visible.height * 0.94).rounded(.down)
      initialFrame = NSRect(
        x: (visible.midX - width / 2).rounded(), y: (visible.midY - height / 2).rounded(),
        width: width, height: height)
    }
    setFrame(initialFrame, display: false)

    RegisterGeneratedPlugins(registry: flutterViewController)
    DesktopIntegration.attach(
      window: self, messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }
}
