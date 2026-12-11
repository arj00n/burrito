import SwiftUI

@main
enum Launcher {
    static func main() {
        // `Burrito upload …` from Terminal or Claude Code runs headless and exits.
        if let code = BurritoCLI.runIfRequested() { exit(code) }
        BurritoApp.main()
    }
}

struct BurritoApp: App {
    // Binds the AppDelegate to handle the Menu Bar popover
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        // Using Settings instead of WindowGroup prevents the empty default window from appearing
        Settings {
            EmptyView()
        }
    }
}
