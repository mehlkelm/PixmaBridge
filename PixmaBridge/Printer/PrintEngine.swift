import Foundation
import Gutenprint

/// Swift face of the Gutenprint engine, which turns page rasters into the printer's
/// command stream.
nonisolated enum PrintEngine {
    /// Gutenprint's driver for the MX880 series.
    static let driver = "bjc-MX880-series"

    static let isReady: Bool = {
        let framework = Bundle.main.privateFrameworksURL?.appending(path: "Gutenprint.framework")
        guard let data = framework.flatMap(Bundle.init(url:))?.url(forResource: "GutenprintData", withExtension: "bundle")
        else { return false }
        return GPInitialize(data.path)
    }()

    struct Option: Sendable {
        var defaultChoice: String
        var choices: [String]
    }

    /// The driver's list options, e.g. `PageSize`, `MediaType`, `Resolution`.
    static let options: [String: Option] = {
        guard isReady, let text = GPCopyOptions(driver) else { return [:] }
        defer { free(text) }
        var options: [String: Option] = [:]
        for line in String(cString: text).split(separator: "\n") {
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let values = pair[1].split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            options[String(pair[0])] = Option(defaultChoice: values.first ?? "", choices: Array(values.dropFirst()))
        }
        return options
    }()

    /// Sheet size and printable area in points, origin at the top left.
    struct Geometry: Sendable, Equatable {
        var width: Double
        var height: Double
        var left: Double
        var top: Double
        var right: Double
        var bottom: Double
    }

    /// Geometry of one of the driver's page sizes.
    static func geometry(pageSize: String) -> Geometry? {
        guard isReady else { return nil }
        var g = GPGeometry()
        guard GPGetGeometry(driver, pageSize, &g) else { return nil }
        return Geometry(width: g.width, height: g.height, left: g.left, top: g.top, right: g.right, bottom: g.bottom)
    }
}
