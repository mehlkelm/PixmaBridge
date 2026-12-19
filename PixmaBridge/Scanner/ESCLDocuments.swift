import Foundation

/// The scan settings an eSCL client posts to start a job.
nonisolated struct ESCLScanSettings: Sendable {
    var source = ScanSource.flatbed
    var colorMode = ScanColorMode.color
    var dpi = 300
    var format = PageFormat.jpeg
    /// Scan region in 1/300 inch; nil for the whole scan area.
    var region: (x: Int, y: Int, width: Int, height: Int)?

    init?(xml: Data) {
        let reader = LeafReader()
        let parser = XMLParser(data: xml)
        parser.delegate = reader
        guard parser.parse() else { return nil }
        let values = reader.values

        let duplex = values["Duplex"]?.lowercased() == "true"
        if let input = values["InputSource"], input.lowercased() != "platen" {
            source = duplex ? .feederDuplex : .feeder
        }
        if let mode = values["ColorMode"], !mode.hasPrefix("RGB") {
            colorMode = .gray
        }
        if let resolution = Int(values["XResolution"] ?? "") {
            dpi = resolution
        }
        if let type = values["DocumentFormatExt"] ?? values["DocumentFormat"], let format = PageFormat(rawValue: type) {
            self.format = format
        }
        if let width = Int(values["Width"] ?? ""), let height = Int(values["Height"] ?? "") {
            region = (Int(values["XOffset"] ?? "") ?? 0, Int(values["YOffset"] ?? "") ?? 0, width, height)
        }
    }

    var scanRequest: ScanRequest {
        var request = ScanRequest(source: source, colorMode: colorMode, dpi: dpi)
        if let region {
            request.x = region.x * dpi / 300
            request.y = region.y * dpi / 300
            request.width = region.width * dpi / 300
            request.height = region.height * dpi / 300
        }
        return request.normalized()
    }

    /// Collects the text of every leaf element by its local name.
    private final class LeafReader: NSObject, XMLParserDelegate {
        var values: [String: String] = [:]
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { values[name] = value }
            text = ""
        }
    }
}

/// The XML documents an eSCL scanner serves.
nonisolated enum ESCLDocuments {
    static let version = "2.63"
    private static let namespaces = """
        xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" \
        xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm"
        """

    static func capabilities(model: String, uuid: String, adminURL: String, iconURL: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <scan:ScannerCapabilities \(namespaces)>
        <pwg:Version>\(version)</pwg:Version>
        <pwg:MakeAndModel>\(escape(model))</pwg:MakeAndModel>
        <scan:UUID>\(uuid)</scan:UUID>
        <scan:AdminURI>\(escape(adminURL))</scan:AdminURI>
        <scan:IconURI>\(escape(iconURL))</scan:IconURI>
        <scan:Platen>
        <scan:PlatenInputCaps>\(inputCaps(source: .flatbed))</scan:PlatenInputCaps>
        </scan:Platen>
        <scan:Adf>
        <scan:AdfSimplexInputCaps>\(inputCaps(source: .feeder))</scan:AdfSimplexInputCaps>
        <scan:AdfDuplexInputCaps>\(inputCaps(source: .feederDuplex))</scan:AdfDuplexInputCaps>
        <scan:FeederCapacity>35</scan:FeederCapacity>
        <scan:AdfOptions>
        <scan:AdfOption>DetectPaperLoaded</scan:AdfOption>
        <scan:AdfOption>Duplex</scan:AdfOption>
        </scan:AdfOptions>
        </scan:Adf>
        </scan:ScannerCapabilities>
        """
    }

    private static func inputCaps(source: ScanSource) -> String {
        let resolutions = source.usesFeeder ? ScannerModel.feederResolutions : ScannerModel.resolutions
        let discrete = resolutions.map {
            "<scan:DiscreteResolution><scan:XResolution>\($0)</scan:XResolution><scan:YResolution>\($0)</scan:YResolution></scan:DiscreteResolution>"
        }.joined()
        let formats = PageFormat.allCases
        return """
            <scan:MinWidth>16</scan:MinWidth>
            <scan:MaxWidth>\(ScannerModel.maxWidth(dpi: 300))</scan:MaxWidth>
            <scan:MinHeight>16</scan:MinHeight>
            <scan:MaxHeight>\(ScannerModel.maxHeight(source: source, dpi: 300))</scan:MaxHeight>
            <scan:MaxScanRegions>1</scan:MaxScanRegions>
            <scan:SettingProfiles>
            <scan:SettingProfile>
            <scan:ColorModes>
            <scan:ColorMode>RGB24</scan:ColorMode>
            <scan:ColorMode>Grayscale8</scan:ColorMode>
            </scan:ColorModes>
            <scan:DocumentFormats>
            \(formats.map { "<pwg:DocumentFormat>\($0.rawValue)</pwg:DocumentFormat>" }.joined())
            \(formats.map { "<scan:DocumentFormatExt>\($0.rawValue)</scan:DocumentFormatExt>" }.joined())
            </scan:DocumentFormats>
            <scan:SupportedResolutions>
            <scan:DiscreteResolutions>\(discrete)</scan:DiscreteResolutions>
            </scan:SupportedResolutions>
            </scan:SettingProfile>
            </scan:SettingProfiles>
            <scan:SupportedIntents>
            <scan:Intent>Document</scan:Intent>
            <scan:Intent>TextAndGraphic</scan:Intent>
            <scan:Intent>Photo</scan:Intent>
            <scan:Intent>Preview</scan:Intent>
            </scan:SupportedIntents>
            <scan:MaxOpticalXResolution>\(resolutions.last!)</scan:MaxOpticalXResolution>
            <scan:MaxOpticalYResolution>\(resolutions.last!)</scan:MaxOpticalYResolution>
            """
    }

    struct JobSummary: Sendable {
        var id: String
        var state: String
        var reason: String
        var age: Int
        var imagesCompleted: Int
        var imagesToTransfer: Int
    }

    static func status(scanning: Bool, feederLoaded: Bool, jobs: [JobSummary]) -> String {
        let feeder = scanning ? "ScannerAdfProcessing" : feederLoaded ? "ScannerAdfLoaded" : "ScannerAdfEmpty"
        let jobInfo = jobs.map {
            """
            <scan:JobInfo>
            <pwg:JobUri>/eSCL/ScanJobs/\($0.id)</pwg:JobUri>
            <pwg:JobUuid>\($0.id)</pwg:JobUuid>
            <scan:Age>\($0.age)</scan:Age>
            <pwg:ImagesCompleted>\($0.imagesCompleted)</pwg:ImagesCompleted>
            <pwg:ImagesToTransfer>\($0.imagesToTransfer)</pwg:ImagesToTransfer>
            <pwg:JobState>\($0.state)</pwg:JobState>
            <pwg:JobStateReasons><pwg:JobStateReason>\($0.reason)</pwg:JobStateReason></pwg:JobStateReasons>
            </scan:JobInfo>
            """
        }.joined(separator: "\n")
        return """
            <?xml version="1.0" encoding="UTF-8"?>
            <scan:ScannerStatus \(namespaces)>
            <pwg:Version>\(version)</pwg:Version>
            <pwg:State>\(scanning ? "Processing" : "Idle")</pwg:State>
            <scan:AdfState>\(feeder)</scan:AdfState>
            <scan:Jobs>
            \(jobInfo)
            </scan:Jobs>
            </scan:ScannerStatus>
            """
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
