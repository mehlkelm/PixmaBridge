import CryptoKit
import Foundation
import Network

/// What we know about the Canon device behind the bridge.
nonisolated struct DeviceInfo: Sendable, Equatable {
    var host: String
    var model: String

    var adminURL: String { "http://\(host)/" }

    /// Stable identifier for the bridged services, derived from the device address.
    func uuid(for service: String) -> String {
        var bytes = Array(SHA256.hash(data: Data("\(service)@\(host)".utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0f | 0x50
        bytes[8] = bytes[8] & 0x3f | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let cuts = [0, 8, 12, 16, 20, 32]
        return (0..<5).map { index in
            String(hex[hex.index(hex.startIndex, offsetBy: cuts[index])..<hex.index(hex.startIndex, offsetBy: cuts[index + 1])])
        }.joined(separator: "-")
    }

    /// Asks the device at `host` who it is.
    static func query(host: String) async throws -> DeviceInfo {
        let identity = try await BJNPSession(host: host, device: .scanner).identity()
        return DeviceInfo(host: host, model: model(fromIdentity: identity))
    }

    /// `MFG:Canon;...;MDL:MX880 series;...` -> `Canon MX880 series`
    static func model(fromIdentity identity: String) -> String {
        var fields: [String: String] = [:]
        for field in identity.split(separator: ";") {
            let pair = field.split(separator: ":", maxSplits: 1)
            if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
        }
        return [fields["MFG"], fields["MDL"]].compactMap { $0 }.joined(separator: " ")
    }
}

/// Runs the services that make the Canon device look driverless to macOS.
actor Bridge {
    let device: DeviceInfo
    private var scanServer: HTTPServer?
    private var printServer: HTTPServer?
    private var printer: IPPService?

    init(device: DeviceInfo) {
        self.device = device
    }

    /// `dryRun` renders print jobs without sending them to the printer.
    func start(localOnly: Bool, dryRun: Bool = false) async throws {
        try await startScanner(localOnly: localOnly)
        try await startPrinter(localOnly: localOnly, dryRun: dryRun)
    }

    /// Ink levels as the printer reports them.
    func inks() async -> [PrinterStatus.Ink] {
        await printer?.inks() ?? []
    }

    private func startPrinter(localOnly: Bool, dryRun: Bool) async throws {
        let uuid = device.uuid(for: "print")
        let service = IPPService(device: device, uuid: uuid, transport: PrinterTransport(host: device.host, dryRun: dryRun))
        await service.prepare()

        var record = NWTXTRecord()
        record["txtvers"] = "1"
        record["qtotal"] = "1"
        record["rp"] = "ipp/print"
        record["ty"] = device.model
        record["product"] = "(\(device.model))"
        record["note"] = ""
        record["adminurl"] = device.adminURL
        record["pdl"] = PrinterDescription.formats.dropLast().joined(separator: ",")
        record["URF"] = PrinterDescription.urf.joined(separator: ",")
        record["UUID"] = uuid
        record["Color"] = "T"
        record["Duplex"] = "T"
        record["kind"] = "document,envelope,photo"
        record["PaperMax"] = "legal-A4"
        record["priority"] = "50"

        // The _universal subtype is what marks a printer as AirPrint.
        let server = try HTTPServer(
            service: NWListener.Service(name: device.model, type: "_ipp._tcp,_universal", txtRecord: record),
            localOnly: localOnly
        ) { request in
            await service.handle(request)
        }
        try await server.start()
        printServer = server
        printer = service
        Log.info("printer \(device.model) available on port \(server.port)\(dryRun ? " (dry run)" : "")")
    }

    private func startScanner(localOnly: Bool) async throws {
        let scanner = PixmaScanner(host: device.host)
        let uuid = device.uuid(for: "scan")
        let escl = ESCLService(scanner: scanner, model: device.model, uuid: uuid, adminURL: device.adminURL)

        var record = NWTXTRecord()
        record["txtvers"] = "1"
        record["vers"] = ESCLDocuments.version
        record["ty"] = device.model
        record["pdl"] = PageFormat.allCases.map(\.rawValue).joined(separator: ",")
        record["uuid"] = uuid
        record["rs"] = "eSCL"
        record["cs"] = "color,grayscale"
        record["is"] = "platen,adf"
        record["duplex"] = "T"
        record["adminurl"] = device.adminURL

        let server = try HTTPServer(
            service: NWListener.Service(name: device.model, type: "_uscan._tcp", txtRecord: record),
            localOnly: localOnly
        ) { request in
            await escl.handle(request)
        }
        try await server.start()
        scanServer = server
        Log.info("scanner \(device.model) available on port \(server.port)")
    }

    func stop() {
        scanServer?.stop()
        scanServer = nil
        printServer?.stop()
        printServer = nil
        printer = nil
    }
}
