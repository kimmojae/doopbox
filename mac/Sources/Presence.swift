import AppKit

/// Where DoopBox shows itself while it runs: the Dock, the menu bar, both or neither. With neither, opening DoopBox
/// again (Spotlight, Finder) brings the window back — macOS sends the running app a reopen (see AppDelegate).
enum Presence {
  private static let defaults = UserDefaults.standard
  private static let dockKey = "showInDock"
  private static let menuBarKey = "showInMenuBar"

  static var inDock: Bool {
    get { defaults.object(forKey: dockKey) as? Bool ?? true }
    set { defaults.set(newValue, forKey: dockKey) }
  }

  static var inMenuBar: Bool {
    get { defaults.object(forKey: menuBarKey) as? Bool ?? false }
    set { defaults.set(newValue, forKey: menuBarKey) }
  }

  static var activationPolicy: NSApplication.ActivationPolicy { inDock ? .regular : .accessory }
}

extension AppDelegate {
  /// Applies the Presence settings; called at launch and whenever Settings changes them.
  func applyPresence() {
    if NSApp.activationPolicy() != Presence.activationPolicy {
      NSApp.setActivationPolicy(Presence.activationPolicy)
    }
    if Presence.inMenuBar, statusItem == nil {
      statusItem = makeStatusItem()
    } else if !Presence.inMenuBar, let item = statusItem {
      NSStatusBar.system.removeStatusItem(item)
      statusItem = nil
    }
  }

  private func makeStatusItem() -> NSStatusItem {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = Self.menuBarGlyph()
    let menu = NSMenu()
    func it(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
      let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
      i.target = self
      return i
    }
    menu.addItem(it("Open DoopBox", #selector(showMainWindow)))
    menu.addItem(it("Settings…", #selector(showSettings), ","))
    menu.addItem(.separator())
    menu.addItem(NSMenuItem(title: "Quit DoopBox", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    item.menu = menu
    return item
  }

  /// The app icon's cube and dot (icon-default.svg, without the tile) as a template image, so the menu bar tints it.
  private static func menuBarGlyph() -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
      guard let cg = NSGraphicsContext.current?.cgContext else { return false }
      // Work in the SVG's 1024 space, framed on the glyph (x 224–800, y 267–757).
      cg.scaleBy(x: 18 / 600, y: 18 / 600)
      cg.translateBy(x: -212, y: -212)
      cg.setLineJoin(.round)
      let hex = [(586, 282), (785, 397), (785, 627), (586, 742), (387, 627), (387, 397)]
      cg.addLines(between: hex.map { CGPoint(x: $0.0, y: $0.1) })
      cg.closePath()
      cg.setLineWidth(30)
      cg.drawPath(using: .fillStroke)
      cg.fillEllipse(in: CGRect(x: 286 - 62, y: 695 - 62, width: 124, height: 124))
      // The cube's edges, cut out of the hexagon; thicker than the SVG's 30 so they survive at 18pt.
      cg.setBlendMode(.clear)
      cg.setLineWidth(40)
      for end in [CGPoint(x: 352, y: 377), CGPoint(x: 820, y: 377), CGPoint(x: 586, y: 782)] {
        cg.move(to: CGPoint(x: 586, y: 512))
        cg.addLine(to: end)
      }
      cg.strokePath()
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "DoopBox"
    return image
  }

  /// ⌘H. Off the Dock (an accessory app) macOS ignores NSApp.hide, so put the windows away ourselves; opening
  /// DoopBox again or "Open DoopBox" in the menu bar brings the main window back.
  @objc func hideDoopBox(_ sender: Any?) {
    guard NSApp.activationPolicy() == .accessory else { return NSApp.hide(sender) }
    // Titled only: the status item lives in a borderless window of ours too.
    NSApp.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) }.forEach { $0.orderOut(nil) }
    NSApp.deactivate()
  }

  @objc func showMainWindow() {
    window.makeKeyAndOrderFront(nil)
    NSApp.activate()
  }
}
