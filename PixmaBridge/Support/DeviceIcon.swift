import AppKit

/// The picture macOS shows for the device in Printers & Scanners.
nonisolated enum DeviceIcon {
    static let png: Data = {
        let size = 512
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: size,
            pixelsHigh: size,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return Data() }

        let configuration = NSImage.SymbolConfiguration(pointSize: 300, weight: .regular)
            .applying(.init(paletteColors: [.darkGray]))
        guard let symbol = NSImage(systemSymbolName: "printer.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return Data() }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let scale = min(400 / symbol.size.width, 400 / symbol.size.height)
        let drawn = NSSize(width: symbol.size.width * scale, height: symbol.size.height * scale)
        symbol.draw(in: NSRect(
            x: (Double(size) - drawn.width) / 2,
            y: (Double(size) - drawn.height) / 2,
            width: drawn.width,
            height: drawn.height
        ))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:]) ?? Data()
    }()
}
