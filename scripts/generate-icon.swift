import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Packs a transparent 1024x1024 macOS HIG AppIcon PNG (or procedural fallback) into a Retina AppIcon.icns.
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/ScribeIcon.icns"
let sourcePNGPath = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : nil

let icnsEntries: [(fourCC: String, px: Int)] = [
    ("icp4", 16), ("icp5", 32), ("icp6", 64), ("ic07", 128),
    ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic08", 256),
    ("ic14", 512), ("ic09", 512), ("ic10", 1024)
]

let colorSpace = CGColorSpaceCreateDeviceRGB()

let masterCGImage: CGImage? = {
    guard let p = sourcePNGPath,
          FileManager.default.fileExists(atPath: p),
          let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: p) as CFURL, nil) else {
        return nil
    }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}()

func renderPNG(px: Int) -> Data? {
    guard let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: px * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    let s = CGFloat(px)
    if let master = masterCGImage {
        ctx.interpolationQuality = .high
        ctx.draw(master, in: CGRect(x: 0, y: 0, width: s, height: s))
    } else {
        let inset = s * 0.08
        let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
        let radius = rect.width * 0.225
        let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.saveGState()
        ctx.addPath(bgPath)
        ctx.clip()
        let gradColors = [
            CGColor(red: 0.14, green: 0.145, blue: 0.16, alpha: 1.0),
            CGColor(red: 0.07, green: 0.075, blue: 0.085, alpha: 1.0)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
        }
        ctx.restoreGState()

        let heights: [CGFloat] = [0.22, 0.42, 0.60, 0.42, 0.22]
        let barWidth = s * 0.085
        let gap = s * 0.055
        let totalW = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap
        let startX = (s - totalW) / 2.0
        let centerY = s * 0.50
        for (idx, hFrac) in heights.enumerated() {
            let h = s * hFrac
            let x = startX + CGFloat(idx) * (barWidth + gap)
            let barRect = CGRect(x: x, y: centerY - h / 2.0, width: barWidth, height: h)
            let barPath = CGPath(roundedRect: barRect, cornerWidth: barWidth / 2.0, cornerHeight: barWidth / 2.0, transform: nil)
            ctx.addPath(barPath)
            ctx.setFillColor(idx == 2 ? CGColor(red: 0.35, green: 0.78, blue: 0.98, alpha: 1.0) : CGColor(red: 0.85, green: 0.86, blue: 0.88, alpha: 1.0))
            ctx.fillPath()
        }
    }

    guard let image = ctx.makeImage() else { return nil }
    let mutableData = CFDataCreateMutable(nil, 0)!
    guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil) else {
        return nil
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return mutableData as Data
}

var cache: [Int: Data] = [:]
var body = Data()

func appendBigEndianUInt32(_ data: inout Data, _ val: UInt32) {
    var be = val.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

for entry in icnsEntries {
    let png = cache[entry.px] ?? renderPNG(px: entry.px)!
    cache[entry.px] = png
    body.append(contentsOf: entry.fourCC.utf8)
    appendBigEndianUInt32(&body, UInt32(8 + png.count))
    body.append(png)
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
appendBigEndianUInt32(&icns, UInt32(8 + body.count))
icns.append(body)

try icns.write(to: URL(fileURLWithPath: outPath))
