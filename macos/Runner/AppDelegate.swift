import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  // With the menu bar icon on, closing the window keeps SpaceMan running.
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return DesktopIntegration.shared?.keepsRunning != true
  }

  // Opening SpaceMan again from Finder or Spotlight shows the closed window.
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag { DesktopIntegration.shared?.open(performance: false) }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
