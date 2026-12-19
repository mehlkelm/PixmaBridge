import Foundation
import ImageCaptureCore

/// Developer check: drives the scanner the way Image Capture and Preview do, through
/// ImageCaptureCore, to prove macOS accepts the bridge as a native scanner.
@MainActor
final class ImageCaptureProbe: NSObject, ICDeviceBrowserDelegate, ICScannerDeviceDelegate {
    private let browser = ICDeviceBrowser()
    private let namePart: String
    private let dpi: Int
    private let useFeeder: Bool
    private let scan: Bool
    private var scanner: ICScannerDevice?
    private var finished: CheckedContinuation<Void, Never>?
    private var scanRequested = false

    init(namePart: String, dpi: Int, useFeeder: Bool, scan: Bool) {
        self.namePart = namePart
        self.dpi = dpi
        self.useFeeder = useFeeder
        self.scan = scan
    }

    func run(timeout: Double) async {
        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue:
            ICDeviceTypeMask.scanner.rawValue
                | ICDeviceLocationTypeMask.local.rawValue
                | ICDeviceLocationTypeMask.shared.rawValue
                | ICDeviceLocationTypeMask.bonjour.rawValue
        )!
        browser.start()
        Task {
            try? await Task.sleep(for: .seconds(timeout))
            Log.info("image capture: stopping after \(Int(timeout)) s")
            finish()
        }
        await withCheckedContinuation { finished = $0 }
        browser.stop()
    }

    private func finish() {
        finished?.resume()
        finished = nil
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        Log.info("image capture: found \(device.name ?? "?") [\(device.transportType ?? "?")]")
        guard scan, scanner == nil, let found = device as? ICScannerDevice,
              device.name?.localizedCaseInsensitiveContains(namePart) == true else { return }
        scanner = found
        found.delegate = self
        found.requestOpenSession()
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {}

    func didRemove(_ device: ICDevice) {}

    func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        Log.info("image capture: session opened\(error.map { ", error \($0.localizedDescription)" } ?? "")")
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {
        finish()
    }

    func deviceDidBecomeReady(_ device: ICDevice) {
        guard let scanner else { return }
        let types = scanner.availableFunctionalUnitTypes.map(\.intValue)
        Log.info("image capture: ready, functional units \(types)")
        scanner.requestSelect(useFeeder ? .documentFeeder : .flatbed)
    }

    func device(_ device: ICDevice, didEncounterError error: (any Error)?) {
        Log.error("image capture: \(error?.localizedDescription ?? "unknown error")")
    }

    func scannerDevice(_ scanner: ICScannerDevice, didSelect functionalUnit: ICScannerFunctionalUnit, error: (any Error)?) {
        Log.info("image capture: unit \(functionalUnit.type.rawValue), resolutions \(functionalUnit.supportedResolutions), size \(functionalUnit.physicalSize)\(error.map { ", error \($0.localizedDescription)" } ?? "")")
        // The first callback can arrive before the unit knows its capabilities.
        guard !scanRequested, functionalUnit.supportedResolutions.count > 0 else { return }
        scanRequested = true
        functionalUnit.measurementUnit = .inches
        functionalUnit.pixelDataType = .RGB
        functionalUnit.bitDepth = .depth8Bits
        functionalUnit.resolution = dpi
        functionalUnit.scanArea = NSRect(origin: .zero, size: functionalUnit.physicalSize)
        scanner.transferMode = .fileBased
        scanner.downloadsDirectory = FileManager.default.temporaryDirectory
        scanner.documentName = "image-capture-probe"
        scanner.documentUTI = "public.jpeg"
        scanner.requestScan()
    }

    func scannerDevice(_ scanner: ICScannerDevice, didScanTo url: URL) {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        Log.info("image capture: page saved, \(size) bytes")
        if let data = try? Data(contentsOf: url) {
            FileHandle.standardOutput.write(data)
        }
    }

    func scannerDevice(_ scanner: ICScannerDevice, didCompleteScanWithError error: (any Error)?) {
        Log.info("image capture: scan complete\(error.map { ", error \($0.localizedDescription)" } ?? "")")
        scanner.requestCloseSession()
    }
}
