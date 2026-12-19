import Foundation

/// What the printer reports about itself over BJNP.
nonisolated struct PrinterStatus: Sendable, Equatable {
    struct Ink: Sendable, Equatable {
        /// Canon's tank code: PBK, BK, C, M, Y.
        var code: String
        /// Remaining ink in percent.
        var level: Int

        var name: String {
            switch code {
            case "PBK": "Pigment Black"
            case "BK": "Black"
            case "C": "Cyan"
            case "M": "Magenta"
            case "Y": "Yellow"
            default: code
            }
        }

        var color: String {
            switch code {
            case "C": "#00FFFF"
            case "M": "#FF00FF"
            case "Y": "#FFFF00"
            default: "#000000"
            }
        }
    }

    var inks: [Ink] = []
    var isPrinting = false
    var isBusy = false
    var needsAttention = false
    var paperOut = false

    static let unknown = PrinterStatus()

    /// Parses the status document, whose `ReadData` element holds `KEY:value;` fields:
    /// `BST:00;...;CIR:PBK=100,M=100,C=100,BK=100,Y=100;DJS:NO;...`
    init(document: String) {
        guard let start = document.range(of: "ReadData>"),
              let end = document.range(of: "</", range: start.upperBound..<document.endIndex)
        else { return }
        var fields: [String: String] = [:]
        for field in document[start.upperBound..<end.lowerBound].split(separator: ";") {
            let pair = field.split(separator: ":", maxSplits: 1)
            if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
        }

        if let state = fields["BST"].flatMap({ Int($0, radix: 16) }) {
            isPrinting = state & 0x80 != 0
            isBusy = state & 0x20 != 0
            needsAttention = state & 0x08 != 0
        }
        paperOut = fields["DJS"] == "ID"
        inks = (fields["CIR"] ?? "").split(separator: ",").compactMap { entry in
            let pair = entry.split(separator: "=")
            guard pair.count == 2, let level = Int(pair[1]) else { return nil }
            return Ink(code: String(pair[0]), level: level)
        }
        // Black tanks first, as on the printer.
        let order = ["PBK", "BK", "C", "M", "Y"]
        inks.sort { (order.firstIndex(of: $0.code) ?? 9) < (order.firstIndex(of: $1.code) ?? 9) }
    }

    private init() {}
}
