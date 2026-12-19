import Foundation

/// A value of an IPP attribute (RFC 8010).
nonisolated indirect enum IPPValue: Sendable, Equatable {
    case integer(Int)
    case boolean(Bool)
    case enumeration(Int)
    case keyword(String)
    case text(String)
    case name(String)
    case uri(String)
    case uriScheme(String)
    case charset(String)
    case language(String)
    case mimeType(String)
    case resolution(Int)                 // dots per inch, square
    case range(Int, Int)
    case dateTime(Date)
    case octets(Data)
    case collection([IPPAttribute])
    case noValue
    case other(tag: UInt8, Data)

    var string: String? {
        switch self {
        case .keyword(let value), .text(let value), .name(let value), .uri(let value), .uriScheme(let value),
             .charset(let value), .language(let value), .mimeType(let value):
            value
        default:
            nil
        }
    }

    var int: Int? {
        switch self {
        case .integer(let value), .enumeration(let value): value
        default: nil
        }
    }

    var members: [IPPAttribute]? {
        if case .collection(let members) = self { members } else { nil }
    }
}

nonisolated struct IPPAttribute: Sendable, Equatable {
    var name: String
    var values: [IPPValue]

    init(_ name: String, _ values: [IPPValue]) {
        self.name = name
        self.values = values
    }

    init(_ name: String, _ value: IPPValue) {
        self.init(name, [value])
    }

    static func keywords(_ name: String, _ values: [String]) -> IPPAttribute {
        IPPAttribute(name, values.map { .keyword($0) })
    }
}

nonisolated extension Array where Element == IPPAttribute {
    subscript(name: String) -> IPPAttribute? {
        first { $0.name == name }
    }
}

nonisolated enum IPPGroup: UInt8, Sendable {
    case operation = 0x01
    case job = 0x02
    case printer = 0x04
    case unsupported = 0x05
}

nonisolated enum IPPOperation: Int, Sendable, CaseIterable {
    case printJob = 0x0002
    case validateJob = 0x0004
    case createJob = 0x0005
    case sendDocument = 0x0006
    case cancelJob = 0x0008
    case getJobAttributes = 0x0009
    case getJobs = 0x000a
    case getPrinterAttributes = 0x000b
    case cancelMyJobs = 0x0039
    case closeJob = 0x003b
    case identifyPrinter = 0x003c
}

nonisolated enum IPPStatus: Int, Sendable {
    case ok = 0x0000
    case badRequest = 0x0400
    case notFound = 0x0406
    case notPossible = 0x0404
    case documentFormatNotSupported = 0x040a
    case operationNotSupported = 0x0501
    case busy = 0x0507
    case internalError = 0x0500
}

nonisolated struct IPPMessage: Sendable {
    var version: (major: UInt8, minor: UInt8) = (2, 0)
    /// Operation in a request, status in a response.
    var code: Int
    var requestID: Int
    var groups: [(group: IPPGroup, attributes: [IPPAttribute])] = []

    init(code: Int, requestID: Int) {
        self.code = code
        self.requestID = requestID
    }

    /// A response to `request` with the mandatory leading operation attributes.
    init(status: IPPStatus, answering request: IPPMessage) {
        version = request.version
        code = status.rawValue
        requestID = request.requestID
        groups = [(.operation, [
            IPPAttribute("attributes-charset", .charset("utf-8")),
            IPPAttribute("attributes-natural-language", .language("en")),
        ])]
    }

    func attributes(in group: IPPGroup) -> [IPPAttribute] {
        groups.filter { $0.group == group }.flatMap(\.attributes)
    }

    /// First value of an operation or job attribute.
    func value(_ name: String) -> IPPValue? {
        (attributes(in: .operation)[name] ?? attributes(in: .job)[name])?.values.first
    }

    // MARK: Encoding

    func encoded() -> Data {
        var data = Data([version.major, version.minor])
        data.appendBE(UInt16(code))
        data.appendBE(UInt32(truncatingIfNeeded: requestID))
        for (group, attributes) in groups {
            data.append(group.rawValue)
            for attribute in attributes {
                for (index, value) in attribute.values.enumerated() {
                    Self.encode(value, name: index == 0 ? attribute.name : "", into: &data)
                }
            }
        }
        data.append(0x03)
        return data
    }

    private static func encode(_ value: IPPValue, name: String, into data: inout Data) {
        func put(_ tag: UInt8, _ payload: Data) {
            data.append(tag)
            data.appendBE(UInt16(name.utf8.count))
            data.append(Data(name.utf8))
            data.appendBE(UInt16(payload.count))
            data.append(payload)
        }
        func bytes(_ value: Int) -> Data {
            var payload = Data()
            payload.appendBE(UInt32(truncatingIfNeeded: value))
            return payload
        }

        switch value {
        case .integer(let value): put(0x21, bytes(value))
        case .boolean(let value): put(0x22, Data([value ? 1 : 0]))
        case .enumeration(let value): put(0x23, bytes(value))
        case .octets(let value): put(0x30, value)
        case .dateTime(let date):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            var payload = Data()
            payload.appendBE(UInt16(parts.year ?? 2000))
            payload.append(contentsOf: [UInt8(parts.month ?? 1), UInt8(parts.day ?? 1), UInt8(parts.hour ?? 0), UInt8(parts.minute ?? 0), UInt8(parts.second ?? 0), 0, UInt8(ascii: "+"), 0, 0])
            put(0x31, payload)
        case .resolution(let dpi): put(0x32, bytes(dpi) + bytes(dpi) + Data([3]))
        case .range(let lower, let upper): put(0x33, bytes(lower) + bytes(upper))
        case .text(let value): put(0x41, Data(value.utf8))
        case .name(let value): put(0x42, Data(value.utf8))
        case .keyword(let value): put(0x44, Data(value.utf8))
        case .uri(let value): put(0x45, Data(value.utf8))
        case .uriScheme(let value): put(0x46, Data(value.utf8))
        case .charset(let value): put(0x47, Data(value.utf8))
        case .language(let value): put(0x48, Data(value.utf8))
        case .mimeType(let value): put(0x49, Data(value.utf8))
        case .noValue: put(0x13, Data())
        case .other(let tag, let payload): put(tag, payload)
        case .collection(let members):
            put(0x34, Data())
            for member in members {
                data.append(0x4a)
                data.appendBE(UInt16(0))
                data.appendBE(UInt16(member.name.utf8.count))
                data.append(Data(member.name.utf8))
                for value in member.values {
                    encode(value, name: "", into: &data)
                }
            }
            data.append(0x37)
            data.appendBE(UInt16(0))
            data.appendBE(UInt16(0))
        }
    }

    // MARK: Decoding

    /// Parses a message and returns it with the offset where the document data starts.
    static func parse(_ data: Data) -> (message: IPPMessage, documentOffset: Int)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 9 else { return nil }
        var message = IPPMessage(
            code: Int(bytes[2]) << 8 | Int(bytes[3]),
            requestID: Int(bytes[4]) << 24 | Int(bytes[5]) << 16 | Int(bytes[6]) << 8 | Int(bytes[7])
        )
        message.version = (bytes[0], bytes[1])

        var offset = 8
        // Collections nest: each level collects members until its end tag.
        var collections: [[IPPAttribute]] = []
        var collectionNames: [String] = []
        var pendingMember: String?

        func append(_ value: IPPValue, name: String) {
            if !collections.isEmpty {
                if let member = pendingMember {
                    collections[collections.count - 1].append(IPPAttribute(member, value))
                    pendingMember = nil
                } else if !collections[collections.count - 1].isEmpty {
                    collections[collections.count - 1][collections[collections.count - 1].count - 1].values.append(value)
                }
            } else if message.groups.isEmpty {
                return
            } else if name.isEmpty, !message.groups[message.groups.count - 1].attributes.isEmpty {
                let last = message.groups[message.groups.count - 1].attributes.count - 1
                message.groups[message.groups.count - 1].attributes[last].values.append(value)
            } else {
                message.groups[message.groups.count - 1].attributes.append(IPPAttribute(name, value))
            }
        }

        while offset < bytes.count {
            let tag = bytes[offset]
            offset += 1
            if tag == 0x03 { return (message, offset) }
            if tag < 0x10 {
                message.groups.append((IPPGroup(rawValue: tag) ?? .unsupported, []))
                continue
            }
            guard offset + 2 <= bytes.count else { return nil }
            let nameLength = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
            offset += 2
            guard offset + nameLength + 2 <= bytes.count else { return nil }
            let name = String(decoding: bytes[offset..<offset + nameLength], as: UTF8.self)
            offset += nameLength
            let valueLength = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
            offset += 2
            guard offset + valueLength <= bytes.count else { return nil }
            let payload = Data(bytes[offset..<offset + valueLength])
            offset += valueLength
            let text = String(decoding: payload, as: UTF8.self)

            switch tag {
            case 0x34:
                collections.append([])
                collectionNames.append(pendingMember ?? name)
                if collections.count > 1 { pendingMember = nil }
            case 0x4a:
                pendingMember = text
            case 0x37:
                guard let members = collections.popLast(), let owner = collectionNames.popLast() else { return nil }
                if collections.isEmpty {
                    append(.collection(members), name: owner)
                } else {
                    // A nested collection is a member of the enclosing one; an unnamed one is a further value.
                    if owner.isEmpty, !collections[collections.count - 1].isEmpty {
                        collections[collections.count - 1][collections[collections.count - 1].count - 1].values.append(.collection(members))
                    } else {
                        collections[collections.count - 1].append(IPPAttribute(owner, .collection(members)))
                    }
                }
            case 0x21 where valueLength == 4: append(.integer(Int(Int32(bitPattern: payload.beUInt32(at: 0)))), name: name)
            case 0x23 where valueLength == 4: append(.enumeration(Int(Int32(bitPattern: payload.beUInt32(at: 0)))), name: name)
            case 0x22 where valueLength == 1: append(.boolean(payload[payload.startIndex] != 0), name: name)
            case 0x32 where valueLength == 9: append(.resolution(Int(payload.beUInt32(at: 0))), name: name)
            case 0x33 where valueLength == 8:
                append(.range(Int(Int32(bitPattern: payload.beUInt32(at: 0))), Int(Int32(bitPattern: payload.beUInt32(at: 4)))), name: name)
            case 0x30: append(.octets(payload), name: name)
            case 0x41, 0x35: append(.text(tag == 0x35 ? Self.withoutLanguage(payload) : text), name: name)
            case 0x42, 0x36: append(.name(tag == 0x36 ? Self.withoutLanguage(payload) : text), name: name)
            case 0x44: append(.keyword(text), name: name)
            case 0x45: append(.uri(text), name: name)
            case 0x46: append(.uriScheme(text), name: name)
            case 0x47: append(.charset(text), name: name)
            case 0x48: append(.language(text), name: name)
            case 0x49: append(.mimeType(text), name: name)
            case 0x13: append(.noValue, name: name)
            default: append(.other(tag: tag, payload), name: name)
            }
        }
        return nil
    }

    /// textWithLanguage / nameWithLanguage: length, language, length, text.
    private static func withoutLanguage(_ payload: Data) -> String {
        guard payload.count >= 4 else { return "" }
        let languageLength = Int(payload.beUInt16(at: 0))
        guard payload.count >= 4 + languageLength else { return "" }
        return String(decoding: payload.dropFirst(4 + languageLength), as: UTF8.self)
    }
}
