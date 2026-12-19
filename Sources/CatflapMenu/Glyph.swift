import AppKit
import CatflapCore

/// The menu bar glyphs, drawn from the shapes of `design/glyph-*.svg`, in
/// the same 18 by 18 point box with y downward.
enum Glyph {
    static let size = NSSize(width: 18, height: 18)
    /// Where the blocked glyph's dot sits.
    static let dot = CGRect(x: 14.4 - 2.4, y: 14.4 - 2.4, width: 4.8, height: 4.8)

    /// A template image for the flap and the cat. The blocked glyph is not a
    /// template, so its dot stays red; its flap takes the menu bar's text color.
    static func image(_ glyph: MenuModel.Glyph) -> NSImage {
        switch glyph {
        case .flap, .cat:
            let image = NSImage(size: size, flipped: true) { _ in
                draw(glyph, in: NSGraphicsContext.current!.cgContext, color: .black, dot: nil)
                return true
            }
            image.isTemplate = true
            return image
        case .blocked:
            return NSImage(size: size, flipped: true) { _ in
                let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                draw(.blocked, in: NSGraphicsContext.current!.cgContext, color: dark ? .white : .black, dot: .systemRed)
                return true
            }
        }
    }

    /// Draws in a context whose y runs downward, 18 units to the glyph.
    static func draw(_ glyph: MenuModel.Glyph, in cg: CGContext, color: NSColor, dot: NSColor?) {
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
        cg.setFillColor(color.cgColor)
        cg.setStrokeColor(color.cgColor)
        cg.setLineJoin(.round)
        // The frame, in every glyph.
        cg.setLineWidth(1.5)
        cg.addPath(rounded(CGRect(x: 2.75, y: 2.75, width: 12.5, height: 12.5), 3.2))
        cg.strokePath()
        var cuts: [CGPath] = []
        switch glyph {
        case .flap, .blocked:
            cg.addPath(rounded(CGRect(x: 4.6, y: 4.6, width: 8.8, height: 8.8), 1.6))
            cg.fillPath()
            cuts.append(rounded(CGRect(x: 7.2, y: 11.3, width: 3.6, height: 1.1), 0.55))
            if case .blocked = glyph { cuts.append(CGPath(ellipseIn: circle(14.4, 14.4, 3.4), transform: nil)) }
        case .cat:
            fillAndStroke(cg, polygon([(5.2, 4.6), (12.8, 4.6), (13.3, 5.8), (4.7, 5.8)]), width: 1)
            fillAndStroke(cg, polygon([(5.9, 11), (6.2, 7.8), (8.476, 10)]), width: 0.8)
            fillAndStroke(cg, polygon([(12.1, 11), (11.8, 7.8), (9.524, 10)]), width: 0.8)
            // SVG clamps the corner to half the height, so it is 2.2 wide and 2 high.
            cg.addPath(
                CGPath(
                    roundedRect: CGRect(x: 5.7, y: 9.8, width: 6.6, height: 4), cornerWidth: 2.2, cornerHeight: 2,
                    transform: nil))
            cg.fillPath()
            cuts += [circle(7.5, 11.7, 0.72), circle(10.5, 11.7, 0.72)].map { CGPath(ellipseIn: $0, transform: nil) }
        }
        // The SVG's mask: its black shapes cut through everything drawn above.
        cg.setBlendMode(.destinationOut)
        for cut in cuts {
            cg.addPath(cut)
            cg.fillPath()
        }
        cg.setBlendMode(.normal)
        cg.endTransparencyLayer()
        if case .blocked = glyph {
            cg.setFillColor((dot ?? color).cgColor)
            cg.fillEllipse(in: Self.dot)
        }
    }

    private static func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath {
        CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    private static func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> CGRect {
        CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)
    }

    private static func polygon(_ points: [(CGFloat, CGFloat)]) -> CGPath {
        let p = CGMutablePath()
        p.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
        p.closeSubpath()
        return p
    }

    private static func fillAndStroke(_ cg: CGContext, _ path: CGPath, width: CGFloat) {
        cg.setLineWidth(width)
        cg.addPath(path)
        cg.drawPath(using: .fillStroke)
    }
}
