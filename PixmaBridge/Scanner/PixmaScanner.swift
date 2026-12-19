import Foundation

nonisolated enum ScanError: Error, CustomStringConvertible {
    case noPaper
    case busy
    case cancelled
    case device(String)

    var description: String {
        switch self {
        case .noPaper: "no document in the feeder"
        case .busy: "the scanner is busy"
        case .cancelled: "the scan was cancelled"
        case .device(let detail): "scanner error: \(detail)"
        }
    }
}

nonisolated struct ScannedPage: Sendable {
    /// Rows delivered to the sink.
    var rows: Int
    /// The feeder holds another sheet (or the back side of this one).
    var hasMore: Bool
}

/// Scan side of the MX880 series: Canon's "MultiPass" command set (as documented by
/// SANE's pixma backend, generation 4), carried over BJNP.
actor PixmaScanner {
    private enum Command: UInt16 {
        case startSession = 0xdb20
        case gamma = 0xee20
        case status = 0xf320
        case abortSession = 0xef20
        case readImage = 0xd420
        case scanParameters = 0xd820
        case startScan = 0xd920
        case scanStatus = 0xda20
    }

    private enum Status: UInt16 {
        case ok = 0x0606
        case busy = 0x1414
        case failed = 0x1515
    }

    private static let imageBlockSize = 512 * 1024
    private static let xmlStart = [
        """
        <?xml version="1.0" encoding="utf-8" ?>\
        <cmd xmlns:ivec="http://www.canon.com/ns/cmd/2008/07/common/">\
        <ivec:contents><ivec:operation>StartJob</ivec:operation>\
        <ivec:param_set servicetype="scan"><ivec:jobID>00000001</ivec:jobID>\
        <ivec:bidi>1</ivec:bidi></ivec:param_set></ivec:contents></cmd>
        """,
        """
        <?xml version="1.0" encoding="utf-8" ?>\
        <cmd xmlns:ivec="http://www.canon.com/ns/cmd/2008/07/common/" xmlns:vcn="http://www.canon.com/ns/cmd/2008/07/canon/">\
        <ivec:contents><ivec:operation>VendorCmd</ivec:operation>\
        <ivec:param_set servicetype="scan"><ivec:jobID>00000001</ivec:jobID>\
        <vcn:ijoperation>ModeShift</vcn:ijoperation><vcn:ijmode>1</vcn:ijmode>\
        </ivec:param_set></ivec:contents></cmd>
        """,
    ]
    private static let xmlEnd = """
        <?xml version="1.0" encoding="utf-8" ?>\
        <cmd xmlns:ivec="http://www.canon.com/ns/cmd/2008/07/common/">\
        <ivec:contents><ivec:operation>EndJob</ivec:operation>\
        <ivec:param_set servicetype="scan"><ivec:jobID>00000001</ivec:jobID>\
        </ivec:param_set></ivec:contents></cmd>
        """

    private let host: String
    private var lastSource: ScanSource?
    /// A feeder job spans several pages and keeps the device session open between them.
    private var feederSessionOpen = false
    private var feederPage = 0

    init(host: String) {
        self.host = host
    }

    /// Scans one page. `rows` receives complete, cropped lines of `request.bytesPerRow` bytes.
    func scanPage(_ request: ScanRequest, rows: @Sendable (Data) -> Void) async throws -> ScannedPage {
        let link = BJNPSession(host: host, device: .scanner)
        try await link.open(jobTitle: "PixmaBridge")

        var lastBlock: UInt8 = 0
        do {
            try await prepare(request, link: link)
            let delivered = try await transfer(request, link: link, lastBlock: &lastBlock, rows: rows)
            lastSource = request.source
            let hasMore = request.source.usesFeeder && lastBlock != 0x38
            if hasMore {
                feederPage += 1
            } else {
                await endSession(link)
            }
            await link.close()
            return ScannedPage(rows: delivered, hasMore: hasMore)
        } catch {
            await endSession(link)
            await link.close()
            throw Task.isCancelled ? ScanError.cancelled : error
        }
    }

    /// Releases a feeder job that was not scanned to its last page.
    func endFeederJob() async {
        guard feederSessionOpen else { return }
        let link = BJNPSession(host: host, device: .scanner)
        guard (try? await link.open(jobTitle: "PixmaBridge")) != nil else {
            feederSessionOpen = false
            return
        }
        await endSession(link)
        await link.close()
    }

    /// Whether the feeder holds a document. Opens a short device session of its own.
    func feederLoaded() async throws -> Bool {
        let link = BJNPSession(host: host, device: .scanner)
        try await link.open(jobTitle: "PixmaBridge")
        let status = try await execute(.status, link: link, expecting: 16)
        await link.close()
        return status[1] == 0
    }

    // MARK: Scan phases

    private func prepare(_ request: ScanRequest, link: BJNPSession) async throws {
        if !feederSessionOpen {
            feederPage = 0
            for message in Self.xmlStart {
                guard try await dialog(message, link: link) else {
                    throw ScanError.device("the scanner rejected the job")
                }
            }
        }

        if request.source.usesFeeder {
            var loaded = false
            for attempt in 0..<10 {
                if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
                let status = try await execute(.status, link: link, expecting: 16)
                loaded = request.source == .feederDuplex ? (status[1] == 0 || status[2] == 0) : status[1] == 0
                if loaded { break }
            }
            guard loaded else { throw ScanError.noPaper }
        }

        if feederSessionOpen {
            try await Task.sleep(for: .seconds(1))
        } else {
            try await startSession(link)
            // 1024 entry gamma curve, expected three times in a row.
            let gamma = Self.gammaTable(2.2)
            for _ in 0..<3 {
                try await execute(.gamma, parameters: gamma, link: link)
            }
        }

        try await execute(.scanParameters, parameters: parameters(for: request), link: link)
        try await execute(.startScan, link: link)
        if request.source.usesFeeder { feederSessionOpen = true }

        // Lamp warm-up and calibration.
        for _ in 0..<120 {
            let status = try await execute(.scanStatus, link: link, expecting: 8)
            if status[0] & 0x03 != 0 { break }
            try await Task.sleep(for: .seconds(1))
            try Task.checkCancellation()
        }
        try await Task.sleep(for: .seconds(1))
    }

    private func startSession(_ link: BJNPSession) async throws {
        for _ in 0..<12 {
            do {
                try await execute(.startSession, link: link)
                return
            } catch ScanError.busy {
                try await Task.sleep(for: .seconds(1))
            }
        }
        // A previous job never finished; clear it and try once more.
        _ = try? await execute(.abortSession, link: link)
        try await Task.sleep(for: .milliseconds(500))
        try await execute(.startSession, link: link)
    }

    private func transfer(_ request: ScanRequest, link: BJNPSession, lastBlock: inout UInt8, rows: @Sendable (Data) -> Void) async throws -> Int {
        let rawRow = request.rawBytesPerRow
        let channels = request.colorMode.channels
        let cropStart = request.leftSurplus * channels
        let cropLength = request.bytesPerRow
        let interleave = request.interleave
        var pending = Data()
        var delivered = 0
        var scratch = [UInt8](repeating: 0, count: rawRow)

        while lastBlock & 0x28 != 0x28 {
            try Task.checkCancellation()
            let (flags, image) = try await readImageBlock(link, draining: lastBlock & 0x20 != 0)
            lastBlock = flags & 0x38
            if image.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
                continue
            }
            pending.append(image)

            let complete = pending.count / rawRow
            let wanted = min(complete, request.height - delivered)
            if wanted > 0 {
                var output = Data(count: wanted * cropLength)
                pending.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                    output.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                        for row in 0..<wanted {
                            let line = UnsafeRawBufferPointer(rebasing: source[row * rawRow..<(row + 1) * rawRow])
                            let target = UnsafeMutableRawBufferPointer(rebasing: destination[row * cropLength..<(row + 1) * cropLength])
                            if interleave > 1 {
                                Self.deinterleave(line, into: &scratch, channels: channels, parts: interleave)
                                scratch.withUnsafeBytes { ordered in
                                    target.copyMemory(from: UnsafeRawBufferPointer(rebasing: ordered[cropStart..<cropStart + cropLength]))
                                }
                            } else {
                                target.copyMemory(from: UnsafeRawBufferPointer(rebasing: line[cropStart..<cropStart + cropLength]))
                            }
                        }
                    }
                }
                rows(output)
                delivered += wanted
            }
            pending.removeFirst(complete * rawRow)
        }
        return delivered
    }

    private func endSession(_ link: BJNPSession) async {
        _ = try? await execute(.abortSession, link: link)
        _ = try? await dialog(Self.xmlEnd, link: link)
        feederSessionOpen = false
        feederPage = 0
    }

    // MARK: Parameters

    private func parameters(for request: ScanRequest) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: 0x38)
        data[0x00] = request.source.usesFeeder ? 0x02 : 0x01
        data[0x01] = 0x01
        data[0x02] = 0x01
        if request.source == .feederDuplex {
            data[0x02] = 0x03
            data[0x03] = 0x03
        }
        let calibrate = request.source.usesFeeder ? feederPage == 0 : lastSource != request.source
        data[0x05] = calibrate ? 0x01 : 0x00
        Self.put(UInt16(request.dpi) | 0x8000, into: &data, at: 0x08)
        Self.put(UInt16(request.dpi) | 0x8000, into: &data, at: 0x0a)
        Self.put(UInt32(request.x - request.leftSurplus), into: &data, at: 0x0c)
        Self.put(UInt32(request.y), into: &data, at: 0x10)
        Self.put(UInt32(request.rawWidth), into: &data, at: 0x14)
        Self.put(UInt32(request.height), into: &data, at: 0x18)
        data[0x1c] = request.colorMode == .color ? 0x08 : 0x04
        data[0x1d] = UInt8(8 * request.colorMode.channels)
        data[0x1f] = 0x01
        data[0x20] = 0xff
        data[0x21] = 0x81
        data[0x23] = 0x02
        data[0x24] = 0x01
        data[0x30] = 0x01
        return data
    }

    static func gammaTable(_ gamma: Double) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: 1024 * 2 + 8)
        data[0] = 0x10
        put(UInt16(0x0804), into: &data, at: 2)
        for index in 0..<1024 {
            let value = UInt16(65535 * pow(Double(index) / 1023, 1 / gamma) + 0.5)
            data[4 + 2 * index] = UInt8(value & 0xff)
            data[5 + 2 * index] = UInt8(value >> 8)
        }
        return data
    }

    /// Lines above 600 dpi arrive as `parts` consecutive sub-images; pixel i of sub-image j
    /// belongs at position `parts * i + j`.
    static func deinterleave(_ line: UnsafeRawBufferPointer, into output: inout [UInt8], channels: Int, parts: Int) {
        let pixels = line.count / channels
        let partWidth = pixels / parts
        for index in 0..<pixels {
            let target = channels * (parts * (index % partWidth) + index / partWidth)
            for channel in 0..<channels {
                output[target + channel] = line[channels * index + channel]
            }
        }
    }

    private static func put(_ value: UInt16, into data: inout [UInt8], at offset: Int) {
        data[offset] = UInt8(value >> 8)
        data[offset + 1] = UInt8(value & 0xff)
    }

    private static func put(_ value: UInt32, into data: inout [UInt8], at offset: Int) {
        put(UInt16(value >> 16), into: &data, at: offset)
        put(UInt16(value & 0xffff), into: &data, at: offset + 2)
    }

    // MARK: Command transport

    /// Builds a command: 16 byte header, then parameters whose last byte makes them sum to zero.
    static func frame(_ command: UInt16, parameters: [UInt8] = [], expecting: Int = 0) -> Data {
        var data = [UInt8](repeating: 0, count: 16)
        put(command, into: &data, at: 0)
        put(UInt16(parameters.count + expecting), into: &data, at: 14)
        if !parameters.isEmpty {
            var body = parameters
            let sum = body.dropLast().reduce(UInt8(0), &+)
            body[body.count - 1] = 0 &- sum
            data += body
        }
        return Data(data)
    }

    /// Sends a command and returns its `expecting` result bytes (including their checksum).
    @discardableResult
    private func execute(_ command: Command, parameters: [UInt8] = [], link: BJNPSession, expecting: Int = 0) async throws -> [UInt8] {
        try await link.write(Self.frame(command.rawValue, parameters: parameters, expecting: expecting))
        var response = try await readResponse(link, minimum: 8)
        try Self.check(response)
        guard expecting > 0 else { return [] }
        if response.count < 8 + expecting {
            response.append(try await readResponse(link, minimum: 8 + expecting - response.count))
        }
        let result = [UInt8](response.dropFirst(8))
        guard result.count == expecting, result.reduce(UInt8(0), &+) == 0 else {
            throw ScanError.device("damaged answer to command \(String(command.rawValue, radix: 16))")
        }
        return result
    }

    private func dialog(_ message: String, link: BJNPSession) async throws -> Bool {
        try await link.write(Data(message.utf8))
        let response = try await readResponse(link, minimum: 1)
        return String(decoding: response, as: UTF8.self).contains("<ivec:response>OK</ivec:response>")
    }

    private func readImageBlock(_ link: BJNPSession, draining: Bool) async throws -> (flags: UInt8, image: Data) {
        var command = [UInt8](repeating: 0, count: 16)
        Self.put(Command.readImage.rawValue, into: &command, at: 0)
        Self.put(UInt32(draining ? 32 + 8 : Self.imageBlockSize + 8), into: &command, at: 12)
        try await link.write(Data(command))

        var response = try await readResponse(link, minimum: 8)
        try Self.check(response)
        guard response.count >= 16 else { throw ScanError.device("short image block") }
        let flags = response[response.startIndex + 8]
        let length = Int(response.beUInt32(at: 12))
        var idle = 0
        while response.count < 16 + length {
            let more = try await link.read()
            if more.isEmpty {
                idle += 1
                guard idle < 150 else { throw ScanError.device("image data stopped") }
                try await Task.sleep(for: .milliseconds(100))
            } else {
                idle = 0
                response.append(more)
            }
        }
        return (flags, response.dropFirst(16))
    }

    /// The device answers a read with nothing while it is still working.
    private func readResponse(_ link: BJNPSession, minimum: Int) async throws -> Data {
        var response = Data()
        for _ in 0..<150 {
            response.append(try await link.read())
            if response.count >= minimum { return response }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ScanError.device("no answer")
    }

    private static func check(_ response: Data) throws {
        switch Status(rawValue: response.beUInt16(at: 0)) {
        case .ok: return
        case .busy: throw ScanError.busy
        case .failed: throw ScanError.cancelled
        case nil: throw ScanError.device("status \(String(response.beUInt16(at: 0), radix: 16))")
        }
    }
}
