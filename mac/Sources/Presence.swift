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
    let image = NSImage(systemSymbolName: "shippingbox", accessibilityDescription: "DoopBox")!
    image.isTemplate = true
    item.button?.image = image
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

  @objc func showMainWindow() {
    window.makeKeyAndOrderFront(nil)
    NSApp.activate()
  }
}
