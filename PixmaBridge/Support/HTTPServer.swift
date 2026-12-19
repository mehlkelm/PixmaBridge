import Foundation
import Network

nonisolated struct HTTPRequest: Sendable {
    var method: String
    var path: String
    var headers: [String: String]
    var body: Data

    /// `Host` header, used to build absolute URLs for the client.
    var host: String { headers["host"] ?? "localhost" }
}

nonisolated struct HTTPResponse: Sendable {
    enum Body: Sendable {
        case data(Data)
        /// Sent with chunked transfer encoding; return when the body is complete.
        case stream(@Sendable (HTTPBodyWriter) async -> Void)
    }

    var status: Int
    var headers: [(String, String)] = []
    var body: Body = .data(Data())

    static func status(_ status: Int) -> HTTPResponse {
        HTTPResponse(status: status)
    }

    static func content(_ data: Data, type: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", type)], body: .data(data))
    }

    static func xml(_ document: String) -> HTTPResponse {
        content(Data(document.utf8), type: "text/xml")
    }
}

nonisolated final class HTTPBodyWriter: Sendable {
    private let connection: NetConnection
    private let failed = Once()

    fileprivate init(connection: NetConnection) {
        self.connection = connection
    }

    /// False once the client has gone away.
    @discardableResult
    func write(_ data: Data) async -> Bool {
        guard !data.isEmpty else { return true }
        var chunk = Data("\(String(data.count, radix: 16))\r\n".utf8)
        chunk.append(data)
        chunk.append(Data("\r\n".utf8))
        do {
            try await connection.send(chunk)
            return true
        } catch {
            _ = failed.claim()
            return false
        }
    }

    /// Blocking variant for encoder threads.
    @discardableResult
    func writeBlocking(_ data: Data) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let result = Once()
        Task {
            if await write(data) { _ = result.claim() }
            done.signal()
        }
        done.wait()
        return !result.claim()
    }
}

/// A small HTTP/1.1 server: enough for the eSCL and IPP conversations macOS holds with a device.
nonisolated final class HTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    private let listener: NWListener
    private let handler: Handler
    private let queue = DispatchQueue(label: "ch.zoziapps.PixmaBridge.http")

    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init(service: NWListener.Service?, localOnly: Bool, handler: @escaping Handler) throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if localOnly {
            parameters.requiredInterfaceType = .loopback
        }
        listener = try NWListener(using: parameters)
        listener.service = service
        self.handler = handler
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume() }
                case .failed(let error):
                    if once.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                connection.start(queue: self.queue)
                Task { await self.serve(NetConnection(connection)) }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    private func serve(_ connection: NetConnection) async {
        defer { connection.cancel() }
        var buffer = Data()
        while true {
            guard let request = try? await readRequest(connection, buffer: &buffer) else { return }
            let response = await handler(request)
            let keepAlive = request.headers["connection"]?.lowercased() != "close"
            guard await send(response, to: connection, keepAlive: keepAlive), keepAlive else { return }
        }
    }

    private func readRequest(_ connection: NetConnection, buffer: inout Data) async throws -> HTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        var headerEnd = buffer.range(of: separator)
        while headerEnd == nil {
            guard buffer.count < 64 * 1024,
                  let more = try await connection.receive(upTo: 64 * 1024, timeout: 120)
            else { return nil }
            buffer.append(more)
            headerEnd = buffer.range(of: separator)
        }
        guard let headerEnd else { return nil }

        let head = String(decoding: buffer[buffer.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        buffer = Data(buffer[headerEnd.upperBound...])

        if headers["expect"]?.lowercased() == "100-continue" {
            try await connection.send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }

        var body = Data()
        if headers["transfer-encoding"]?.lowercased() == "chunked" {
            while true {
                let line = try await readLine(connection, buffer: &buffer)
                guard let size = Int(line.split(separator: ";").first ?? "", radix: 16) else { return nil }
                if size == 0 {
                    while try await !readLine(connection, buffer: &buffer).isEmpty {}
                    break
                }
                try await fill(&buffer, to: size + 2, from: connection)
                body.append(buffer.prefix(size))
                buffer = Data(buffer.dropFirst(size + 2))
            }
        } else if let length = Int(headers["content-length"] ?? "") {
            try await fill(&buffer, to: length, from: connection)
            body = Data(buffer.prefix(length))
            buffer = Data(buffer.dropFirst(length))
        }

        return HTTPRequest(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: body)
    }

    private func fill(_ buffer: inout Data, to count: Int, from connection: NetConnection) async throws {
        while buffer.count < count {
            guard let more = try await connection.receive(upTo: 256 * 1024, timeout: 120) else { throw NetError.closed }
            buffer.append(more)
        }
    }

    private func readLine(_ connection: NetConnection, buffer: inout Data) async throws -> String {
        let newline = Data("\r\n".utf8)
        while true {
            if let end = buffer.range(of: newline) {
                let line = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
                buffer = Data(buffer[end.upperBound...])
                return line
            }
            guard let more = try await connection.receive(upTo: 64 * 1024, timeout: 120) else { throw NetError.closed }
            buffer.append(more)
        }
    }

    private func send(_ response: HTTPResponse, to connection: NetConnection, keepAlive: Bool) async -> Bool {
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        for (name, value) in response.headers {
            head += "\(name): \(value)\r\n"
        }
        head += "Server: PixmaBridge\r\n"
        head += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n"
        do {
            switch response.body {
            case .data(let data):
                head += "Content-Length: \(data.count)\r\n\r\n"
                try await connection.send(Data(head.utf8) + data)
            case .stream(let produce):
                head += "Transfer-Encoding: chunked\r\n\r\n"
                try await connection.send(Data(head.utf8))
                await produce(HTTPBodyWriter(connection: connection))
                try await connection.send(Data("0\r\n\r\n".utf8))
            }
            return true
        } catch {
            return false
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 201: "Created"
        case 400: "Bad Request"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 410: "Gone"
        case 503: "Service Unavailable"
        default: "Status"
        }
    }
}
