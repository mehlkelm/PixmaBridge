import Foundation

/// A flag one thread raises and another reads.
nonisolated final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    var isRaised: Bool { lock.withLock { raised } }

    func raise() {
        lock.withLock { raised = true }
    }
}

/// The IPP printer macOS prints to; jobs go through Gutenprint to the Canon device.
actor IPPService {
    private enum JobState: Int {
        case pending = 3
        case held = 4
        case processing = 5
        case canceled = 7
        case aborted = 8
        case completed = 9

        var isFinal: Bool { rawValue >= 7 }
    }

    private struct Job {
        var id: Int
        var name: String
        var user: String
        var ticket: PrintTicket
        var document: Data?
        var size = 0
        var state = JobState.held
        var message = ""
        var created = Date()
        var processing: Date?
        var completed: Date?
        var sides = 0
        let cancel = Signal()
    }

    private let device: DeviceInfo
    private let uuid: String
    private let transport: PrinterTransport
    private let started = Date()

    private var jobs: [Job] = []
    private var nextJob = 1
    private var printing = false
    private var identity = ""
    private var status = PrinterStatus.unknown
    private var statusRead = Date.distantPast
    private var readingStatus = false
    /// Dry runs keep the client's raster for inspection.
    private var lastDocument = Data()

    init(device: DeviceInfo, uuid: String, transport: PrinterTransport) {
        self.device = device
        self.uuid = uuid
        self.transport = transport
    }

    /// Reads identity and state once, so the first client gets real answers.
    func prepare() async {
        await readStatus()
    }

    // MARK: HTTP

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        if request.method == "GET" {
            switch request.path {
            case "/icon.png":
                return .content(DeviceIcon.png, type: "image/png")
            case "/last-job" where transport.dryRun:
                return .content(await transport.captured, type: "application/octet-stream")
            case "/last-document" where transport.dryRun:
                return .content(lastDocument, type: "application/octet-stream")
            default:
                return .status(404)
            }
        }
        guard request.method == "POST", let (message, offset) = IPPMessage.parse(request.body) else {
            return .status(400)
        }
        let document = Data(request.body.dropFirst(offset))
        let response = respond(to: message, document: document, host: request.host)
        return .content(response.encoded(), type: "application/ipp")
    }

    // MARK: Operations

    private func respond(to request: IPPMessage, document: Data, host: String) -> IPPMessage {
        guard let operation = IPPOperation(rawValue: request.code), PrinterDescription.operations.contains(operation) else {
            return IPPMessage(status: .operationNotSupported, answering: request)
        }
        let uri = "ipp://\(host)/ipp/print"

        switch operation {
        case .getPrinterAttributes:
            refreshStatus()
            let state = PrinterDescription.State(
                device: device, uuid: uuid, uri: uri, web: "http://\(host)", identity: identity, status: status,
                started: started, printing: printing, queued: jobs.count { !$0.state.isFinal }
            )
            let requested = request.attributes(in: .operation)["requested-attributes"]?.values.compactMap(\.string)
            var response = IPPMessage(status: .ok, answering: request)
            response.groups.append((.printer, PrinterDescription.select(PrinterDescription.attributes(state), requested: requested)))
            return response

        case .validateJob:
            guard formatAccepted(request) else {
                return IPPMessage(status: .documentFormatNotSupported, answering: request)
            }
            return IPPMessage(status: .ok, answering: request)

        case .printJob:
            guard formatAccepted(request), (try? RasterDocument(document)) != nil else {
                return IPPMessage(status: .documentFormatNotSupported, answering: request)
            }
            var job = makeJob(request)
            job.document = document
            job.size = document.count
            job.state = .pending
            jobs.append(job)
            startNext()
            return answer(request, job: job.id, uri: uri)

        case .createJob:
            let job = makeJob(request)
            jobs.append(job)
            return answer(request, job: job.id, uri: uri)

        case .sendDocument:
            guard let index = jobIndex(request), jobs[index].state == .held else {
                return IPPMessage(status: .notPossible, answering: request)
            }
            guard formatAccepted(request), (try? RasterDocument(document)) != nil else {
                finish(index, state: .aborted, message: "The document is not a raster this printer understands.")
                return IPPMessage(status: .documentFormatNotSupported, answering: request)
            }
            jobs[index].document = document
            jobs[index].size = document.count
            jobs[index].state = .pending
            startNext()
            return answer(request, job: jobs[index].id, uri: uri)

        case .closeJob:
            guard jobIndex(request) != nil else { return IPPMessage(status: .notFound, answering: request) }
            return IPPMessage(status: .ok, answering: request)

        case .cancelJob:
            guard let index = jobIndex(request) else { return IPPMessage(status: .notFound, answering: request) }
            guard !jobs[index].state.isFinal else { return IPPMessage(status: .notPossible, answering: request) }
            cancel(index)
            return IPPMessage(status: .ok, answering: request)

        case .cancelMyJobs:
            for index in jobs.indices where !jobs[index].state.isFinal {
                cancel(index)
            }
            return IPPMessage(status: .ok, answering: request)

        case .getJobAttributes:
            guard let index = jobIndex(request) else { return IPPMessage(status: .notFound, answering: request) }
            if jobs[index].state == .processing { refreshStatus() }
            return answer(request, job: jobs[index].id, uri: uri)

        case .getJobs:
            let completed = request.value("which-jobs")?.string == "completed"
            let limit = request.value("limit")?.int ?? .max
            var response = IPPMessage(status: .ok, answering: request)
            for job in jobs.filter({ $0.state.isFinal == completed }).prefix(limit) {
                response.groups.append((.job, attributes(of: job, uri: uri)))
            }
            return response

        case .identifyPrinter:
            return IPPMessage(status: .operationNotSupported, answering: request)
        }
    }

    private func formatAccepted(_ request: IPPMessage) -> Bool {
        guard let format = request.value("document-format")?.string else { return true }
        return PrinterDescription.formats.contains(format)
    }

    private func makeJob(_ request: IPPMessage) -> Job {
        defer { nextJob += 1 }
        return Job(
            id: nextJob,
            name: request.value("job-name")?.string ?? request.value("document-name")?.string ?? "Untitled",
            user: request.value("requesting-user-name")?.string ?? "",
            ticket: PrintTicket(request.attributes(in: .job))
        )
    }

    private func jobIndex(_ request: IPPMessage) -> Int? {
        var id = request.value("job-id")?.int
        if id == nil, let uri = request.value("job-uri")?.string {
            id = Int(uri.split(separator: "/").last ?? "")
        }
        return jobs.firstIndex { $0.id == id }
    }

    private func answer(_ request: IPPMessage, job id: Int, uri: String) -> IPPMessage {
        var response = IPPMessage(status: .ok, answering: request)
        if let job = jobs.first(where: { $0.id == id }) {
            response.groups.append((.job, attributes(of: job, uri: uri)))
        }
        return response
    }

    private func attributes(of job: Job, uri: String) -> [IPPAttribute] {
        func upTime(_ date: Date?) -> IPPValue {
            date.map { .integer(Int($0.timeIntervalSince(started)) + 1) } ?? .noValue
        }
        func time(_ date: Date?) -> IPPValue {
            date.map { .dateTime($0) } ?? .noValue
        }
        let reason: String
        switch job.state {
        case .pending: reason = "none"
        case .held: reason = "job-incoming"
        case .processing: reason = status.paperOut ? "printer-stopped" : "job-printing"
        case .canceled: reason = "job-canceled-by-user"
        case .aborted: reason = "aborted-by-system"
        case .completed: reason = "job-completed-successfully"
        }
        return [
            IPPAttribute("job-id", .integer(job.id)),
            IPPAttribute("job-uri", .uri("\(uri)/\(job.id)")),
            IPPAttribute("job-uuid", .uri("urn:uuid:\(device.uuid(for: "job-\(job.id)-\(job.created.timeIntervalSince1970)"))")),
            IPPAttribute("job-printer-uri", .uri(uri)),
            IPPAttribute("job-name", .name(job.name)),
            IPPAttribute("job-originating-user-name", .name(job.user)),
            IPPAttribute("job-state", .enumeration(job.state.rawValue)),
            .keywords("job-state-reasons", [reason]),
            IPPAttribute("job-state-message", .text(job.message)),
            IPPAttribute("job-printer-up-time", .integer(Int(Date().timeIntervalSince(started)) + 1)),
            IPPAttribute("job-k-octets", .integer((job.size + 1023) / 1024)),
            IPPAttribute("job-impressions-completed", .integer(job.sides)),
            IPPAttribute("time-at-creation", upTime(job.created)),
            IPPAttribute("time-at-processing", upTime(job.processing)),
            IPPAttribute("time-at-completed", upTime(job.completed)),
            IPPAttribute("date-time-at-creation", time(job.created)),
            IPPAttribute("date-time-at-processing", time(job.processing)),
            IPPAttribute("date-time-at-completed", time(job.completed)),
        ]
    }

    // MARK: Printing

    private func cancel(_ index: Int) {
        if jobs[index].state == .processing {
            jobs[index].cancel.raise()
            Task { await transport.cancel() }
        } else {
            finish(index, state: .canceled, message: "")
        }
    }

    private func finish(_ index: Int, state: JobState, message: String) {
        jobs[index].state = state
        jobs[index].message = message
        jobs[index].completed = Date()
        jobs[index].document = nil
        // Clients ask about finished jobs for a while; keep a short history.
        let finished = jobs.filter(\.state.isFinal)
        if finished.count > 20, let oldest = finished.first {
            jobs.removeAll { $0.id == oldest.id }
        }
    }

    private func startNext() {
        guard !printing, let index = jobs.firstIndex(where: { $0.state == .pending }), let document = jobs[index].document else {
            return
        }
        printing = true
        if transport.dryRun { lastDocument = document }
        jobs[index].state = .processing
        jobs[index].processing = Date()
        let job = jobs[index]
        Log.info("job \(job.id) \"\(job.name)\": \(document.count) bytes, \(job.ticket.sides.rawValue), quality \(job.ticket.quality), \(job.ticket.mediaType)")

        Task {
            let result = await Self.print(document, job: job, transport: transport) { sides in
                Task { await self.progress(job.id, sides: sides) }
            }
            completed(job.id, result: result)
        }
    }

    private func progress(_ id: Int, sides: Int) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].sides = sides
    }

    private func completed(_ id: Int, result: Result<Int, Error>) {
        printing = false
        if let index = jobs.firstIndex(where: { $0.id == id }) {
            switch result {
            case .success(let sides):
                jobs[index].sides = sides
                let cancelled = jobs[index].cancel.isRaised
                finish(index, state: cancelled ? .canceled : .completed, message: "")
                Log.info("job \(id) \(cancelled ? "cancelled" : "printed"): \(sides) sides")
            case .failure(let error):
                let cancelled = jobs[index].cancel.isRaised
                finish(index, state: cancelled ? .canceled : .aborted, message: cancelled ? "" : "\(error)")
                if cancelled { Log.info("job \(id) cancelled") } else { Log.error("job \(id) failed: \(error)") }
            }
        }
        statusRead = .distantPast
        startNext()
    }

    /// Renders on a thread of its own, since the engine blocks, and feeds the transport.
    private nonisolated static func print(
        _ document: Data,
        job: Job,
        transport: PrinterTransport,
        progress: @escaping @Sendable (Int) -> Void
    ) async -> Result<Int, Error> {
        do {
            try await transport.begin(title: job.name)
            let sides = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
                let thread = Thread {
                    let cancel = job.cancel
                    do {
                        let sides = try PrintRenderer.render(
                            document: document,
                            ticket: job.ticket,
                            cancelled: { cancel.isRaised },
                            pagePrinted: progress
                        ) { block in
                            let done = DispatchSemaphore(value: 0)
                            let failed = Signal()
                            Task {
                                do { try await transport.send(block) } catch { failed.raise() }
                                done.signal()
                            }
                            done.wait()
                            return !failed.isRaised
                        }
                        continuation.resume(returning: sides)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                thread.stackSize = 8 << 20
                thread.start()
            }
            try await transport.end()
            Log.info("job \(job.id): \(await transport.sent) bytes sent to the printer")
            return .success(sides)
        } catch {
            await transport.abort()
            return .failure(error)
        }
    }

    // MARK: Printer state

    /// Ink levels and state change slowly; ask the device at most every few seconds.
    private func refreshStatus() {
        guard !readingStatus, Date().timeIntervalSince(statusRead) > 10 else { return }
        Task { await readStatus() }
    }

    private func readStatus() async {
        guard !readingStatus else { return }
        readingStatus = true
        defer { readingStatus = false }
        if identity.isEmpty {
            identity = (try? await BJNPSession(host: device.host, device: .printer, attempts: 1).identity()) ?? ""
        }
        if let document = try? await BJNPSession(host: device.host, device: .printer, attempts: 1).status() {
            status = PrinterStatus(document: document)
        }
        statusRead = Date()
    }

    /// Ink levels, read afresh unless just read.
    func inks() async -> [PrinterStatus.Ink] {
        if Date().timeIntervalSince(statusRead) > 10 { await readStatus() }
        return status.inks
    }
}
