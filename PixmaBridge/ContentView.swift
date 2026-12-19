import SwiftUI

/// The menu behind the menu bar icon.
struct ContentView: View {
    @Bindable var model: BridgeModel

    var body: some View {
        Text(model.device?.model ?? "Looking for a Canon Printer…")
            .onAppear {
                Task { await model.refresh() }
            }
        if let failure = model.failure {
            Text(failure)
        }
        if !model.inks.isEmpty {
            Menu("Ink Levels") {
                ForEach(model.inks, id: \.code) { ink in
                    Text("\(ink.name)  \(ink.level) %")
                }
            }
        }
        Divider()
        Button("Printers & Scanners…") {
            if let url = URL(string: "x-apple.systempreferences:com.apple.Print-Scan-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        }
        Divider()
        Toggle("Open at Login", isOn: $model.opensAtLogin)
        Toggle("Share on Network", isOn: $model.sharesOnNetwork)
        Divider()
        Button("Quit PixmaBridge") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
