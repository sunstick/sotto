import AppKit
import SwiftUI

@main
struct SottoMenuBarApp: App {
    @NSApplicationDelegateAdaptor(SottoAppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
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
}
