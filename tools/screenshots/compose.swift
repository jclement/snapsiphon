// Adds captions to the raw app screens, or makes web-sized copies of the results.
//
//   swift tools/screenshots/compose.swift store   build/store-raw -> fastlane/screenshots/<locale>
//   swift tools/screenshots/compose.swift web     fastlane/screenshots/<locale> -> build/web-screenshots
//
// Captions and alt text are in fastlane/captions.json, and the locale is in
// fastlane/release.json. Stops if a caption doesn't fit. App Store Connect
// doesn't allow transparency, so these images have no alpha channel.
import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct Shot: Codable { let file: String, style: String, title: [String], detail: String, alt: String }
struct Settings: Codable { let locale: String }
struct Style { let bottom: CGColor, ring: CGColor, detail: CGColor }

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("✗ \(message)\n".utf8))
    exit(1)
}

func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

// The app's own dark background, steel blue and violet.
let top = color(0x0B0E14)
let white = color(0xFFFFFF)
let styles = [
    "blue": Style(bottom: color(0x1D4566), ring: color(0x5C98C8, 0.20), detail: color(0xBBD9F0)),
    "violet": Style(bottom: color(0x41297F), ring: color(0x8B67ED, 0.24), detail: color(0xD9CCFF))
]

/// The two sizes Apple needs. The layout is designed at 1320 pixels wide and scaled to fit.
let sizes: [(name: String, size: CGSize)] = [
    ("6.9", CGSize(width: 1320, height: 2868)), ("6.3", CGSize(width: 1206, height: 2622))
]
let designWidth: CGFloat = 1320
let sideMargin: CGFloat = 60
let maximumTitleLines = 2
let captionHeight: CGFloat = 560
let webWidth = 660

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

func decode<Value: Decodable>(_ type: Value.Type, _ path: String) -> Value {
    guard let data = try? Data(contentsOf: root.appendingPathComponent(path)),
          let value = try? JSONDecoder().decode(type, from: data) else { fail("\(path) is missing or isn't valid") }
    return value
}

let shots = decode([Shot].self, "fastlane/captions.json")
let locale = decode(Settings.self, "fastlane/release.json").locale
let finished = root.appendingPathComponent("fastlane/screenshots/\(locale)")

func load(_ url: URL) -> CGImage {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        fail("couldn't read \(url.path). Run mise run screenshots first")
    }
    return image
}

func canvas(_ size: CGSize) -> CGContext {
    let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.interpolationQuality = .high
    return context
}

func save(_ image: CGImage, to url: URL, as type: UTType, quality: Double = 1) {
    let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
        fail("couldn't write \(url.path)")
    }
    CGImageDestinationAddImage(destination, image, options)
    guard CGImageDestinationFinalize(destination) else { fail("couldn't write \(url.path)") }
    print(url.path)
}

/// Deletes the old images first, so a renamed screenshot can't be left behind.
func emptyFolder(_ url: URL) {
    try? FileManager.default.removeItem(at: url)
    do {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    } catch {
        fail("couldn't create \(url.path)")
    }
}

// ---- App Store images ----

func draw(_ text: String, font: NSFont, color: CGColor, baseline: CGFloat, in context: CGContext, size: CGSize, scale: CGFloat) {
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
        .font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
    ]))
    let width = CTLineGetTypographicBounds(line, nil, nil, nil)
    guard width <= size.width - 2 * sideMargin * scale else { fail("this caption is too wide: \(text)") }
    context.textPosition = CGPoint(x: (size.width - width) / 2, y: baseline)
    CTLineDraw(line, context)
}

/// A dark gradient behind large open rings, like the app's progress rings.
func drawBackground(_ style: Style, index: Int, in context: CGContext, size: CGSize, scale: CGFloat) {
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: [top, style.bottom] as CFArray, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size.height), end: .zero, options: [])
    // Keep the rings below the caption, so nothing passes behind the words.
    context.saveGState()
    defer { context.restoreGState() }
    context.clip(to: CGRect(x: 0, y: 0, width: size.width, height: size.height - captionHeight * scale))
    let center = CGPoint(x: index.isMultiple(of: 2) ? size.width : 0, y: size.height * 0.5)
    context.setStrokeColor(style.ring)
    context.setLineCap(.round)
    for (ring, width) in [(CGFloat(430), CGFloat(70)), (620, 40), (790, 22)] {
        context.setLineWidth(width * scale)
        let start = CGFloat(index) * 0.9 + ring / 300
        context.addArc(center: center, radius: ring * scale, startAngle: start, endAngle: start + .pi * 1.55, clockwise: false)
        context.strokePath()
    }
}

/// A plain rounded border around the screen, not a picture of an iPhone.
func drawScreen(_ screen: CGImage, in context: CGContext, size: CGSize, scale: CGFloat) {
    let width = 1010 * scale
    let frame = CGRect(x: (size.width - width) / 2, y: 80 * scale, width: width, height: width * size.height / size.width)
    let border = frame.insetBy(dx: -16 * scale, dy: -16 * scale)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -16 * scale), blur: 60 * scale, color: color(0x000000, 0.6))
    context.addPath(CGPath(roundedRect: border, cornerWidth: 134 * scale, cornerHeight: 134 * scale, transform: nil))
    context.setFillColor(color(0x2A3140))
    context.fillPath()
    context.restoreGState()
    context.saveGState()
    context.addPath(CGPath(roundedRect: frame, cornerWidth: 118 * scale, cornerHeight: 118 * scale, transform: nil))
    context.clip()
    context.draw(screen, in: frame)
    context.restoreGState()
}

func makeStoreImages() {
    // Draw everything before replacing anything. A bad caption then leaves the old images alone.
    var results: [(name: String, image: CGImage)] = []
    for (sizeName, size) in sizes {
        let scale = size.width / designWidth
        let titleFont = NSFont.systemFont(ofSize: 138 * scale, weight: .heavy)
        let detailFont = NSFont.systemFont(ofSize: 54 * scale, weight: .medium)
        for (index, shot) in shots.enumerated() {
            guard let style = styles[shot.style] else { fail("\(shot.file) has an unknown style: \(shot.style)") }
            guard (1 ... maximumTitleLines).contains(shot.title.count) else { fail("\(shot.file) needs one or two title lines") }
            let screen = load(root.appendingPathComponent("build/store-raw/\(sizeName)/\(shot.file).png"))
            guard screen.width == Int(size.width), screen.height == Int(size.height) else {
                fail("\(sizeName)/\(shot.file) is \(screen.width) × \(screen.height), which is the wrong size")
            }
            let context = canvas(size)
            drawBackground(style, index: index, in: context, size: size, scale: scale)
            for (row, text) in shot.title.enumerated() {
                draw(text, font: titleFont, color: white, baseline: size.height - (220 + CGFloat(row) * 152) * scale,
                     in: context, size: size, scale: scale)
            }
            draw(shot.detail, font: detailFont, color: style.detail, baseline: size.height - 478 * scale,
                 in: context, size: size, scale: scale)
            drawScreen(screen, in: context, size: size, scale: scale)
            results.append(("\(sizeName)-\(shot.file).png", context.makeImage()!))
        }
    }
    emptyFolder(finished)
    results.forEach { save($0.image, to: finished.appendingPathComponent($0.name), as: .png) }
}

// ---- Website copies ----

struct WebImage: Codable { let file: String, width: Int, height: Int, alt: String }

func makeWebImages() {
    let output = root.appendingPathComponent("build/web-screenshots")
    let sources = shots.map { load(finished.appendingPathComponent("6.9-\($0.file).png")) }
    emptyFolder(output)
    var list: [WebImage] = []
    for (shot, source) in zip(shots, sources) {
        let height = webWidth * source.height / source.width
        let context = canvas(CGSize(width: webWidth, height: height))
        context.draw(source, in: CGRect(x: 0, y: 0, width: webWidth, height: height))
        let name = "\(shot.file).jpg"
        save(context.makeImage()!, to: output.appendingPathComponent(name), as: .jpeg, quality: 0.86)
        list.append(WebImage(file: name, width: webWidth, height: height,
                             alt: "\(shot.title.joined(separator: " ")) \(shot.detail) \(shot.alt)"))
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let file = output.appendingPathComponent("images.json")
    guard let data = try? encoder.encode(list), (try? data.write(to: file)) != nil else { fail("couldn't write \(file.path)") }
    print("\(file.path) (file names, sizes and alt text)")
}

switch CommandLine.arguments.dropFirst().first {
case "store": makeStoreImages()
case "web": makeWebImages()
default: fail("usage: compose.swift store|web")
}
