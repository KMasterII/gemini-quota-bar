import AppKit

@main
enum IconWriter {
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let size = CGFloat(points * scale)
                let image = Brand.appIcon(size: size)
                guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                      pixels.width == Int(size),
                      let png = NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:])
                else { throw CocoaError(.fileWriteUnknown) }
                let suffix = scale == 2 ? "@2x" : ""
                try png.write(to: folder.appendingPathComponent("icon_\(points)x\(points)\(suffix).png"))
            }
        }
    }
}
