import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Developer entry points: `PixmaBridge --identify --host <name>` and friends.
nonisolated enum CommandLineTool {
    static func run(_ arguments: [String]) async {
        Log.echo = true
        var options: [String: String] = [:]
        var flags: Set<String> = []
        var index = 0
        while index < arguments.count {
            let name = arguments[index]
            if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") {
                options[name] = arguments[index + 1]
                index += 2
            } else {
                flags.insert(name)
                index += 1
            }
        }

        do {
            // --image-capture [name]: list scanners as macOS sees them; with --dpi, scan through one.
            if flags.contains("--image-capture") || options["--image-capture"] != nil {
                let probe = await ImageCaptureProbe(
                    namePart: options["--image-capture"] ?? "",
                    dpi: Int(options["--dpi"] ?? "") ?? 150,
                    useFeeder: options["--source"] == "feeder",
                    scan: options["--image-capture"] != nil
                )
                await probe.run(timeout: Double(options["--timeout"] ?? "") ?? 8)
                exit(0)
            }
            if flags.contains("--print-options") {
                for (name, option) in PrintEngine.options.sorted(by: { $0.key < $1.key }) {
                    print("\(name) [\(option.defaultChoice)]: \(option.choices.joined(separator: " "))")
                }
                for size in ["A4", "Letter"] {
                    if let g = PrintEngine.geometry(pageSize: size) {
                        print("\(size): \(g.width)x\(g.height) pt, printable \(g.left),\(g.top) - \(g.right),\(g.bottom)")
                    }
                }
                exit(0)
            }
            guard let host = options["--host"] else {
                throw ScanError.device("--host is required")
            }
            if flags.contains("--identify") {
                print("printer:", try await BJNPSession(host: host, device: .printer).identity())
                print("status: ", try await BJNPSession(host: host, device: .printer).status())
                print("scanner:", try await BJNPSession(host: host, device: .scanner).identity())
            }
            if flags.contains("--print-open") {
                // Announces a print job and opens the data channel, then closes it again; prints nothing.
                let session = BJNPSession(host: host, device: .printer)
                try await session.open(jobTitle: "Connection check")
                print("data channel open")
                await session.close()
            }
            if let name = options["--scan"] {
                try await scan(host: host, name: name, options: options, flags: flags)
            }
            if flags.contains("--feeder") {
                print("feeder loaded:", try await PixmaScanner(host: host).feederLoaded())
            }
            if flags.contains("--serve") {
                let bridge = Bridge(device: try await DeviceInfo.query(host: host))
                try await bridge.start(localOnly: !flags.contains("--share"), dryRun: flags.contains("--dry-run"))
                while true { try await Task.sleep(for: .seconds(3600)) }
            }
            exit(0)
        } catch {
            Log.error("\(error)")
            exit(1)
        }
    }

    private static func scan(host: String, name: String, options: [String: String], flags: Set<String>) async throws {
        let source = ScanSource(rawValue: options["--source"] ?? "flatbed") ?? .flatbed
        var request = ScanRequest(
            source: source,
            colorMode: flags.contains("--gray") ? .gray : .color,
            dpi: Int(options["--dpi"] ?? "") ?? 150
        )
        // --region x,y,width,height in millimetres
        if let region = options["--region"]?.split(separator: ",").compactMap({ Double($0) }), region.count == 4 {
            let pixels = region.map { Int($0 / 25.4 * Double(request.dpi)) }
            (request.x, request.y, request.width, request.height) = (pixels[0], pixels[1], pixels[2], pixels[3])
        }
        request = request.normalized()

        let scanner = PixmaScanner(host: host)
        var pageNumber = 1
        while true {
            let collector = RowCollector()
            let started = Date()
            let page = try await scanner.scanPage(request) { collector.append($0) }
            let png = try encode(collector.data, request: request, rows: page.rows)
            // The sandbox keeps us out of the caller's folders, so "-" hands the image over on stdout.
            let target: String
            if name == "-" {
                FileHandle.standardOutput.write(png)
                target = "stdout"
            } else {
                let url = FileManager.default.temporaryDirectory.appending(path: "\(name)-\(pageNumber).png")
                try png.write(to: url)
                target = url.path
            }
            Log.info("page \(pageNumber): \(request.width)x\(page.rows) px in \(String(format: "%.1f", Date().timeIntervalSince(started))) s -> \(target)")
            guard page.hasMore else { break }
            pageNumber += 1
        }
    }

    private static func encode(_ pixels: Data, request: ScanRequest, rows: Int) throws -> Data {
        let color = request.colorMode == .color
        guard rows > 0,
              let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(
                  width: request.width,
                  height: rows,
                  bitsPerComponent: 8,
                  bitsPerPixel: 8 * request.colorMode.channels,
                  bytesPerRow: request.bytesPerRow,
                  space: color ? CGColorSpace(name: CGColorSpace.sRGB)! : CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ),
              let output = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else {
            throw ScanError.device("no image data")
        }
        let properties = [kCGImagePropertyDPIWidth: request.dpi, kCGImagePropertyDPIHeight: request.dpi] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else {
            throw ScanError.device("could not encode the image")
        }
        return output as Data
    }
}

nonisolated final class RowCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func append(_ rows: Data) {
        lock.withLock { storage.append(rows) }
    }

    var data: Data {
        lock.withLock { storage }
    }
}
