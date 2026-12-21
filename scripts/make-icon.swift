#!/usr/bin/env swift
// Run from any directory with: swift scripts/make-icon.swift
// Original vector artwork; AppKit/CoreGraphics only, no downloaded assets.
import AppKit

let catalog = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("Mac/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
let space = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [r, g, b, a])!
}

func render(_ pixels: Int) -> Data {
    // Supersample the same 1024-unit drawing for smooth, legible small icons.
    let factor = 4
    let side = pixels * factor
    let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                        bytesPerRow: side * 4, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: CGFloat(side) / 1024, y: CGFloat(side) / 1024)
    let tile = CGPath(roundedRect: CGRect(x: 96, y: 96, width: 832, height: 832),
                      cornerWidth: 188, cornerHeight: 188, transform: nil)
    // Transparent macOS margins and a restrained shadow beneath the tile.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 18,
                  color: color(0.26, 0.12, 0.03, 0.24))
    ctx.addPath(tile)
    ctx.setFillColor(color(0.78, 0.42, 0.12))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: space,
        colors: [color(0.99, 0.74, 0.31), color(0.88, 0.49, 0.14),
                 color(0.69, 0.31, 0.08)] as CFArray,
        locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 280, y: 928),
                           end: CGPoint(x: 720, y: 96),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
    ctx.addPath(tile)
    ctx.setStrokeColor(color(1, 0.88, 0.61, 0.35))
    ctx.setLineWidth(2)
    ctx.strokePath()

    // Five hand-drawn capsules: generous gaps survive the 16 px render.
    let heights: [CGFloat] = [180, 324, 456, 324, 180]
    ctx.setFillColor(color(1, 0.97, 0.88))
    for (index, height) in heights.enumerated() {
        let x = 512 + CGFloat(index - 2) * 112 - 36
        let bar = CGPath(roundedRect: CGRect(x: x, y: 520 - height / 2,
                                             width: 72, height: height),
                         cornerWidth: 36, cornerHeight: 36, transform: nil)
        ctx.addPath(bar)
        ctx.fillPath()
    }
    let output = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                           bytesPerRow: pixels * 4, space: space,
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    output.interpolationQuality = .high
    output.draw(ctx.makeImage()!, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
    return NSBitmapImageRep(cgImage: output.makeImage()!)
        .representation(using: .png, properties: [:])!
}

var images: [[String: String]] = []
var rendered: [Int: Data] = [:]
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let filename = "icon_\(size)x\(size)@\(scale)x.png"
        if rendered[pixels] == nil { rendered[pixels] = render(pixels) }
        try rendered[pixels]!.write(to: catalog.appendingPathComponent(filename))
        images.append(["idiom": "mac", "size": "\(size)x\(size)",
                       "scale": "\(scale)x", "filename": filename])
    }
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
var json = try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
json.append(0x0a)
try json.write(to: catalog.appendingPathComponent("Contents.json"))
print("Generated all 10 macOS AppIcon slots (16–1024 px).")
