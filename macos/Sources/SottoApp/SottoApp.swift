import AppKit

@main
enum SottoEntry {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = SottoAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

@MainActor
final class SottoAppDelegate: NSObject, NSApplicationDelegate {
    private var controller: AppController?
    private var menuBarController: MenuBarPanelController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = AppController()
        self.controller = controller
        self.menuBarController = MenuBarPanelController(controller: controller)
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdownForTermination()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Re-opening Sotto from Spotlight/Applications opens the menu bar popover
        // instead of spawning an empty window.
        menuBarController?.open()
        return false
    }
}
