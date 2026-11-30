import AppKit

// Generate one sRGB pigment per vendored SVG using the same native image renderer as Bailey.
let side = 24
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
    bytesPerRow: side * 4, space: space,
    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)!
let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
let bounds = CGRect(x: 0, y: 0, width: side, height: side)

NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
var palette: [String: UInt32] = [:]
for path in CommandLine.arguments.dropFirst() {
    let url = URL(fileURLWithPath: path)
    guard let image = NSImage(contentsOf: url) else { fatalError("Cannot load \(url.lastPathComponent)") }
    context.clear(bounds)
    image.draw(in: bounds, from: .zero, operation: .copy, fraction: 1, respectFlipped: false, hints: nil)

    // Group close shades, but keep an actual pigment instead of blending different fills.
    var colors: [Int: (weight: Int, rgb: UInt32)] = [:]
    for offset in stride(from: 0, to: side * side * 4, by: 4) {
        let alpha = Int(pixels[offset + 3])
        guard alpha > 224 else { continue }
        let r = Int(pixels[offset]) * 255 / alpha
        let g = Int(pixels[offset + 1]) * 255 / alpha
        let b = Int(pixels[offset + 2]) * 255 / alpha
        let rgb = UInt32(r << 16 | g << 8 | b)
        let key = (r >> 4) << 8 | (g >> 4) << 4 | (b >> 4)
        colors[key, default: (0, rgb)].weight += alpha
        if alpha == 255 { colors[key]?.rgb = rgb }
    }

    let variant = url.deletingPathExtension().lastPathComponent
    guard let color = colors.values.max(by: {
        $0.weight == $1.weight ? $0.rgb < $1.rgb : $0.weight < $1.weight
    })?.rgb else { fatalError("No pigment in \(url.lastPathComponent)") }
    palette[variant] = color
}
let encoder = JSONEncoder()
encoder.outputFormatting = .sortedKeys
FileHandle.standardOutput.write(try encoder.encode(palette))
