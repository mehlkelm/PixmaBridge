import SwiftUI

@main
enum Launcher {
    static func main() async {
        if CommandLine.arguments.count > 1, CommandLine.arguments[1].hasPrefix("--") {
            await CommandLineTool.run(Array(CommandLine.arguments.dropFirst()))
        } else {
            PixmaBridgeApp.main()
        }
    }
}

struct PixmaBridgeApp: App {
    @State private var model: BridgeModel

    init() {
        let model = BridgeModel()
        // Unit tests are hosted in the app; they must not reach for the network.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            model.start()
        }
        _model = State(initialValue: model)
    }

    var body: some Scene {
        MenuBarExtra("PixmaBridge", systemImage: "printer") {
            ContentView(model: model)
        }
    }
}
