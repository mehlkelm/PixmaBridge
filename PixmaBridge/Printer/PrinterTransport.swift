import Foundation

/// Carries a print job's command stream to the printer over BJNP.
actor PrinterTransport {
    /// Largest block the printer takes in one packet.
    private static let packetSize = 4096
    /// The command that starts a page; the printer wants it at the head of a packet.
    private static let pageStart = Data([0x1b, 0x5b, 0x4b, 0x02, 0x00, 0x00])
    /// Rest the printer needs between two jobs before it accepts the next.
    private static let pauseBetweenJobs: TimeInterval = 15
    /// How long the printer may sit on a block; cleaning its print head takes minutes.
    private static let patience: Double = 600
    /// How long a sleeping printer may take to open its data port.
    private static let wakeTime: Double = 240

    let host: String
    /// Keeps the stream instead of sending it; for checks that must not use paper.
    let dryRun: Bool

    private var session: BJNPSession?
    private var pending = Data()
    private var lastJobEnded = Date.distantPast
    private var cancelled = false
    private var connected = false
    private(set) var captured = Data()
    private(set) var sent = 0

    init(host: String, dryRun: Bool) {
        self.host = host
        self.dryRun = dryRun
    }

    func begin(title: String) async throws {
        pending = Data()
        captured = Data()
        sent = 0
        cancelled = false
        guard !dryRun else { return }

        let wait = Self.pauseBetweenJobs - Date().timeIntervalSince(lastJobEnded)
        if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        let session = BJNPSession(host: host, device: .printer)
        self.session = session
        connected = false
        let started = Date()
        do {
            try await session.open(jobTitle: title, patience: Self.wakeTime)
        } catch {
            self.session = nil
            throw error
        }
        connected = true
        Log.info("printer took the job after \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
    }

    func send(_ data: Data) async throws {
        pending.append(data)
        // Hold back enough to see a page start that straddles two blocks.
        try await drain(keeping: Self.packetSize + Self.pageStart.count)
    }

    /// Sends what is left and ends the job.
    func end() async throws {
        try await drain(keeping: 0)
        await close()
    }

    /// Drops the job; the printer discards what it has not printed.
    func abort() async {
        pending = Data()
        await close()
    }

    /// Stops waiting for a printer that takes no more data (out of paper, cover open).
    func cancel() {
        cancelled = true
        // A printer that has gone silent would keep the job waiting; hang up on it.
        guard let stuck = session else { return }
        let grace: Double = connected ? 15 : 0
        Task {
            try? await Task.sleep(for: .seconds(grace))
            if cancelled, session === stuck { await stuck.close() }
        }
    }

    private func close() async {
        guard let session else { return }
        await session.close()
        self.session = nil
        lastJobEnded = Date()
    }

    private func drain(keeping reserve: Int) async throws {
        while pending.count > reserve {
            var count = min(Self.packetSize, pending.count)
            let window = pending.prefix(count + Self.pageStart.count - 1).dropFirst()
            if let start = window.range(of: Self.pageStart) {
                count = start.lowerBound - pending.startIndex
            }
            let packet = Data(pending.prefix(count))
            pending = Data(pending.dropFirst(count))
            try await deliver(packet)
        }
    }

    private func deliver(_ packet: Data) async throws {
        sent += packet.count
        if dryRun {
            captured.append(packet)
            return
        }
        guard let session else { throw NetError.closed }
        // The printer answers "nothing taken" while its buffer is full or it waits for paper.
        while try await !session.offer(packet, timeout: Self.patience) {
            if cancelled { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(40))
        }
    }
}
