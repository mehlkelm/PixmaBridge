import Foundation
import Gutenprint

nonisolated enum PrintError: Error, CustomStringConvertible {
    case engineUnavailable
    case unsupportedSize(String)
    case rejected(String)
    case output

    var description: String {
        switch self {
        case .engineUnavailable: "the print engine could not be loaded"
        case .unsupportedSize(let size): "no paper size matches a page of \(size)"
        case .rejected(let reason): "the print engine rejected the page: \(reason)"
        case .output: "the printer stopped taking data"
        }
    }
}

/// Turns a raster document into the printer's command stream.
nonisolated enum PrintRenderer {
    /// Shared with the C callbacks for the length of one job.
    private final class Context {
        let output: (Data) -> Bool
        let cancelled: () -> Bool
        var pending = Data()
        var failed = false
        var rows: UnsafePointer<UInt8>?
        var bytesPerRow = 0
        var messages = ""

        init(output: @escaping (Data) -> Bool, cancelled: @escaping () -> Bool) {
            self.output = output
            self.cancelled = cancelled
        }

        func append(_ bytes: UnsafeRawBufferPointer) {
            guard !failed else { return }
            pending.append(contentsOf: bytes)
            if pending.count >= 64 * 1024 { flush() }
        }

        func flush() {
            guard !failed, !pending.isEmpty else { return }
            if !output(pending) { failed = true }
            pending = Data()
        }
    }

    /// Prints every page of `document` according to `ticket`, handing the command stream to
    /// `output` in order; `output` returns false when the printer is gone. Blocks until the
    /// job is rendered, so it wants a thread of its own. Returns the number of sides printed.
    static func render(
        document: Data,
        ticket: PrintTicket,
        cancelled: @escaping () -> Bool,
        pagePrinted: (Int) -> Void,
        output: @escaping (Data) -> Bool
    ) throws -> Int {
        guard PrintEngine.isReady else { throw PrintError.engineUnavailable }
        let context = Context(output: output, cancelled: cancelled)
        let reference = Unmanaged.passRetained(context)
        defer { reference.release() }

        guard let job = GPJobCreate(
            { context, bytes, count in
                Unmanaged<Context>.fromOpaque(context!).takeUnretainedValue()
                    .append(UnsafeRawBufferPointer(start: bytes, count: count))
            },
            { context, text in
                Unmanaged<Context>.fromOpaque(context!).takeUnretainedValue().messages += String(cString: text)
            },
            reference.toOpaque()
        ) else { throw PrintError.engineUnavailable }

        var sides = 0
        var failure: Error?
        do {
            copies: for copy in 0..<ticket.copies {
                var reader = try RasterDocument(document)
                var last: RasterPage?
                while var page = try reader.nextPage() {
                    if cancelled() || context.failed { break copies }
                    try print(&page, side: sides, ticket: ticket, job: job, context: context)
                    sides += 1
                    pagePrinted(sides)
                    page.pixels = []
                    last = page
                }
                // The next copy starts on a fresh sheet.
                if ticket.sides != .oneSided, sides % 2 == 1, copy + 1 < ticket.copies, var blank = last {
                    blank.pixels = [UInt8](repeating: 0xff, count: blank.bytesPerRow * blank.height)
                    try print(&blank, side: sides, ticket: ticket, job: job, context: context)
                    sides += 1
                }
            }
        } catch {
            failure = error
        }

        // Always close the stream, so the printer lets go of a sheet it has started.
        GPJobFinish(job)
        context.flush()
        if context.failed { throw PrintError.output }
        if let failure { throw failure }
        return sides
    }

    private static func print(_ page: inout RasterPage, side: Int, ticket: PrintTicket, job: OpaquePointer, context: Context) throws {
        guard let media = PrintMedia.matching(width: page.width, height: page.height, dpi: page.dpi) else {
            throw PrintError.unsupportedSize("\(page.width)x\(page.height) pixels at \(page.dpi) dpi")
        }
        // The duplexer feeds the sheet back in bottom first: turned over its long edge,
        // the back side has to come upside down.
        if ticket.sides == .longEdge, side % 2 == 1 {
            rotateHalfTurn(&page)
        }

        let strings = [PrintEngine.driver, media.pageSize, PrintMediaType.named(ticket.mediaType).mediaType,
                       PrintSource.inputSlot(ticket.source), ticket.resolution, ticket.sides.duplex].map { strdup($0) }
        defer { strings.forEach { free($0) } }

        var settings = GPPage(
            driver: strings[0]!,
            pageSize: strings[1],
            mediaType: strings[2],
            inputSlot: strings[3],
            resolution: strings[4],
            duplex: strings[5],
            color: page.channels == 3,
            dpi: Int32(page.dpi),
            rasterWidth: Int32(page.width),
            rasterHeight: Int32(page.height),
            pageNumber: Int32(side)
        )
        context.messages = ""
        context.bytesPerRow = page.bytesPerRow
        let printed = page.pixels.withUnsafeBufferPointer { pixels in
            context.rows = pixels.baseAddress
            defer { context.rows = nil }
            return GPJobPrintPage(job, &settings) { context, row in
                let context = Unmanaged<Context>.fromOpaque(context!).takeUnretainedValue()
                guard !context.failed, !context.cancelled(), let rows = context.rows else { return nil }
                return rows + Int(row) * context.bytesPerRow
            }
        }
        if !printed, !context.failed, !context.cancelled() {
            throw PrintError.rejected(context.messages.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static func rotateHalfTurn(_ page: inout RasterPage) {
        let channels = page.channels
        let count = page.width * page.height
        page.pixels.withUnsafeMutableBufferPointer { pixels in
            var low = 0
            var high = count - 1
            while low < high {
                for channel in 0..<channels {
                    pixels.swapAt(low * channels + channel, high * channels + channel)
                }
                low += 1
                high -= 1
            }
        }
    }
}
