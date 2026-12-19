import Foundation

nonisolated enum ScanSource: String, Sendable {
    case flatbed
    case feeder
    case feederDuplex

    var usesFeeder: Bool { self != .flatbed }
}

nonisolated enum ScanColorMode: String, Sendable {
    case color
    case gray

    var channels: Int { self == .color ? 3 : 1 }
}

/// What the scan engine of the MX880 series can do.
nonisolated enum ScannerModel {
    static let resolutions = [75, 150, 300, 600, 1200, 2400]
    static let feederResolutions = [75, 150, 300, 600]

    /// Scan area in 1/75 inch, the unit the device family is specified in.
    static let width75 = 638
    static let flatbedHeight75 = 877
    static let feederHeight75 = 1050

    static func maxWidth(dpi: Int) -> Int { width75 * dpi / 75 }

    static func maxHeight(source: ScanSource, dpi: Int) -> Int {
        (source.usesFeeder ? feederHeight75 : flatbedHeight75) * dpi / 75
    }
}

/// A scan area in device pixels at the requested resolution.
nonisolated struct ScanRequest: Sendable, Equatable {
    var source: ScanSource = .flatbed
    var colorMode: ScanColorMode = .color
    var dpi = 300
    var x = 0
    var y = 0
    var width: Int
    var height: Int

    /// Full scan area of the given source.
    init(source: ScanSource = .flatbed, colorMode: ScanColorMode = .color, dpi: Int = 300) {
        self.source = source
        self.colorMode = colorMode
        self.dpi = dpi
        width = ScannerModel.maxWidth(dpi: dpi)
        height = ScannerModel.maxHeight(source: source, dpi: dpi)
    }

    /// Clamps resolution and area to what the device supports.
    func normalized() -> ScanRequest {
        var request = self
        let allowed = source.usesFeeder ? ScannerModel.feederResolutions : ScannerModel.resolutions
        let chosen = allowed.min { abs($0 - dpi) < abs($1 - dpi) } ?? 300
        if chosen != dpi {
            let scale = Double(chosen) / Double(dpi)
            request.x = Int(Double(x) * scale)
            request.y = Int(Double(y) * scale)
            request.width = Int(Double(width) * scale)
            request.height = Int(Double(height) * scale)
            request.dpi = chosen
        }
        let maxWidth = ScannerModel.maxWidth(dpi: chosen)
        let maxHeight = ScannerModel.maxHeight(source: source, dpi: chosen)
        request.x = min(max(request.x, 0), maxWidth - 16)
        request.y = min(max(request.y, 0), maxHeight - 16)
        request.width = min(max(request.width, 16), maxWidth - request.x)
        request.height = min(max(request.height, 16), maxHeight - request.y)
        return request
    }

    var bytesPerRow: Int { width * colorMode.channels }

    // The device scans whole 32 pixel columns; we crop the surplus.
    var leftSurplus: Int { x % 32 }
    var rawWidth: Int { (width + leftSurplus + 31) / 32 * 32 }
    var rawBytesPerRow: Int { rawWidth * colorMode.channels }

    /// Above 600 dpi each line arrives as interleaved sub-images.
    var interleave: Int { max(dpi / 600, 1) }
}
