import Foundation

/// Baseline JPEG encoder that works strip by strip, so a page can be sent while the
/// scanner is still moving. ImageIO only delivers once it has the whole image.
nonisolated struct JPEGEncoder {
    let width: Int
    let height: Int
    let channels: Int

    /// Rows per strip handed to `encode(strip:)`.
    static let stripRows = 8

    private var output = [UInt8]()
    private var bitBuffer: UInt32 = 0
    private var bitCount = 0
    private var predictions = [Int](repeating: 0, count: 3)
    private let divisors: [[Float]]
    private let tables: Tables

    init(width: Int, height: Int, channels: Int, dpi: Int, quality: Int = 90) {
        self.width = width
        self.height = height
        self.channels = channels
        tables = Tables.standard

        let luminance = Self.scaled(Self.luminanceQuantization, quality: quality)
        let chrominance = Self.scaled(Self.chrominanceQuantization, quality: quality)
        divisors = [luminance, chrominance].map { table in
            (0..<64).map { index in
                Float(table[index]) * Self.aanScale[index / 8] * Self.aanScale[index % 8] * 8
            }
        }
        writeHeader(dpi: dpi, quantization: [luminance, chrominance])
    }

    /// Encodes up to eight rows of `width * channels` bytes; a short final strip is padded.
    mutating func encode(strip: UnsafeRawBufferPointer, rows: Int) {
        let components = channels == 3 ? 3 : 1
        var block = [Float](repeating: 0, count: 64 * 3)
        var quantized = [Int](repeating: 0, count: 64)
        let bytesPerRow = width * channels

        block.withUnsafeMutableBufferPointer { block in
            quantized.withUnsafeMutableBufferPointer { quantized in
                var blockX = 0
                while blockX < width {
                    // Load one 8x8 block per component, level shifted; edges repeat the last pixel.
                    for y in 0..<8 {
                        let row = strip.baseAddress! + min(y, rows - 1) * bytesPerRow
                        for x in 0..<8 {
                            let pixel = row + min(blockX + x, width - 1) * channels
                            let index = y * 8 + x
                            if components == 3 {
                                let r = Float(pixel.load(as: UInt8.self))
                                let g = Float(pixel.load(fromByteOffset: 1, as: UInt8.self))
                                let b = Float(pixel.load(fromByteOffset: 2, as: UInt8.self))
                                block[index] = 0.299 * r + 0.587 * g + 0.114 * b - 128
                                block[64 + index] = -0.168736 * r - 0.331264 * g + 0.5 * b
                                block[128 + index] = 0.5 * r - 0.418688 * g - 0.081312 * b
                            } else {
                                block[index] = Float(pixel.load(as: UInt8.self)) - 128
                            }
                        }
                    }
                    for component in 0..<components {
                        let data = UnsafeMutableBufferPointer(rebasing: block[component * 64..<(component + 1) * 64])
                        Self.forwardDCT(data)
                        let table = component == 0 ? 0 : 1
                        divisors[table].withUnsafeBufferPointer { divisor in
                            for index in 0..<64 {
                                quantized[index] = Int((data[Self.zigzag[index]] / divisor[Self.zigzag[index]]).rounded())
                            }
                        }
                        writeBlock(quantized, component: component, table: table)
                    }
                    blockX += 8
                }
            }
        }
    }

    /// Hands over what has been encoded so far.
    mutating func takeOutput() -> Data {
        defer { output.removeAll(keepingCapacity: true) }
        return Data(output)
    }

    mutating func finish() {
        // Fill the last byte with one bits.
        if bitCount > 0 { writeBits(0x7f, count: 8 - bitCount) }
        output += [0xff, 0xd9]
    }

    // MARK: Entropy coding

    private mutating func writeBlock(_ coefficients: UnsafeMutableBufferPointer<Int>, component: Int, table: Int) {
        let difference = coefficients[0] - predictions[component]
        predictions[component] = coefficients[0]
        let size = Self.bitLength(difference)
        writeCode(tables.dc[table], symbol: size)
        if size > 0 { writeBits(UInt32(truncatingIfNeeded: difference < 0 ? difference - 1 : difference), count: size) }

        var run = 0
        for index in 1..<64 {
            let value = coefficients[index]
            if value == 0 {
                run += 1
                continue
            }
            while run > 15 {
                writeCode(tables.ac[table], symbol: 0xf0)
                run -= 16
            }
            let size = Self.bitLength(value)
            writeCode(tables.ac[table], symbol: run << 4 | size)
            writeBits(UInt32(truncatingIfNeeded: value < 0 ? value - 1 : value), count: size)
            run = 0
        }
        if run > 0 { writeCode(tables.ac[table], symbol: 0x00) }
    }

    private static func bitLength(_ value: Int) -> Int {
        Int.bitWidth - abs(value).leadingZeroBitCount
    }

    private mutating func writeCode(_ table: HuffmanTable, symbol: Int) {
        writeBits(UInt32(table.codes[symbol]), count: Int(table.lengths[symbol]))
    }

    private mutating func writeBits(_ bits: UInt32, count: Int) {
        guard count > 0 else { return }
        bitBuffer = bitBuffer << UInt32(count) | bits & (1 << UInt32(count) - 1)
        bitCount += count
        while bitCount >= 8 {
            let byte = UInt8(truncatingIfNeeded: bitBuffer >> UInt32(bitCount - 8))
            output.append(byte)
            if byte == 0xff { output.append(0) }
            bitCount -= 8
        }
    }

    // MARK: File structure

    private mutating func writeHeader(dpi: Int, quantization: [[Int]]) {
        let color = channels == 3
        output += [0xff, 0xd8]
        segment(0xe0, [0x4a, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x01] + be(dpi) + be(dpi) + [0, 0])
        for (index, table) in quantization.prefix(color ? 2 : 1).enumerated() {
            segment(0xdb, [UInt8(index)] + Self.zigzag.map { UInt8(table[$0]) })
        }
        var frame: [UInt8] = [8] + be(height) + be(width) + [UInt8(color ? 3 : 1)]
        for component in 0..<(color ? 3 : 1) {
            frame += [UInt8(component + 1), 0x11, component == 0 ? 0 : 1]
        }
        segment(0xc0, frame)
        for index in 0..<(color ? 2 : 1) {
            segment(0xc4, [UInt8(index)] + tables.dc[index].definition)
            segment(0xc4, [UInt8(0x10 | index)] + tables.ac[index].definition)
        }
        var scan: [UInt8] = [UInt8(color ? 3 : 1)]
        for component in 0..<(color ? 3 : 1) {
            scan += [UInt8(component + 1), component == 0 ? 0x00 : 0x11]
        }
        segment(0xda, scan + [0, 63, 0])
    }

    private mutating func segment(_ marker: UInt8, _ payload: [UInt8]) {
        output += [0xff, marker] + be(payload.count + 2) + payload
    }

    private func be(_ value: Int) -> [UInt8] {
        [UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]
    }

    // MARK: Transform

    /// Arai, Agui and Nakajima's scaled DCT; the scale factors are folded into the divisors.
    private static func forwardDCT(_ data: UnsafeMutableBufferPointer<Float>) {
        for pass in 0..<2 {
            let step = pass == 0 ? 1 : 8
            let stride = pass == 0 ? 8 : 1
            for line in 0..<8 {
                let base = line * stride
                let d0 = data[base], d1 = data[base + step], d2 = data[base + 2 * step], d3 = data[base + 3 * step]
                let d4 = data[base + 4 * step], d5 = data[base + 5 * step], d6 = data[base + 6 * step], d7 = data[base + 7 * step]

                let s0 = d0 + d7, s7 = d0 - d7
                let s1 = d1 + d6, s6 = d1 - d6
                let s2 = d2 + d5, s5 = d2 - d5
                let s3 = d3 + d4, s4 = d3 - d4

                let e0 = s0 + s3, e3 = s0 - s3
                let e1 = s1 + s2, e2 = s1 - s2
                data[base] = e0 + e1
                data[base + 4 * step] = e0 - e1
                let z1 = (e2 + e3) * 0.707106781
                data[base + 2 * step] = e3 + z1
                data[base + 6 * step] = e3 - z1

                let o0 = s4 + s5, o1 = s5 + s6, o2 = s6 + s7
                let z5 = (o0 - o2) * 0.382683433
                let z2 = 0.541196100 * o0 + z5
                let z4 = 1.306562965 * o2 + z5
                let z3 = o1 * 0.707106781
                let z11 = s7 + z3, z13 = s7 - z3
                data[base + 5 * step] = z13 + z2
                data[base + 3 * step] = z13 - z2
                data[base + step] = z11 + z4
                data[base + 7 * step] = z11 - z4
            }
        }
    }

    private static let aanScale: [Float] = [
        1.0, 1.387039845, 1.306562965, 1.175875602, 1.0, 0.785694958, 0.541196100, 0.275899379,
    ]

    private static let zigzag = [
        0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5,
        12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
        35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
        58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
    ]

    private static let luminanceQuantization = [
        16, 11, 10, 16, 24, 40, 51, 61,
        12, 12, 14, 19, 26, 58, 60, 55,
        14, 13, 16, 24, 40, 57, 69, 56,
        14, 17, 22, 29, 51, 87, 80, 62,
        18, 22, 37, 56, 68, 109, 103, 77,
        24, 35, 55, 64, 81, 104, 113, 92,
        49, 64, 78, 87, 103, 121, 120, 101,
        72, 92, 95, 98, 112, 100, 103, 99,
    ]

    private static let chrominanceQuantization = [
        17, 18, 24, 47, 99, 99, 99, 99,
        18, 21, 26, 66, 99, 99, 99, 99,
        24, 26, 56, 99, 99, 99, 99, 99,
        47, 66, 99, 99, 99, 99, 99, 99,
        99, 99, 99, 99, 99, 99, 99, 99,
        99, 99, 99, 99, 99, 99, 99, 99,
        99, 99, 99, 99, 99, 99, 99, 99,
        99, 99, 99, 99, 99, 99, 99, 99,
    ]

    private static func scaled(_ table: [Int], quality: Int) -> [Int] {
        let quality = min(max(quality, 1), 100)
        let scale = quality < 50 ? 5000 / quality : 200 - 2 * quality
        return table.map { min(max(($0 * scale + 50) / 100, 1), 255) }
    }
}

nonisolated struct HuffmanTable {
    /// Sixteen code counts followed by the symbols, as stored in a DHT segment.
    let definition: [UInt8]
    let codes: [UInt16]
    let lengths: [UInt8]

    init(counts: [UInt8], symbols: [UInt8]) {
        definition = counts + symbols
        var codes = [UInt16](repeating: 0, count: 256)
        var lengths = [UInt8](repeating: 0, count: 256)
        var code: UInt16 = 0
        var next = 0
        for length in 1...16 {
            for _ in 0..<Int(counts[length - 1]) {
                codes[Int(symbols[next])] = code
                lengths[Int(symbols[next])] = UInt8(length)
                code += 1
                next += 1
            }
            code <<= 1
        }
        self.codes = codes
        self.lengths = lengths
    }

    /// Every symbol the encoder can emit has a code.
    var isComplete: Bool {
        let needed = definition.count - 16 > 12
            ? [0x00, 0xf0] + (0...15).flatMap { run in (1...10).map { run << 4 | $0 } }
            : Array(0...11)
        return needed.allSatisfy { lengths[$0] > 0 }
    }
}

/// The typical Huffman tables of the JPEG standard (ITU T.81, Annex K.3).
private nonisolated struct Tables {
    let dc: [HuffmanTable]
    let ac: [HuffmanTable]

    static let standard: Tables = {
        let dcLuminance = HuffmanTable(
            counts: [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0],
            symbols: Array(0...11)
        )
        let dcChrominance = HuffmanTable(
            counts: [0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0],
            symbols: Array(0...11)
        )
        let acLuminance = HuffmanTable(
            counts: [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d],
            symbols: [
                0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
                0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
                0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
                0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
                0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
                0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
                0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
                0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
                0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
                0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
                0xf9, 0xfa,
            ]
        )
        let acChrominance = HuffmanTable(
            counts: [0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77],
            symbols: [
                0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
                0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0,
                0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
                0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
                0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
                0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
                0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5,
                0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
                0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
                0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
                0xf9, 0xfa,
            ]
        )
        // A table with a gap would corrupt the image; fall back to the luminance pair, which
        // any component may use.
        let chrominanceUsable = dcChrominance.isComplete && acChrominance.isComplete
        return Tables(
            dc: [dcLuminance, chrominanceUsable ? dcChrominance : dcLuminance],
            ac: [acLuminance, chrominanceUsable ? acChrominance : acLuminance]
        )
    }()
}
