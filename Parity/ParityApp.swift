import SwiftUI
import ParityCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Start watching immediately — MenuBarExtra content is built lazily on first click.
        model.start()
        #if DEBUG
        // PARITY_SNAPSHOT=/path.png renders the menu panel offscreen after scanning (UI review without clicks).
        if let path = ProcessInfo.processInfo.environment["PARITY_SNAPSHOT"] {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(8))
                let view = MenuPanel(expanded: true).environment(model).background(Color(nsColor: .windowBackgroundColor))
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                renderer.proposedSize = ProposedViewSize(width: 380, height: 2400)
                if let cg = renderer.cgImage {
                    let rep = NSBitmapImageRep(cgImage: cg)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
            }
        }
        #endif
    }
}

@main
struct ParityApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuPanel()
                .environment(delegate.model)
        } label: {
            Image(systemName: delegate.model.statusSymbol)
        }
        .menuBarExtraStyle(.window)

        Window("Missing Frames", id: "missing") {
            MissingReviewView()
                .environment(delegate.model)
        }
        .defaultSize(width: 820, height: 600)

        Settings {
            SettingsView()
                .environment(delegate.model)
        }
    }
}
