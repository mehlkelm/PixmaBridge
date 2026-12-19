import Foundation

/// Hands scan lines from the (async) scanner to a (blocking) image encoder.
nonisolated final class RowPipe: @unchecked Sendable {
    private let condition = NSCondition()
    private var chunks: [Data] = []
    private var offset = 0
    private var finished = false
    private var storedFailure: Error?
    private var waiter: CheckedContinuation<Void, Never>?

    var failure: Error? {
        condition.withLock { storedFailure }
    }

    func write(_ rows: Data) {
        guard !rows.isEmpty else { return }
        condition.lock()
        chunks.append(rows)
        let waiter = waiter
        self.waiter = nil
        condition.broadcast()
        condition.unlock()
        waiter?.resume()
    }

    func finish(_ error: Error? = nil) {
        condition.lock()
        finished = true
        storedFailure = storedFailure ?? error
        let waiter = waiter
        self.waiter = nil
        condition.broadcast()
        condition.unlock()
        waiter?.resume()
    }

    /// Returns once the first lines have arrived or the scan has ended.
    func firstActivity() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            condition.lock()
            if !chunks.isEmpty || finished {
                condition.unlock()
                continuation.resume()
            } else {
                waiter = continuation
                condition.unlock()
            }
        }
    }

    /// Blocks until `count` bytes are available or the scan has ended. Returns the bytes copied.
    func read(into buffer: UnsafeMutableRawPointer, count: Int) -> Int {
        var copied = 0
        condition.lock()
        defer { condition.unlock() }
        while copied < count {
            guard let chunk = chunks.first else {
                if finished { break }
                condition.wait()
                continue
            }
            let take = min(chunk.count - offset, count - copied)
            chunk.withUnsafeBytes { source in
                (buffer + copied).copyMemory(from: source.baseAddress! + offset, byteCount: take)
            }
            copied += take
            offset += take
            if offset == chunk.count {
                chunks.removeFirst()
                offset = 0
            }
        }
        return copied
    }
}

nonisolated enum PageFormat: String, Sendable, CaseIterable {
    case jpeg = "image/jpeg"
    case pdf = "application/pdf"
}

/// Encodes one scanned page while it is being scanned. Blocking; run it off the
/// cooperative thread pool.
nonisolated enum PageEncoder {
    /// Reads lines from `pipe` and passes encoded data to `output` as it becomes available.
    /// Lines the scanner did not deliver are filled with white, so the page always has
    /// `request.height` rows.
    static func encode(_ pipe: RowPipe, request: ScanRequest, format: PageFormat, output: (Data) -> Void) {
        var encoder = JPEGEncoder(width: request.width, height: request.height, channels: request.colorMode.channels, dpi: request.dpi)
        var document = format == .pdf ? PDFPage(request: request) : nil
        if let head = document?.head { output(head) }

        let stripBytes = JPEGEncoder.stripRows * request.bytesPerRow
        let strip = UnsafeMutableRawBufferPointer.allocate(byteCount: stripBytes, alignment: 1)
        defer { strip.deallocate() }

        var row = 0
        while row < request.height {
            let rows = min(JPEGEncoder.stripRows, request.height - row)
            let wanted = rows * request.bytesPerRow
            let copied = pipe.read(into: strip.baseAddress!, count: wanted)
            if copied < wanted {
                memset(strip.baseAddress! + copied, 0xff, wanted - copied)
            }
            encoder.encode(strip: UnsafeRawBufferPointer(strip), rows: rows)
            row += rows
            // Keep the client fed: it gives up on a connection that stays silent.
            if row % 64 == 0 || row == request.height {
                if row == request.height { encoder.finish() }
                let data = encoder.takeOutput()
                document?.imageLength += data.count
                output(data)
            }
        }
        if let tail = document?.tail { output(tail) }
    }
}

/// A single page PDF around a JPEG stream whose length is only known at the end.
private nonisolated struct PDFPage {
    let head: Data
    var imageLength = 0
    private let offsets: [Int]

    init(request: ScanRequest) {
        let width = String(format: "%.2f", Double(request.width) * 72 / Double(request.dpi))
        let height = String(format: "%.2f", Double(request.height) * 72 / Double(request.dpi))
        let content = "q \(width) 0 0 \(height) 0 0 cm /Im0 Do Q"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 \(width) \(height)] /Resources << /XObject << /Im0 5 0 R >> >> /Contents 4 0 R >>",
            "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream",
        ]
        var data = Data("%PDF-1.4\n".utf8)
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(data.count)
            data.append(Data("\(index + 1) 0 obj\n\(object)\nendobj\n".utf8))
        }
        offsets.append(data.count)
        let colorSpace = request.colorMode == .color ? "/DeviceRGB" : "/DeviceGray"
        data.append(Data("""
            5 0 obj
            << /Type /XObject /Subtype /Image /Width \(request.width) /Height \(request.height) \
            /ColorSpace \(colorSpace) /BitsPerComponent 8 /Filter /DCTDecode /Length 6 0 R >>
            stream\n
            """.utf8))
        head = data
        self.offsets = offsets
    }

    var tail: Data {
        var data = Data("\nendstream\nendobj\n".utf8)
        let lengthOffset = head.count + imageLength + data.count
        data.append(Data("6 0 obj\n\(imageLength)\nendobj\n".utf8))
        let xref = head.count + imageLength + data.count
        var table = "xref\n0 7\n0000000000 65535 f \n"
        for offset in offsets + [lengthOffset] {
            table += String(format: "%010d 00000 n \n", offset)
        }
        table += "trailer\n<< /Size 7 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        data.append(Data(table.utf8))
        return data
    }
}
