import Foundation

/// Canon's BJNP network protocol: UDP for control, TCP for the data channel.
nonisolated enum BJNPDevice: UInt8, Sendable {
    case printer = 0x01
    case scanner = 0x02

    var port: UInt16 {
        switch self {
        case .printer: 8611
        case .scanner: 8612
        }
    }
}

nonisolated enum BJNPCommand: UInt8, Sendable {
    case discover = 0x01
    case jobDetails = 0x10
    case close = 0x11
    case read = 0x20        // TCP: read from device. UDP: printer status.
    case send = 0x21
    case identity = 0x30
}

nonisolated enum BJNPError: Error, CustomStringConvertible {
    case malformedResponse(String)
    case unreachable
    case busy

    var description: String {
        switch self {
        case .malformedResponse(let detail): "unexpected answer from the device (\(detail))"
        case .unreachable: "the device does not answer"
        case .busy: "the device does not accept a data connection"
        }
    }
}

nonisolated struct BJNPHeader: Sendable, Equatable {
    static let size = 16

    var device: BJNPDevice
    var isResponse = false
    var command: UInt8
    var sequence: UInt16 = 0
    var session: UInt16 = 0
    var payloadLength: UInt32 = 0

    func encoded() -> Data {
        var data = Data("BJNP".utf8)
        data.append(device.rawValue | (isResponse ? 0x80 : 0))
        data.append(command)
        data.appendBE(UInt16(0))
        data.appendBE(sequence)
        data.appendBE(session)
        data.appendBE(payloadLength)
        return data
    }

    init(device: BJNPDevice, command: UInt8, sequence: UInt16 = 0, session: UInt16 = 0, payloadLength: UInt32 = 0) {
        self.device = device
        self.command = command
        self.sequence = sequence
        self.session = session
        self.payloadLength = payloadLength
    }

    init?(_ data: Data) {
        guard data.count >= Self.size, data.prefix(4) == Data("BJNP".utf8) else { return nil }
        let bytes = [UInt8](data.prefix(Self.size))
        guard let device = BJNPDevice(rawValue: bytes[4] & 0x7f) else { return nil }
        self.device = device
        isResponse = bytes[4] & 0x80 != 0
        command = bytes[5]
        sequence = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
        session = UInt16(bytes[10]) << 8 | UInt16(bytes[11])
        payloadLength = UInt32(bytes[12]) << 24 | UInt32(bytes[13]) << 16 | UInt32(bytes[14]) << 8 | UInt32(bytes[15])
    }
}

/// One BJNP conversation with either the print or the scan side of a device.
actor BJNPSession {
    let host: String
    let device: BJNPDevice

    private var sequence: UInt16 = 0
    private var session: UInt16 = 0
    private var tcp: NetConnection?
    private var closed = false

    /// How often a control request is repeated before the device counts as unreachable.
    private let attempts: Int

    init(host: String, device: BJNPDevice, attempts: Int = 3) {
        self.host = host
        self.device = device
        self.attempts = attempts
    }

    // MARK: Control channel

    private func nextHeader(_ command: BJNPCommand, payloadLength: Int = 0) -> BJNPHeader {
        sequence &+= 1
        return BJNPHeader(device: device, command: command.rawValue, sequence: sequence, session: session, payloadLength: UInt32(payloadLength))
    }

    private func control(_ command: BJNPCommand, payload: Data = Data(), attempts: Int? = nil) async throws -> (header: BJNPHeader, payload: Data) {
        let header = nextHeader(command, payloadLength: payload.count)
        let packet = header.encoded() + payload
        for _ in 0..<(attempts ?? self.attempts) {
            let udp = NetConnection(host: host, port: device.port, udp: true)
            defer { udp.cancel() }
            do {
                try await udp.start(timeout: 3)
                try await udp.send(packet)
                let answer = try await udp.receiveMessage(timeout: 3)
                guard let responseHeader = BJNPHeader(answer), responseHeader.command == command.rawValue else {
                    throw BJNPError.malformedResponse("control \(command)")
                }
                return (responseHeader, answer.dropFirst(BJNPHeader.size))
            } catch NetError.timeout {
                continue
            }
        }
        throw BJNPError.unreachable
    }

    /// The IEEE 1284 device ID, e.g. `MFG:Canon;CMD:...;MDL:MX880 series;...`.
    func identity() async throws -> String {
        let answer = try await control(.identity)
        return String(decoding: answer.payload.dropFirst(2), as: UTF8.self)
    }

    /// The device's status document (printer side): state, ink levels, cartridges.
    func status() async throws -> String {
        let answer = try await control(.read)
        return String(decoding: answer.payload, as: UTF8.self)
    }

    // MARK: Data channel

    /// Announces a job and opens the TCP data channel. The device only starts listening
    /// once the job is announced, and a printer that was asleep takes its time: keep
    /// knocking for `patience` seconds, announcing afresh every half minute.
    func open(jobTitle: String, patience: Double = 60) async throws {
        var payload = Data(count: 8)
        payload.append(Self.utf16Field(ProcessInfo.processInfo.hostName, length: 64))
        payload.append(Self.utf16Field(NSUserName(), length: 64))
        payload.append(Self.utf16Field(jobTitle, length: 256))

        closed = false
        let deadline = Date().addingTimeInterval(patience)
        while true {
            session = 0
            session = try await control(.jobDetails, payload: payload).header.session

            let announcedUntil = min(Date().addingTimeInterval(30), deadline)
            while Date() < announcedUntil, !closed {
                let connection = NetConnection(host: host, port: device.port, udp: false)
                if (try? await connection.start(timeout: 2)) != nil, !closed {
                    tcp = connection
                    return
                }
                connection.cancel()
                try? await Task.sleep(for: .milliseconds(500))
            }
            // Take the unanswered announcement back before trying again or giving up.
            _ = try? await control(.close, attempts: 1)
            session = 0
            if closed { throw CancellationError() }
            if Date() >= deadline { throw BJNPError.busy }
        }
    }

    /// Sends one block and waits for the device to acknowledge it.
    func write(_ data: Data) async throws {
        guard try await offer(data) else {
            throw BJNPError.malformedResponse("device accepted none of \(data.count) bytes")
        }
    }

    /// Sends one block. False means the device took nothing (a printer's buffer is full,
    /// or it waits for paper) and the same block has to be offered again.
    func offer(_ data: Data, timeout: Double = 60) async throws -> Bool {
        guard let tcp else { throw NetError.closed }
        let header = nextHeader(.send, payloadLength: data.count)
        try await tcp.send(header.encoded() + data)
        let response = try await receiveHeader(expecting: header, timeout: timeout)
        guard response.payloadLength == 4 else {
            throw BJNPError.malformedResponse("write acknowledgement length \(response.payloadLength)")
        }
        let accepted = try await tcp.receive(exactly: 4, timeout: timeout).beUInt32(at: 0)
        if accepted == 0 { return false }
        guard accepted == data.count else {
            throw BJNPError.malformedResponse("device accepted \(accepted) of \(data.count) bytes")
        }
        return true
    }

    /// Asks the device for its next block. An empty result means nothing is ready yet.
    func read(timeout: Double = 30) async throws -> Data {
        guard let tcp else { throw NetError.closed }
        let header = nextHeader(.read)
        try await tcp.send(header.encoded())
        let response = try await receiveHeader(expecting: header, timeout: timeout)
        return try await tcp.receive(exactly: Int(response.payloadLength), timeout: timeout)
    }

    private func receiveHeader(expecting request: BJNPHeader, timeout: Double) async throws -> BJNPHeader {
        guard let tcp else { throw NetError.closed }
        let data = try await tcp.receive(exactly: BJNPHeader.size, timeout: timeout)
        guard let response = BJNPHeader(data),
              response.command == request.command,
              response.sequence == request.sequence
        else {
            throw BJNPError.malformedResponse("header \(data.map { String(format: "%02x", $0) }.joined())")
        }
        return response
    }

    /// Ends the job and closes the data channel; also stops an `open` that is still trying.
    func close() async {
        closed = true
        guard let tcp else { return }
        _ = try? await control(.close, attempts: 1)
        tcp.cancel()
        self.tcp = nil
        session = 0
    }

    private static func utf16Field(_ string: String, length: Int) -> Data {
        var field = Data(capacity: length)
        for unit in string.utf16.prefix(length / 2 - 1) {
            field.appendBE(unit)
        }
        field.append(Data(count: length - field.count))
        return field
    }
}

nonisolated extension Data {
    mutating func appendBE(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xff))
    }

    mutating func appendBE(_ value: UInt32) {
        appendBE(UInt16(value >> 16))
        appendBE(UInt16(value & 0xffff))
    }

    func beUInt16(at offset: Int) -> UInt16 {
        UInt16(self[startIndex + offset]) << 8 | UInt16(self[startIndex + offset + 1])
    }

    func beUInt32(at offset: Int) -> UInt32 {
        UInt32(beUInt16(at: offset)) << 16 | UInt32(beUInt16(at: offset + 2))
    }
}
