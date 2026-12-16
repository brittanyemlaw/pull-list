import AppKit

/// The web view's logo: a simplified version of Icon/draw-icon.swift (same gradient, cards, dots and pills; no shadows, subtitles or accent bar).
enum WebLogo {
    static func svg(rounded: Bool = true) -> String {
        let rows: [(dot: String, pill: String, card: String)] = [
            ("#ffc428", "#34d36e", "1"),
            ("#ff6878", "#ffa032", ".94"),
            ("#5ac8fa", "#b4acdc", ".94"),
        ]
        let cards = rows.enumerated().map { index, row in
            let y = 12.5 + Double(index) * 14
            return """
            <rect x="9" y="\(y)" width="46" height="11" rx="3" fill="#fff" fill-opacity="\(row.card)"/>\
            <circle cx="15.5" cy="\(y + 5.5)" r="3" fill="\(row.dot)"/>\
            <rect x="21" y="\(y + 4.5)" width="14" height="2" rx="1" fill="#28244a" fill-opacity=".85"/>\
            <rect x="40" y="\(y + 3.5)" width="11" height="4" rx="2" fill="\(row.pill)"/>
            """
        }.joined()
        return """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64" width="64" height="64">\
        <defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#7c5cff"/><stop offset="1" stop-color="#4434be"/></linearGradient></defs>\
        <rect width="64" height="64" rx="\(rounded ? 14 : 0)" fill="url(#g)"/>\(cards)</svg>
        """
    }

    /// Inlined because iOS fetches Home Screen icons separately, and that fetch doesn't trust the self-signed certificate.
    static let touchIconLink = "<link rel=\"apple-touch-icon\" href=\"data:image/png;base64,\(touchIcon.base64EncodedString())\">"

    /// Square PNG for the iOS Home Screen, which doesn't take SVG and rounds the corners itself.
    static let touchIcon: Data = {
        let pixels = 180
        guard let image = NSImage(data: Data(svg(rounded: false).utf8)),
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return Data() }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }()
}
