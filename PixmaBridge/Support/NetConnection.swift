import Foundation
import Network

nonisolated enum NetError: Error, CustomStringConvertible {
    case timeout
    case closed
    case refused
    case failed(String)

    var description: String {
        switch self {
        case .timeout: "timed out"
        case .closed: "connection closed"
        case .refused: "connection refused"
        case .failed(let reason): reason
        }
    }
}

/// Thin async wrapper around `NWConnection`. A timeout cancels the connection,
/// so every timeout is terminal for this instance.
nonisolated final class NetConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "ch.zoziapps.PixmaBridge.net")

    init(host: String, port: UInt16, udp: Bool) {
        let parameters: NWParameters
        if udp {
            parameters = .udp
        } else {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            parameters = NWParameters(tls: nil, tcp: tcp)
        }
        connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!,
            using: parameters
        )
    }

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    func start(timeout: Double) async throws {
        try await withDeadline(timeout) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let once = Once()
                self.connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if once.claim() { continuation.resume() }
                    case .waiting(let error):
                        if once.claim() {
                            self.connection.cancel()
                            continuation.resume(throwing: Self.map(error))
                        }
                    case .failed(let error):
                        if once.claim() { continuation.resume(throwing: Self.map(error)) }
                    case .cancelled:
                        if once.claim() { continuation.resume(throwing: NetError.timeout) }
                    default:
                        break
                    }
                }
                self.connection.start(queue: self.queue)
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: Self.map(error))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    /// Reads exactly `count` bytes from a stream connection.
    func receive(exactly count: Int, timeout: Double) async throws -> Data {
        guard count > 0 else { return Data() }
        return try await withDeadline(timeout) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                self.connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                    if let data, data.count == count {
                        continuation.resume(returning: data)
                    } else if let error {
                        continuation.resume(throwing: Self.map(error))
                    } else {
                        continuation.resume(throwing: NetError.closed)
                    }
                }
            }
        }
    }

    /// Reads whatever arrives next on a stream connection, up to `maximum` bytes.
    /// Returns nil once the peer has closed the connection.
    func receive(upTo maximum: Int, timeout: Double) async throws -> Data? {
        try await withDeadline(timeout) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                self.connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if let error {
                        continuation.resume(throwing: Self.map(error))
                    } else if isComplete {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(returning: Data())
                    }
                }
            }
        }
    }

    /// Reads one datagram.
    func receiveMessage(timeout: Double) async throws -> Data {
        try await withDeadline(timeout) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                self.connection.receiveMessage { data, _, _, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if let error {
                        continuation.resume(throwing: Self.map(error))
                    } else {
                        continuation.resume(throwing: NetError.closed)
                    }
                }
            }
        }
    }

    func cancel() {
        connection.cancel()
    }

    private func withDeadline<T: Sendable>(_ seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let timer = DispatchWorkItem { [connection] in connection.cancel() }
        queue.asyncAfter(deadline: .now() + seconds, execute: timer)
        defer { timer.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await operation()
            } onCancel: { [connection] in
                connection.cancel()
            }
        } catch let error as NWError {
            throw Self.map(error)
        }
    }

    private static func map(_ error: NWError) -> NetError {
        switch error {
        case .posix(.ECANCELED): .timeout
        case .posix(.ECONNREFUSED): .refused
        case .posix(.ETIMEDOUT): .timeout
        default: .failed(error.localizedDescription)
        }
    }
}

/// One-shot latch for callbacks that may fire more than once.
nonisolated final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
