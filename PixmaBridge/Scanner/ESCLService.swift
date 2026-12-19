import Foundation

/// Presents the scanner as an eSCL (AirScan) device, which macOS drives without a vendor driver.
actor ESCLService {
    private enum JobState: String {
        case pending = "Pending"
        case processing = "Processing"
        case completed = "Completed"
        case canceled = "Canceled"
        case aborted = "Aborted"

        var reason: String {
            switch self {
            case .pending, .processing: "JobScanning"
            case .completed: "JobCompletedSuccessfully"
            case .canceled: "JobCanceledByUser"
            case .aborted: "AbortedBySystem"
            }
        }

        var isOpen: Bool { self == .pending || self == .processing }
    }

    private struct Job {
        let id: String
        let settings: ESCLScanSettings
        let created = Date()
        var state = JobState.pending
        var pages = 0
        var scan: Task<ScannedPage, Error>?
    }

    private let scanner: PixmaScanner
    private let model: String
    private let uuid: String
    private let adminURL: String

    private var jobs: [String: Job] = [:]
    private var scanning = false
    private var feederLoaded = true

    init(scanner: PixmaScanner, model: String, uuid: String, adminURL: String) {
        self.scanner = scanner
        self.model = model
        self.uuid = uuid
        self.adminURL = adminURL
    }

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        let parts = request.path.split(separator: "?").first?.split(separator: "/").map(String.init) ?? []
        guard parts.first == "eSCL" else { return .status(404) }
        if parts.last != "ScannerStatus" {
            Log.info("eSCL \(request.method) \(request.path)")
        }

        switch (request.method, parts.dropFirst().first, parts.count) {
        case ("GET", "ScannerCapabilities", 2):
            return .xml(ESCLDocuments.capabilities(
                model: model,
                uuid: uuid,
                adminURL: adminURL,
                iconURL: "http://\(request.host)/eSCL/ScannerIcon"
            ))
        case ("GET", "ScannerStatus", 2):
            return .xml(statusDocument())
        case ("GET", "ScannerIcon", 2):
            return .content(DeviceIcon.png, type: "image/png")
        case ("POST", "ScanJobs", 2):
            return await createJob(request)
        case ("GET", "ScanJobs", 4) where parts[3] == "NextDocument":
            return await nextDocument(of: parts[2])
        case ("DELETE", "ScanJobs", 3):
            return await cancelJob(parts[2])
        default:
            return .status(404)
        }
    }

    private func statusDocument() -> String {
        let now = Date()
        let summaries = jobs.values.sorted { $0.created > $1.created }.map {
            ESCLDocuments.JobSummary(
                id: $0.id,
                state: $0.state.rawValue,
                reason: $0.state.reason,
                age: Int(now.timeIntervalSince($0.created)),
                imagesCompleted: $0.pages,
                imagesToTransfer: $0.state.isOpen ? 1 : 0
            )
        }
        return ESCLDocuments.status(scanning: scanning, feederLoaded: feederLoaded, jobs: summaries)
    }

    private func createJob(_ request: HTTPRequest) async -> HTTPResponse {
        guard let settings = ESCLScanSettings(xml: request.body) else { return .status(400) }
        guard !scanning else { return .status(503) }

        // An earlier feeder job that was never read to its end still holds the device.
        for (id, job) in jobs where job.state.isOpen {
            jobs[id]?.state = .canceled
            if job.settings.source.usesFeeder { await scanner.endFeederJob() }
        }
        jobs = jobs.filter { Date().timeIntervalSince($0.value.created) < 600 }

        let job = Job(id: UUID().uuidString.lowercased(), settings: settings)
        jobs[job.id] = job
        feederLoaded = true
        Log.info("scan job \(job.id): \(settings.scanRequest)")
        return HTTPResponse(status: 201, headers: [("Location", "http://\(request.host)/eSCL/ScanJobs/\(job.id)")])
    }

    private func nextDocument(of id: String) async -> HTTPResponse {
        guard let job = jobs[id], job.state.isOpen else { return .status(404) }
        guard !scanning else { return .status(503) }
        // The flatbed holds exactly one page.
        if !job.settings.source.usesFeeder, job.pages > 0 {
            jobs[id]?.state = .completed
            return .status(404)
        }

        scanning = true
        jobs[id]?.state = .processing
        let request = job.settings.scanRequest
        let format = job.settings.format
        let pipe = RowPipe()
        let scanner = scanner
        let scan = Task {
            do {
                let page = try await scanner.scanPage(request) { pipe.write($0) }
                pipe.finish()
                return page
            } catch {
                pipe.finish(error)
                throw error
            }
        }
        jobs[id]?.scan = scan

        // Hold the answer until the device delivers: an empty feeder must become a 404, not a blank page.
        await pipe.firstActivity()
        if let failure = pipe.failure {
            return finish(id, failure: failure)
        }

        return HTTPResponse(
            status: 200,
            headers: [
                ("Content-Type", format.rawValue),
                ("Content-Location", "/eSCL/ScanJobs/\(id)/\(job.pages + 1)"),
            ],
            body: .stream { writer in
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    Thread.detachNewThread {
                        PageEncoder.encode(pipe, request: request, format: format) { data in
                            if !writer.writeBlocking(data) { scan.cancel() }
                        }
                        continuation.resume()
                    }
                }
                await self.finish(id, page: await scan.result)
            }
        )
    }

    private func finish(_ id: String, page: Result<ScannedPage, Error>) {
        scanning = false
        jobs[id]?.scan = nil
        switch page {
        case .success(let page):
            jobs[id]?.pages += 1
            if !page.hasMore { jobs[id]?.state = .completed }
            Log.info("scan job \(id): page \(jobs[id]?.pages ?? 0) done, \(page.rows) rows")
        case .failure(let error):
            if jobs[id]?.state.isOpen == true { jobs[id]?.state = .aborted }
            Log.error("scan job \(id): \(error)")
        }
    }

    private func finish(_ id: String, failure: Error) -> HTTPResponse {
        scanning = false
        jobs[id]?.scan = nil
        Log.error("scan job \(id): \(failure)")
        switch failure {
        case ScanError.noPaper:
            feederLoaded = false
            jobs[id]?.state = (jobs[id]?.pages ?? 0) > 0 ? .completed : .aborted
            return .status(404)
        case ScanError.busy:
            jobs[id]?.state = .aborted
            return .status(503)
        default:
            jobs[id]?.state = .aborted
            return .status(404)
        }
    }

    private func cancelJob(_ id: String) async -> HTTPResponse {
        guard let job = jobs[id] else { return .status(404) }
        if job.state.isOpen {
            jobs[id]?.state = .canceled
            if let scan = job.scan {
                scan.cancel()
            } else if job.settings.source.usesFeeder, job.pages > 0 {
                await scanner.endFeederJob()
            }
        }
        return .status(200)
    }
}
