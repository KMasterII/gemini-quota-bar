import AppKit

enum Brand {
    static func menuIcon() -> NSImage {
        makeImage(size: 18, withTile: false)
    }

    static func appIcon(size: CGFloat) -> NSImage {
        makeImage(size: size, withTile: true)
    }

    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    private static func makeImage(size: CGFloat, withTile: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: rect.minX, y: rect.minY)
            context.scaleBy(x: rect.width / 100, y: rect.height / 100)
            if withTile {
                let tile = CGPath(roundedRect: CGRect(x: 6, y: 6, width: 88, height: 88),
                                  cornerWidth: 20, cornerHeight: 20, transform: nil)
                context.saveGState()
                context.setShadow(offset: CGSize(width: 0, height: -1.4), blur: 2,
                                  color: color(0.06, 0.16, 0.32, 0.22))
                context.addPath(tile)
                context.setFillColor(color(0.98, 0.99, 1))
                context.fillPath()
                context.restoreGState()
                context.addPath(tile)
                context.setStrokeColor(color(0.53, 0.64, 0.78, 0.33))
                context.setLineWidth(0.55)
                context.strokePath()
                context.translateBy(x: 11, y: 10)
                context.scaleBy(x: 0.78, y: 0.78)
            }
            drawArch(in: context)
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func drawArch(in context: CGContext) {
        let arch = CGMutablePath()
        arch.move(to: CGPoint(x: 3, y: 11))
        arch.addCurve(to: CGPoint(x: 32, y: 69), control1: CGPoint(x: 15, y: 22), control2: CGPoint(x: 22, y: 47))
        arch.addCurve(to: CGPoint(x: 52, y: 88), control1: CGPoint(x: 37, y: 82), control2: CGPoint(x: 43, y: 88))
        arch.addCurve(to: CGPoint(x: 73, y: 66), control1: CGPoint(x: 62, y: 88), control2: CGPoint(x: 68, y: 80))
        arch.addCurve(to: CGPoint(x: 97, y: 11), control1: CGPoint(x: 81, y: 45), control2: CGPoint(x: 87, y: 22))
        arch.addQuadCurve(to: CGPoint(x: 86, y: 12), control: CGPoint(x: 93, y: 7))
        arch.addCurve(to: CGPoint(x: 52, y: 48), control1: CGPoint(x: 70, y: 20), control2: CGPoint(x: 65, y: 48))
        arch.addCurve(to: CGPoint(x: 15, y: 12), control1: CGPoint(x: 38, y: 48), control2: CGPoint(x: 32, y: 22))
        arch.addQuadCurve(to: CGPoint(x: 3, y: 11), control: CGPoint(x: 8, y: 7))
        arch.closeSubpath()

        context.saveGState()
        context.addPath(arch)
        context.clip()

        let blue = CGGradient(colorsSpace: space,
                              colors: [color(0.22, 0.69, 1), color(0.12, 0.43, 0.96), color(0.24, 0.34, 0.84)] as CFArray,
                              locations: [0, 0.50, 1])!
        context.drawLinearGradient(blue, start: CGPoint(x: 18, y: 9), end: CGPoint(x: 84, y: 46),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

        // Keep both feet blue and concentrate the three warm and green hues on the crown.
        let crown = CGGradient(colorsSpace: space,
                               colors: [color(0.14, 0.80, 0.56), color(1, 0.83, 0.26), color(0.99, 0.37, 0.33)] as CFArray,
                               locations: [0, 0.47, 1])!
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.drawLinearGradient(crown, start: CGPoint(x: 36, y: 76), end: CGPoint(x: 63, y: 81),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.setBlendMode(.destinationIn)
        let fade = CGGradient(colorsSpace: space,
                              colors: [color(1, 1, 1, 0), color(1, 1, 1, 0.15), color(1, 1, 1)] as CFArray,
                              locations: [0, 0.28, 1])!
        context.drawLinearGradient(fade, start: CGPoint(x: 46, y: 47), end: CGPoint(x: 53, y: 77),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.endTransparencyLayer()
        context.restoreGState()
    }
}
