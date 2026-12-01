// Studio's own layered-print mark. Regenerate with `swift render-app-icon.swift <output.png>`.
// Code-drawn, opaque and full bleed; iPadOS supplies the rounded outer mask.
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                        bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
context.translateBy(x: 0, y: CGFloat(size)); context.scaleBy(x: 1, y: -1)
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
    CGColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
}
context.setFillColor(color(20, 21, 24)); context.fill(CGRect(x: 0, y: 0, width: size, height: size))
context.setLineJoin(.round); context.setLineCap(.round)
func layer(_ y: CGFloat, _ tint: CGColor) {
    context.beginPath(); context.move(to: CGPoint(x: 246, y: y))
    context.addLine(to: CGPoint(x: 512, y: y + 154)); context.addLine(to: CGPoint(x: 778, y: y))
    context.setStrokeColor(tint); context.setLineWidth(58); context.strokePath()
}
layer(624, color(184, 198, 190))
layer(493, color(245, 248, 246))
context.beginPath(); context.move(to: CGPoint(x: 512, y: 230))
context.addLine(to: CGPoint(x: 778, y: 384)); context.addLine(to: CGPoint(x: 512, y: 538))
context.addLine(to: CGPoint(x: 246, y: 384)); context.closePath()
context.setFillColor(color(0, 174, 66)); context.setStrokeColor(color(0, 174, 66)); context.setLineWidth(30)
context.drawPath(using: .fillStroke)
let image = context.makeImage()!
let output = URL(fileURLWithPath: CommandLine.arguments[1])
let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { fatalError("Could not save app icon") }
