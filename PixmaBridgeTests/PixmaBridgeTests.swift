import Foundation
import ImageIO
import Testing
@testable import PixmaBridge

struct BJNPTests {
    @Test func headerRoundTrip() throws {
        let header = BJNPHeader(device: .scanner, command: 0x21, sequence: 0x1234, session: 0xbeef, payloadLength: 70000)
        let data = header.encoded()
        #expect(data.count == BJNPHeader.size)
        #expect(data.prefix(4) == Data("BJNP".utf8))
        #expect(BJNPHeader(data) == header)
    }

    @Test func rejectsForeignPackets() {
        #expect(BJNPHeader(Data(repeating: 0, count: 16)) == nil)
        #expect(BJNPHeader(Data("BJNP".utf8)) == nil)
    }

    @Test func scannerCommandParametersSumToZero() {
        let frame = PixmaScanner.frame(0xd820, parameters: [1, 2, 3, 250, 0])
        #expect(frame.count == 16 + 5)
        #expect(frame.dropFirst(16).reduce(0) { $0 &+ $1 } == 0)
    }

    @Test func deinterleavesSubImages() {
        // Three sub-images of two pixels each: A0 A1 B0 B1 C0 C1 -> A0 B0 C0 A1 B1 C1
        let line: [UInt8] = [10, 11, 20, 21, 30, 31]
        var output = [UInt8](repeating: 0, count: 6)
        line.withUnsafeBytes { PixmaScanner.deinterleave($0, into: &output, channels: 1, parts: 3) }
        #expect(output == [10, 20, 30, 11, 21, 31])
    }
}

struct ScanTests {
    @Test func readsScanSettings() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <scan:ScanSettings xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm">
          <pwg:Version>2.63</pwg:Version>
          <pwg:ScanRegions><pwg:ScanRegion>
            <pwg:XOffset>30</pwg:XOffset><pwg:YOffset>60</pwg:YOffset>
            <pwg:Width>1200</pwg:Width><pwg:Height>1800</pwg:Height>
          </pwg:ScanRegion></pwg:ScanRegions>
          <pwg:InputSource>Feeder</pwg:InputSource>
          <scan:Duplex>true</scan:Duplex>
          <scan:ColorMode>Grayscale8</scan:ColorMode>
          <scan:XResolution>150</scan:XResolution><scan:YResolution>150</scan:YResolution>
          <scan:DocumentFormatExt>application/pdf</scan:DocumentFormatExt>
        </scan:ScanSettings>
        """
        let settings = try #require(ESCLScanSettings(xml: Data(xml.utf8)))
        #expect(settings.source == .feederDuplex)
        #expect(settings.colorMode == .gray)
        #expect(settings.dpi == 150)
        #expect(settings.format == .pdf)
        let request = settings.scanRequest
        #expect(request.x == 15)
        #expect(request.y == 30)
        #expect(request.dpi == 150)
    }

    /// The encoder's output has to survive a real decoder.
    @Test(arguments: [1, 3]) func jpegRoundTrip(channels: Int) throws {
        let width = 77, height = 53
        var pixels = [UInt8](repeating: 0, count: width * height * channels)
        for y in 0..<height {
            for x in 0..<width {
                for channel in 0..<channels {
                    // Smooth ramps, different per channel.
                    pixels[(y * width + x) * channels + channel] = UInt8((x * (channel + 1) * 2 + y * 3) % 256 / 2 + 60)
                }
            }
        }

        var encoder = JPEGEncoder(width: width, height: height, channels: channels, dpi: 300, quality: 95)
        var row = 0
        while row < height {
            let rows = min(JPEGEncoder.stripRows, height - row)
            pixels.withUnsafeBytes { bytes in
                let strip = UnsafeRawBufferPointer(rebasing: bytes[row * width * channels..<(row + rows) * width * channels])
                encoder.encode(strip: strip, rows: rows)
            }
            row += rows
        }
        encoder.finish()
        let jpeg = encoder.takeOutput()

        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == width)
        #expect(image.height == height)

        var decoded = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(
            data: &decoded, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var difference = 0
        for index in 0..<width * height {
            for channel in 0..<3 {
                let original = Int(pixels[index * channels + (channels == 3 ? channel : 0)])
                difference += abs(original - Int(decoded[index * 4 + channel]))
            }
        }
        // Colour management shifts values a little; a broken encoder is off by far more.
        #expect(Double(difference) / Double(width * height * 3) < 6)
    }
}

struct PrintTests {
    @Test func ippRoundTrip() throws {
        var message = IPPMessage(code: IPPOperation.printJob.rawValue, requestID: 42)
        message.groups.append((.operation, [
            IPPAttribute("attributes-charset", .charset("utf-8")),
            IPPAttribute("printer-uri", .uri("ipp://localhost/ipp/print")),
            IPPAttribute("job-name", .name("Grüße")),
        ]))
        message.groups.append((.job, [
            IPPAttribute("copies", .integer(3)),
            .keywords("sides", ["two-sided-long-edge"]),
            IPPAttribute("print-quality", .enumeration(5)),
            IPPAttribute("media-col", .collection([
                IPPAttribute("media-size", .collection([
                    IPPAttribute("x-dimension", .integer(21000)),
                    IPPAttribute("y-dimension", .integer(29700)),
                ])),
                IPPAttribute("media-type", .keyword("photographic-glossy")),
                IPPAttribute("media-source", .keyword("rear")),
            ])),
            IPPAttribute("page-ranges", [.range(1, 2), .range(5, 9)]),
        ]))
        let document = Data("RaS2".utf8)
        let parsed = try #require(IPPMessage.parse(message.encoded() + document))

        #expect(parsed.message.code == IPPOperation.printJob.rawValue)
        #expect(parsed.message.requestID == 42)
        #expect(parsed.documentOffset == message.encoded().count)
        #expect(parsed.message.attributes(in: .operation) == message.attributes(in: .operation))
        #expect(parsed.message.attributes(in: .job) == message.attributes(in: .job))

        let ticket = PrintTicket(parsed.message.attributes(in: .job))
        #expect(ticket.copies == 3)
        #expect(ticket.sides == .longEdge)
        #expect(ticket.mediaType == "photographic-glossy")
        #expect(ticket.source == "rear")
        #expect(ticket.resolution == "600x600dpi_photohigh")
    }

    @Test func rejectsTruncatedIPP() {
        let message = IPPMessage(code: 2, requestID: 1).encoded()
        #expect(IPPMessage.parse(message.dropLast()) == nil)
        #expect(IPPMessage.parse(Data([1, 1, 0])) == nil)
    }

    /// Two-pixel-wide pages exercising every code of the run-length scheme.
    private static let lines: [UInt8] = [
        0x01, 0x01, 0x10,              // two lines: a run of two pixels
        0x00, 0xff, 0x20, 0x30,        // one line: two literal pixels
        0x00, 0x00, 0x40, 0x80,        // one line: one pixel, rest blank
    ]
    private static let expected: [UInt8] = [0x10, 0x10, 0x10, 0x10, 0x20, 0x30, 0x40, 0xff]

    @Test func decodesAppleRaster() throws {
        var data = Data("UNIRAST\0".utf8)
        data.appendBE(UInt32(1))
        var header = Data(count: 32)
        header[0] = 8
        header[1] = 0
        data.append(header)
        data.replaceSubrange(12 + 12..<12 + 24, with: [0, 0, 0, 2, 0, 0, 0, 4, 0, 0, 2, 0x58])
        data.append(contentsOf: Self.lines)

        var document = try RasterDocument(data)
        #expect(document.pageCount == 1)
        let page = try #require(try document.nextPage())
        #expect(page.width == 2)
        #expect(page.height == 4)
        #expect(page.dpi == 600)
        #expect(page.channels == 1)
        #expect(page.pixels == Self.expected)
        #expect(try document.nextPage() == nil)
    }

    @Test func decodesPWGRaster() throws {
        var header = Data(count: 1796)
        func put(_ value: UInt32, at offset: Int) {
            var bytes = Data()
            bytes.appendBE(value)
            header.replaceSubrange(offset..<offset + 4, with: bytes)
        }
        put(300, at: 276)
        put(2, at: 372)
        put(4, at: 376)
        put(8, at: 384)
        put(8, at: 388)
        put(18, at: 400)
        var document = try RasterDocument(Data("RaS2".utf8) + header + Data(Self.lines))
        let page = try #require(try document.nextPage())
        #expect(page.dpi == 300)
        #expect(page.pixels == Self.expected)
    }

    @Test func rejectsOtherDocuments() {
        #expect(throws: RasterError.self) { try RasterDocument(Data("%PDF-1.7".utf8)) }
        #expect(throws: RasterError.self) {
            var document = try RasterDocument(Data("UNIRAST\0".utf8) + Data([0, 0, 0, 1, 8, 0]))
            _ = try document.nextPage()
        }
    }

    @Test func matchesPaperSizes() {
        #expect(PrintMedia.matching(width: 2480, height: 3507, dpi: 300)?.pageSize == "A4")
        #expect(PrintMedia.matching(width: 4961, height: 7016, dpi: 600)?.pageSize == "A4")
        #expect(PrintMedia.matching(width: 5100, height: 6600, dpi: 600)?.pageSize == "Letter")
        #expect(PrintMedia.matching(width: 2400, height: 3600, dpi: 600)?.pageSize == "w288h432")
        #expect(PrintMedia.matching(width: 1000, height: 1000, dpi: 600) == nil)
    }

    @Test func readsPrinterStatus() {
        let document = """
        <?xml version="1.0"?><cmd><ivec:contents><ivec:param_set><vcn:ReadData>BST:28;DBS:NO;CIR:PBK=70,M=100,C=40,BK=10,Y=0;DJS:ID;</vcn:ReadData></ivec:param_set></ivec:contents></cmd>
        """
        let status = PrinterStatus(document: document)
        #expect(status.inks.map(\.code) == ["PBK", "BK", "C", "M", "Y"])
        #expect(status.inks.map(\.level) == [70, 10, 40, 100, 0])
        #expect(status.isBusy)
        #expect(status.needsAttention)
        #expect(!status.isPrinting)
        #expect(status.paperOut)
        #expect(PrinterStatus(document: "nonsense") == PrinterStatus.unknown)
    }

    @Test func narrowsRequestedAttributes() {
        let attributes = [
            IPPAttribute("printer-name", .name("P")),
            IPPAttribute("copies-default", .integer(1)),
            IPPAttribute("media-col-database", .noValue),
        ]
        #expect(PrinterDescription.select(attributes, requested: nil).map(\.name) == ["printer-name", "copies-default"])
        #expect(PrinterDescription.select(attributes, requested: ["all", "media-col-database"]).count == 3)
        #expect(PrinterDescription.select(attributes, requested: ["job-template"]).map(\.name) == ["copies-default"])
        #expect(PrinterDescription.select(attributes, requested: ["printer-description"]).map(\.name) == ["printer-name"])
        #expect(PrinterDescription.select(attributes, requested: ["printer-name"]).map(\.name) == ["printer-name"])
    }

    /// The whole print path short of the printer: raster in, Canon command stream out.
    @Test func rendersCommandStream() throws {
        // A blank A6 page at 600 dpi: every line is "blank to the end", repeated.
        let width = 2480, height = 3496
        var data = Data("UNIRAST\0".utf8)
        data.appendBE(UInt32(1))
        var header = Data(count: 32)
        header[0] = 24
        header[1] = 1
        data.append(header)
        var size = Data()
        size.appendBE(UInt32(width))
        size.appendBE(UInt32(height))
        size.appendBE(UInt32(600))
        data.replaceSubrange(12 + 12..<12 + 24, with: size)
        var remaining = height
        while remaining > 0 {
            let lines = min(remaining, 256)
            data.append(contentsOf: [UInt8(lines - 1), 0x80])
            remaining -= lines
        }

        var stream = Data()
        let sides = try PrintRenderer.render(document: data, ticket: PrintTicket(), cancelled: { false }, pagePrinted: { _ in }) { block in
            stream.append(block)
            return true
        }
        #expect(sides == 1)
        #expect(stream.starts(with: Data("<?xml".utf8)))
        #expect(stream.range(of: Data("StartJob".utf8)) != nil)
        #expect(stream.range(of: Data("EndJob".utf8)) != nil)
        #expect(stream.contains(0x0c))
    }
}
