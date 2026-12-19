import Foundation

nonisolated enum RasterError: Error, CustomStringConvertible {
    case unknownFormat
    case truncated
    case unsupported(String)

    var description: String {
        switch self {
        case .unknownFormat: "the document is neither Apple Raster nor PWG Raster"
        case .truncated: "the document ends early"
        case .unsupported(let what): "unsupported raster: \(what)"
        }
    }
}

/// One decoded page: gray (255 = white) or sRGB, eight bits per channel, top row first.
nonisolated struct RasterPage: Sendable {
    var width: Int
    var height: Int
    var dpi: Int
    var channels: Int
    var pixels: [UInt8]

    var bytesPerRow: Int { width * channels }
}

/// Reads the page rasters a driverless client sends: Apple Raster (`image/urf`) and
/// PWG Raster (`image/pwg-raster`). Both use the same run-length scheme.
nonisolated struct RasterDocument {
    private enum Format {
        case apple
        case pwg
    }

    private let data: Data
    private let format: Format
    private var offset: Int
    /// Pages announced by the header; PWG files do not say.
    let pageCount: Int?

    init(_ data: Data) throws {
        self.data = data
        if data.starts(with: Data("UNIRAST\0".utf8)) {
            guard data.count >= 12 else { throw RasterError.truncated }
            format = .apple
            pageCount = Int(data.beUInt32(at: 8))
            offset = 12
        } else if data.starts(with: Data("RaS2".utf8)) {
            format = .pwg
            pageCount = nil
            offset = 4
        } else {
            throw RasterError.unknownFormat
        }
    }

    /// Decodes the next page, or returns nil at the end of the document.
    mutating func nextPage() throws -> RasterPage? {
        guard offset < data.count else { return nil }
        let headerSize = format == .apple ? 32 : 1796
        guard offset + headerSize <= data.count else { throw RasterError.truncated }
        let header = data.subdata(in: data.startIndex + offset..<data.startIndex + offset + headerSize)
        offset += headerSize

        let width, height, dpi, bitsPerPixel: Int
        var blackIsHigh = false
        switch format {
        case .apple:
            bitsPerPixel = Int(header[0])
            width = Int(header.beUInt32(at: 12))
            height = Int(header.beUInt32(at: 16))
            dpi = Int(header.beUInt32(at: 20))
            guard [0, 1, 4, 5].contains(header[1]) else {
                throw RasterError.unsupported("colour space \(header[1])")
            }
        case .pwg:
            dpi = Int(header.beUInt32(at: 276))
            width = Int(header.beUInt32(at: 372))
            height = Int(header.beUInt32(at: 376))
            bitsPerPixel = Int(header.beUInt32(at: 388))
            let colorSpace = header.beUInt32(at: 400)
            guard [0, 1, 3, 18, 19].contains(colorSpace), header.beUInt32(at: 384) == 8 else {
                throw RasterError.unsupported("colour space \(colorSpace), \(header.beUInt32(at: 384)) bits")
            }
            blackIsHigh = colorSpace == 3
        }
        guard bitsPerPixel == 8 || bitsPerPixel == 24, width > 0, height > 0, width < 40000, height < 60000 else {
            throw RasterError.unsupported("\(width)x\(height), \(bitsPerPixel) bits per pixel")
        }

        let channels = bitsPerPixel / 8
        let bytesPerRow = width * channels
        var pixels = [UInt8](repeating: blackIsHigh ? 0 : 0xff, count: bytesPerRow * height)
        var position = offset

        try data.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            try pixels.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
                var row = 0
                while row < height {
                    guard position < source.count else { throw RasterError.truncated }
                    let repeats = Int(source[position]) + 1
                    position += 1
                    let line = target.baseAddress! + row * bytesPerRow

                    var x = 0
                    while x < width {
                        guard position < source.count else { throw RasterError.truncated }
                        let code = Int(source[position])
                        position += 1
                        if code == 0x80 {
                            // Rest of the line is blank; the buffer already is.
                            break
                        } else if code < 0x80 {
                            let count = min(code + 1, width - x)
                            guard position + channels <= source.count else { throw RasterError.truncated }
                            for index in 0..<count {
                                (line + (x + index) * channels).copyMemory(from: source.baseAddress! + position, byteCount: channels)
                            }
                            position += channels
                            x += count
                        } else {
                            let literal = 257 - code
                            let count = min(literal, width - x)
                            guard position + literal * channels <= source.count else { throw RasterError.truncated }
                            (line + x * channels).copyMemory(from: source.baseAddress! + position, byteCount: count * channels)
                            position += literal * channels
                            x += count
                        }
                    }
                    for copy in 1..<max(min(repeats, height - row), 1) {
                        (line + copy * bytesPerRow).copyMemory(from: line, byteCount: bytesPerRow)
                    }
                    row += repeats
                }
            }
        }
        offset = position

        if blackIsHigh {
            for index in pixels.indices { pixels[index] = 255 - pixels[index] }
        }
        return RasterPage(width: width, height: height, dpi: dpi, channels: channels, pixels: pixels)
    }
}
