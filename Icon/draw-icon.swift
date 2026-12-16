import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments[1]
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let cg = NSGraphicsContext.current!.cgContext

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(red: r/255, green: g/255, blue: b/255, alpha: a) }

let inset: CGFloat = 100
let body = CGRect(x: inset, y: inset, width: size - inset*2, height: size - inset*2)
let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0, 0, 0, 0.35))
cg.addPath(shape); cg.setFillColor(rgb(60, 50, 140)); cg.fillPath()
cg.restoreGState()

cg.saveGState()
cg.addPath(shape); cg.clip()
let bg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [rgb(124, 92, 255), rgb(68, 52, 190)] as CFArray, locations: [0, 1])!
cg.drawLinearGradient(bg, start: CGPoint(x: body.minX, y: body.maxY), end: CGPoint(x: body.maxX, y: body.minY), options: [])
cg.restoreGState()

struct Row { let dot: CGColor; let line: CGFloat; let pill: CGColor; let pillW: CGFloat }
let rows = [
    Row(dot: rgb(255, 196, 40), line: 0.62, pill: rgb(52, 211, 110), pillW: 150),
    Row(dot: rgb(255, 104, 120), line: 0.48, pill: rgb(255, 160, 50), pillW: 120),
    Row(dot: rgb(90, 200, 250), line: 0.56, pill: rgb(255, 255, 255, 0.35), pillW: 135),
]

let cardX: CGFloat = 175, cardW: CGFloat = 674, rowH: CGFloat = 150, gap: CGFloat = 34
let totalH = rowH * 3 + gap * 2
var y = (size + totalH) / 2 - rowH

for (i, row) in rows.enumerated() {
    let card = CGRect(x: cardX, y: y, width: cardW, height: rowH)
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -6), blur: 14, color: rgb(20, 10, 70, 0.30))
    cg.addPath(CGPath(roundedRect: card, cornerWidth: 38, cornerHeight: 38, transform: nil))
    cg.setFillColor(rgb(255, 255, 255, i == 0 ? 1 : 0.94)); cg.fillPath()
    cg.restoreGState()

    if i == 0 {
        let bar = CGRect(x: card.minX, y: card.minY + 24, width: 14, height: rowH - 48)
        cg.addPath(CGPath(roundedRect: bar.offsetBy(dx: 18, dy: 0), cornerWidth: 7, cornerHeight: 7, transform: nil))
        cg.setFillColor(rgb(124, 92, 255)); cg.fillPath()
    }

    let r: CGFloat = 38
    let dotCenter = CGPoint(x: card.minX + 98, y: card.midY)
    cg.setFillColor(row.dot)
    cg.fillEllipse(in: CGRect(x: dotCenter.x - r, y: dotCenter.y - r, width: r*2, height: r*2))

    let textX = dotCenter.x + r + 34
    let pillRect = CGRect(x: card.maxX - 34 - row.pillW, y: card.midY - 22, width: row.pillW, height: 44)
    let maxLine = pillRect.minX - 30 - textX
    cg.setFillColor(rgb(40, 36, 70, 0.85))
    cg.addPath(CGPath(roundedRect: CGRect(x: textX, y: card.midY + 6, width: maxLine * (0.55 + row.line * 0.45), height: 22), cornerWidth: 11, cornerHeight: 11, transform: nil)); cg.fillPath()
    cg.setFillColor(rgb(40, 36, 70, 0.30))
    cg.addPath(CGPath(roundedRect: CGRect(x: textX, y: card.midY - 30, width: maxLine * 0.42, height: 16), cornerWidth: 8, cornerHeight: 8, transform: nil)); cg.fillPath()

    var pill = row.pill
    if i == 2 { pill = rgb(180, 172, 220) }
    cg.addPath(CGPath(roundedRect: pillRect, cornerWidth: 22, cornerHeight: 22, transform: nil))
    cg.setFillColor(pill); cg.fillPath()

    y -= rowH + gap
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
