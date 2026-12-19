import Foundation

/// The printer as an IPP client sees it: what it can do and how it is doing.
nonisolated enum PrinterDescription {
    static let formats = ["image/urf", "image/pwg-raster", "application/octet-stream"]
    /// The printer's native resolution; anything coarser would only soften text.
    static let resolutions = [600]

    /// Apple Raster capabilities, also announced over Bonjour.
    static let urf = [
        "V1.4", "CP1", "DM1", "IS1-18", "MT1-3-8-10-11-12", "OB9", "PQ3-4-5",
        "RS\(resolutions.map(String.init).joined(separator: "-"))", "SRGB24", "W8",
    ]

    static let operations: [IPPOperation] = [
        .printJob, .validateJob, .createJob, .sendDocument, .cancelJob, .getJobAttributes,
        .getJobs, .getPrinterAttributes, .cancelMyJobs, .closeJob,
    ]

    struct State: Sendable {
        var device: DeviceInfo
        var uuid: String
        /// `ipp://host:port/ipp/print` and `http://host:port`, as the client reaches us.
        var uri: String
        var web: String
        var identity: String
        var status: PrinterStatus
        var started: Date
        var printing: Bool
        var queued: Int
    }

    private static func size(_ media: PrintMedia) -> IPPValue {
        .collection([
            IPPAttribute("x-dimension", .integer(media.width)),
            IPPAttribute("y-dimension", .integer(media.height)),
        ])
    }

    private static func column(_ media: PrintMedia, source: String? = nil, type: String? = nil) -> IPPValue {
        let margins = PrintMedia.margins
        var members = [
            IPPAttribute("media-size", size(media)),
            IPPAttribute("media-bottom-margin", .integer(margins.bottom)),
            IPPAttribute("media-left-margin", .integer(margins.left)),
            IPPAttribute("media-right-margin", .integer(margins.right)),
            IPPAttribute("media-top-margin", .integer(margins.top)),
        ]
        if let source { members.append(IPPAttribute("media-source", .keyword(source))) }
        if let type { members.append(IPPAttribute("media-type", .keyword(type))) }
        return .collection(members)
    }

    static func reasons(_ state: State) -> [String] {
        var reasons: [String] = []
        if state.status.paperOut { reasons.append("media-empty-error") }
        if state.status.needsAttention, !state.status.paperOut { reasons.append("other-error") }
        if state.status.inks.contains(where: { $0.level <= 10 }) { reasons.append("marker-supply-low-warning") }
        return reasons.isEmpty ? ["none"] : reasons
    }

    static func attributes(_ state: State) -> [IPPAttribute] {
        let margins = PrintMedia.margins
        let standard = PrintMedia.standard
        let now = Date()
        let upTime = Int(now.timeIntervalSince(state.started)) + 1
        let inks = state.status.inks
        let stopped = state.status.paperOut || state.status.needsAttention

        // IEEE 1284 identity with the formats this bridge adds.
        var identity = state.identity
        if !identity.isEmpty, !identity.contains("URF") {
            identity = identity.replacingOccurrences(of: "CMD:", with: "CMD:URF,PWGRaster,")
        }

        var attributes: [IPPAttribute] = [
            IPPAttribute("charset-configured", .charset("utf-8")),
            IPPAttribute("charset-supported", .charset("utf-8")),
            IPPAttribute("color-supported", .boolean(true)),
            .keywords("compression-supported", ["none"]),
            IPPAttribute("copies-default", .integer(1)),
            IPPAttribute("copies-supported", .range(1, 99)),
            IPPAttribute("document-format-default", .mimeType(formats[0])),
            IPPAttribute("document-format-supported", formats.map { .mimeType($0) }),
            IPPAttribute("finishings-default", .enumeration(3)),
            IPPAttribute("finishings-supported", .enumeration(3)),
            IPPAttribute("generated-natural-language-supported", .language("en")),
            .keywords("ipp-features-supported", ["airprint-1.8", "ipp-everywhere"]),
            .keywords("ipp-versions-supported", ["1.1", "2.0"]),
            .keywords("job-creation-attributes-supported", ["copies", "media", "media-col", "print-color-mode", "print-quality", "sides"]),
            IPPAttribute("job-ids-supported", .boolean(true)),
            IPPAttribute("job-priority-default", .integer(50)),
            IPPAttribute("job-priority-supported", .integer(1)),
            .keywords("job-sheets-default", ["none"]),
            .keywords("job-sheets-supported", ["none"]),
            IPPAttribute("media-bottom-margin-supported", .integer(margins.bottom)),
            IPPAttribute("media-left-margin-supported", .integer(margins.left)),
            IPPAttribute("media-right-margin-supported", .integer(margins.right)),
            IPPAttribute("media-top-margin-supported", .integer(margins.top)),
            IPPAttribute("media-col-database", PrintMedia.all.map { column($0) }),
            IPPAttribute("media-col-default", column(standard, source: "auto", type: "stationery")),
            IPPAttribute("media-col-ready", column(standard, source: "main", type: "stationery")),
            .keywords("media-col-supported", [
                "media-bottom-margin", "media-left-margin", "media-right-margin", "media-size",
                "media-source", "media-top-margin", "media-type",
            ]),
            .keywords("media-default", [standard.name]),
            .keywords("media-ready", [standard.name]),
            IPPAttribute("media-size-supported", PrintMedia.all.map(size)),
            .keywords("media-source-supported", PrintSource.all.map(\.name)),
            .keywords("media-supported", PrintMedia.all.map(\.name)),
            .keywords("media-type-supported", PrintMediaType.all.map(\.name)),
            IPPAttribute("multiple-document-jobs-supported", .boolean(false)),
            IPPAttribute("multiple-operation-time-out", .integer(120)),
            .keywords("multiple-operation-time-out-action", ["abort-job"]),
            IPPAttribute("natural-language-configured", .language("en")),
            IPPAttribute("number-up-default", .integer(1)),
            IPPAttribute("number-up-supported", .integer(1)),
            IPPAttribute("operations-supported", operations.map { .enumeration($0.rawValue) }),
            IPPAttribute("orientation-requested-default", .enumeration(3)),
            IPPAttribute("orientation-requested-supported", [3, 4, 5, 6].map { .enumeration($0) }),
            .keywords("output-bin-default", ["face-up"]),
            .keywords("output-bin-supported", ["face-up"]),
            IPPAttribute("page-ranges-supported", .boolean(false)),
            IPPAttribute("pages-per-minute", .integer(12)),
            IPPAttribute("pages-per-minute-color", .integer(9)),
            .keywords("pdl-override-supported", ["attempted"]),
            .keywords("print-color-mode-default", ["auto"]),
            .keywords("print-color-mode-supported", ["auto", "color", "monochrome"]),
            .keywords("print-content-optimize-default", ["auto"]),
            .keywords("print-content-optimize-supported", ["auto"]),
            IPPAttribute("print-quality-default", .enumeration(4)),
            IPPAttribute("print-quality-supported", [3, 4, 5].map { .enumeration($0) }),
            .keywords("print-rendering-intent-default", ["auto"]),
            .keywords("print-rendering-intent-supported", ["auto"]),
            IPPAttribute("printer-config-change-date-time", .dateTime(state.started)),
            IPPAttribute("printer-config-change-time", .integer(1)),
            IPPAttribute("printer-current-time", .dateTime(now)),
            IPPAttribute("printer-device-id", .text(identity)),
            .keywords("printer-get-attributes-supported", ["document-format"]),
            IPPAttribute("printer-icons", .uri("\(state.web)/icon.png")),
            IPPAttribute("printer-info", .text(state.device.model)),
            IPPAttribute("printer-is-accepting-jobs", .boolean(true)),
            .keywords("printer-kind", ["document", "envelope", "photo"]),
            IPPAttribute("printer-location", .text("")),
            IPPAttribute("printer-make-and-model", .text(state.device.model)),
            IPPAttribute("printer-more-info", .uri(state.device.adminURL)),
            IPPAttribute("printer-name", .name(state.device.model)),
            IPPAttribute("printer-resolution-default", .resolution(600)),
            IPPAttribute("printer-resolution-supported", .resolution(600)),
            IPPAttribute("printer-state", .enumeration(state.printing ? 4 : stopped ? 5 : 3)),
            IPPAttribute("printer-state-change-date-time", .dateTime(now)),
            IPPAttribute("printer-state-change-time", .integer(upTime)),
            IPPAttribute("printer-state-message", .text("")),
            .keywords("printer-state-reasons", reasons(state)),
            IPPAttribute("printer-up-time", .integer(upTime)),
            IPPAttribute("printer-uri-supported", .uri(state.uri)),
            IPPAttribute("printer-uuid", .uri("urn:uuid:\(state.uuid)")),
            IPPAttribute("pwg-raster-document-resolution-supported", resolutions.map { .resolution($0) }),
            .keywords("pwg-raster-document-sheet-back", ["normal"]),
            .keywords("pwg-raster-document-type-supported", ["sgray_8", "srgb_8"]),
            IPPAttribute("queued-job-count", .integer(state.queued)),
            .keywords("sides-default", [PrintSides.oneSided.rawValue]),
            .keywords("sides-supported", PrintSides.allCases.map(\.rawValue)),
            .keywords("urf-supported", urf),
            .keywords("uri-authentication-supported", ["none"]),
            .keywords("uri-security-supported", ["none"]),
            .keywords("which-jobs-supported", ["completed", "not-completed"]),
        ]

        if !inks.isEmpty {
            attributes += [
                IPPAttribute("marker-colors", inks.map { .name($0.color) }),
                IPPAttribute("marker-high-levels", inks.map { _ in .integer(100) }),
                IPPAttribute("marker-levels", inks.map { .integer($0.level) }),
                IPPAttribute("marker-low-levels", inks.map { _ in .integer(10) }),
                IPPAttribute("marker-names", inks.map { .name($0.name) }),
                IPPAttribute("marker-types", inks.map { _ in .keyword("ink-cartridge") }),
                IPPAttribute("printer-supply", inks.enumerated().map { index, ink in
                    .octets(Data("index=\(index + 1);class=supplyThatIsConsumed;type=inkCartridge;unit=percent;maxcapacity=100;level=\(ink.level);colorantname=\(ink.name.lowercased());".utf8))
                }),
                IPPAttribute("printer-supply-description", inks.map { .text($0.name) }),
            ]
        }
        return attributes
    }

    /// Narrows `attributes` to what a client asked for with `requested-attributes`.
    static func select(_ attributes: [IPPAttribute], requested: [String]?) -> [IPPAttribute] {
        guard let requested, !requested.isEmpty else {
            return attributes.filter { $0.name != "media-col-database" }
        }
        let wanted = Set(requested)
        return attributes.filter { attribute in
            if wanted.contains(attribute.name) { return true }
            if attribute.name == "media-col-database" { return false }
            if wanted.contains("all") { return true }
            let template = attribute.name.hasSuffix("-default") || attribute.name.hasSuffix("-supported") || attribute.name.hasSuffix("-ready")
            return template ? wanted.contains("job-template") : wanted.contains("printer-description")
        }
    }
}
