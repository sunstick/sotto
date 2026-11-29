import AppKit
import SwiftUI

@main
struct SottoMenuBarApp: App {
    @StateObject private var controller = AppController()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(controller: controller)
        } label: {
            Image(systemName: controller.menuBarIcon)
                .accessibilityLabel("Sotto")
        }
        .menuBarExtraStyle(.window)
    }
}
