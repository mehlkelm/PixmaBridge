import Foundation

/// A paper size the bridge offers, under its IPP and its Gutenprint name.
nonisolated struct PrintMedia: Sendable, Equatable {
    /// PWG self-describing name, e.g. `iso_a4_210x297mm`.
    var name: String
    /// Gutenprint's `PageSize` choice.
    var pageSize: String
    /// Size in hundredths of a millimetre.
    var width: Int
    var height: Int

    var widthPoints: Double { Double(width) * 72 / 2540 }
    var heightPoints: Double { Double(height) * 72 / 2540 }

    static let all: [PrintMedia] = [
        PrintMedia(name: "iso_a4_210x297mm", pageSize: "A4", width: 21000, height: 29700),
        PrintMedia(name: "na_letter_8.5x11in", pageSize: "Letter", width: 21590, height: 27940),
        PrintMedia(name: "na_legal_8.5x14in", pageSize: "Legal", width: 21590, height: 35560),
        PrintMedia(name: "iso_a5_148x210mm", pageSize: "A5", width: 14800, height: 21000),
        PrintMedia(name: "jis_b5_182x257mm", pageSize: "B5", width: 18200, height: 25700),
        PrintMedia(name: "iso_a6_105x148mm", pageSize: "A6", width: 10500, height: 14800),
        PrintMedia(name: "na_govt-letter_8x10in", pageSize: "c8x10", width: 20320, height: 25400),
        PrintMedia(name: "na_5x7_5x7in", pageSize: "w360h504", width: 12700, height: 17780),
        PrintMedia(name: "na_index-4x6_4x6in", pageSize: "w288h432", width: 10160, height: 15240),
        PrintMedia(name: "na_number-10_4.125x9.5in", pageSize: "COM10", width: 10478, height: 24130),
        PrintMedia(name: "iso_dl_110x220mm", pageSize: "DL", width: 11000, height: 22000),
    ]

    /// A4, or Letter where that is the custom.
    static var standard: PrintMedia {
        Locale.current.measurementSystem == .us ? all[1] : all[0]
    }

    /// The size a raster of `width` x `height` pixels at `dpi` was made for.
    static func matching(width: Int, height: Int, dpi: Int) -> PrintMedia? {
        let points = (Double(width) * 72 / Double(dpi), Double(height) * 72 / Double(dpi))
        return all.first { abs($0.widthPoints - points.0) < 2.5 && abs($0.heightPoints - points.1) < 2.5 }
    }

    /// Unprintable edges in hundredths of a millimetre, as Gutenprint knows them.
    static let margins: (left: Int, top: Int, right: Int, bottom: Int) = {
        func hundredths(_ points: Double) -> Int { Int((points * 2540 / 72).rounded(.up)) }
        guard let area = PrintEngine.geometry(pageSize: "A4") else { return (353, 318, 353, 530) }
        return (hundredths(area.left), hundredths(area.top), hundredths(area.width - area.right), hundredths(area.height - area.bottom))
    }()
}

/// Paper kinds, IPP `media-type` to Gutenprint `MediaType`, with the print modes Gutenprint
/// lists for each on this printer.
nonisolated struct PrintMediaType: Sendable {
    var name: String
    var mediaType: String
    var draft: String
    var normal: String
    var high: String

    static let all: [PrintMediaType] = [
        PrintMediaType(name: "stationery", mediaType: "Plain", draft: "300x300dpi", normal: "600x600dpi", high: "600x600dpi_high"),
        PrintMediaType(name: "photographic-glossy", mediaType: "PhotoPlusGloss2", draft: "600x600dpi_photo", normal: "600x600dpi_photo", high: "600x600dpi_photohigh"),
        PrintMediaType(name: "photographic-semi-gloss", mediaType: "PhotoProSemiGloss", draft: "600x600dpi_photo", normal: "600x600dpi_photo", high: "600x600dpi_photohigh"),
        PrintMediaType(name: "photographic-high-gloss", mediaType: "PhotoProPlat", draft: "600x600dpi_photo", normal: "600x600dpi_photo", high: "600x600dpi_photohigh"),
        PrintMediaType(name: "photographic-matte", mediaType: "PhotopaperMatte", draft: "600x600dpi_photo2", normal: "600x600dpi_photo2", high: "600x600dpi_photohigh"),
        PrintMediaType(name: "photographic", mediaType: "PhotopaperOther", draft: "600x600dpi_photo", normal: "600x600dpi_photo", high: "600x600dpi_photo"),
        PrintMediaType(name: "envelope", mediaType: "Envelope", draft: "600x600dpi_std3", normal: "600x600dpi_std3", high: "600x600dpi_high3"),
    ]

    static func named(_ name: String) -> PrintMediaType {
        all.first { $0.name == name } ?? all[0]
    }
}

/// Paper sources, IPP `media-source` to Gutenprint `InputSlot`.
nonisolated enum PrintSource {
    static let all: [(name: String, inputSlot: String)] = [
        ("auto", "AutoSwitch"),
        ("main", "Cassette"),
        ("rear", "Rear"),
    ]

    static func inputSlot(_ name: String) -> String {
        all.first { $0.name == name }?.inputSlot ?? "AutoSwitch"
    }
}

nonisolated enum PrintSides: String, Sendable, CaseIterable {
    case oneSided = "one-sided"
    case longEdge = "two-sided-long-edge"
    case shortEdge = "two-sided-short-edge"

    var duplex: String {
        switch self {
        case .oneSided: "None"
        case .longEdge: "DuplexNoTumble"
        case .shortEdge: "DuplexTumble"
        }
    }
}

/// What the client asked for besides the pages themselves.
nonisolated struct PrintTicket: Sendable {
    var copies = 1
    var sides = PrintSides.oneSided
    /// IPP `print-quality`: 3 draft, 4 normal, 5 high.
    var quality = 4
    var mediaType = "stationery"
    var source = "auto"

    init() {}

    /// Reads the job template attributes of a request.
    init(_ attributes: [IPPAttribute]) {
        if let copies = attributes["copies"]?.values.first?.int {
            self.copies = min(max(copies, 1), 99)
        }
        if let sides = attributes["sides"]?.values.first?.string.flatMap(PrintSides.init(rawValue:)) {
            self.sides = sides
        }
        if let quality = attributes["print-quality"]?.values.first?.int, (3...5).contains(quality) {
            self.quality = quality
        }
        if let media = attributes["media-col"]?.values.first?.members {
            if let type = media["media-type"]?.values.first?.string { mediaType = type }
            if let source = media["media-source"]?.values.first?.string { self.source = source }
        }
        if let type = attributes["media-type"]?.values.first?.string { mediaType = type }
    }

    /// Gutenprint's print mode for the chosen paper and quality.
    var resolution: String {
        let type = PrintMediaType.named(mediaType)
        return quality == 3 ? type.draft : quality == 5 ? type.high : type.normal
    }
}
