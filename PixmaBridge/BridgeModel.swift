import Foundation
import Observation
import ServiceManagement

/// The app's state: which device is bridged and how the bridge is doing.
@Observable
final class BridgeModel {
    private enum Key {
        static let host = "deviceHost"
        static let model = "deviceModel"
        static let shares = "sharesOnNetwork"
    }

    private(set) var device: DeviceInfo?
    private(set) var failure: String?
    private(set) var inks: [PrinterStatus.Ink] = []

    /// Offers the printer and scanner to other devices on the network too, not just this Mac.
    var sharesOnNetwork = UserDefaults.standard.bool(forKey: Key.shares) {
        didSet {
            guard sharesOnNetwork != oldValue else { return }
            UserDefaults.standard.set(sharesOnNetwork, forKey: Key.shares)
            if let device { run(device) }
        }
    }

    var opensAtLogin = SMAppService.mainApp.status == .enabled {
        didSet {
            guard opensAtLogin != oldValue else { return }
            do {
                if opensAtLogin {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                Log.error("login item: \(error.localizedDescription)")
                opensAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }

    private var bridge: Bridge?
    private var browser: DeviceBrowser?
    private var starting: Task<Void, Never>?

    func start() {
        // The device seen last time serves at once, even while it is switched off.
        let defaults = UserDefaults.standard
        if let host = defaults.string(forKey: Key.host), let model = defaults.string(forKey: Key.model) {
            run(DeviceInfo(host: host, model: model))
        }
        let browser = DeviceBrowser { host in
            Task { @MainActor in await self.found(host) }
        }
        browser.start()
        self.browser = browser
    }

    private func found(_ host: String) async {
        guard device?.host != host, let info = try? await DeviceInfo.query(host: host), device?.host != host else { return }
        UserDefaults.standard.set(info.host, forKey: Key.host)
        UserDefaults.standard.set(info.model, forKey: Key.model)
        run(info)
    }

    private func run(_ device: DeviceInfo) {
        self.device = device
        let previous = starting
        let old = bridge
        let localOnly = !sharesOnNetwork
        starting = Task {
            await previous?.value
            await old?.stop()
            let bridge = Bridge(device: device)
            do {
                try await bridge.start(localOnly: localOnly)
                self.bridge = bridge
                failure = nil
                await refresh()
            } catch {
                self.bridge = nil
                failure = "\(error)"
                Log.error("bridge: \(error)")
            }
        }
    }

    /// Reads the ink levels from the printer.
    func refresh() async {
        guard let bridge else { return }
        let inks = await bridge.inks()
        if !inks.isEmpty { self.inks = inks }
    }
}
