// Build-time icon renderer. No GUI session or project data is required.
import Foundation
import CoreGraphics
import ImageIO

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func ink(_ rgb: UInt32, _ opacity: CGFloat = 1) -> CGColor {
    let colors = [16, 8, 0].map { CGFloat((rgb >> $0) & 255) / 255 }
    return CGColor(colorSpace: space, components: colors + [opacity])!
}

func draw(_ pixels: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                        bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / 1024
    ctx.translateBy(x: 0, y: CGFloat(pixels))
    ctx.scaleBy(x: scale, y: -scale)

    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
    func gradient(_ path: CGPath, _ start: CGPoint, _ end: CGPoint, _ colors: [CGColor]) {
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        let blend = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
        ctx.drawLinearGradient(blend, start: start, end: end,
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.restoreGState()
    }
    func shadow(_ path: CGPath, _ dy: CGFloat, _ radius: CGFloat, _ color: CGColor) {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -dy * scale),
                      blur: radius * scale, color: color)
        ctx.addPath(path)
        ctx.setFillColor(color)
        ctx.fillPath()
        ctx.restoreGState()
    }

    let tile = CGMutablePath()
    tile.move(to: p(512, 100))
    for corner in 0...3 {
        let turn = CGAffineTransform(translationX: 512, y: 512)
            .rotated(by: CGFloat(corner) * .pi / 2)
        tile.addLine(to: p(154, -412), transform: turn)
        tile.addCurve(to: p(412, -154), control1: p(353, -412),
                      control2: p(412, -353), transform: turn)
    }
    tile.closeSubpath()
    shadow(tile, 12, 23, ink(0x382F21, 0.27))
    // Increase edge contrast for Finder's smallest list icons.
    let surface = pixels <= 32 ? [ink(0xDFDDD8), ink(0xC6C4BD)] : [ink(0xF4F3EF), ink(0xE2E0DB)]
    gradient(tile, p(610, 100), p(536, 929), surface)
    ctx.addPath(tile)
    ctx.setStrokeColor(ink(0x817B6F, 0.1))
    ctx.setLineWidth(2)
    ctx.strokePath()

    // One strip of white paper turns a corner. The crease forms the letter L.
    func shape(_ points: CGPoint...) -> CGPath {
        let line = CGMutablePath()
        line.addLines(between: points)
        line.closeSubpath()
        return line
    }
    ctx.translateBy(x: -12, y: -14)
    let top = p(301, 255), right = p(487, 255)
    let joint = p(487, 578), edge = p(793, 578)
    let corner = p(301, 764), end = p(793, 764)
    let letter = shape(top, right, joint, edge, end, corner)
    let stem = shape(top, right, joint, corner)
    let foot = shape(corner, joint, edge, end)
    shadow(letter, 28, 32, ink(0x382F1F, 0.27))
    shadow(letter, 3, 6, ink(0x302C25, 0.2))
    gradient(foot, p(393, 670), p(538, 815),
             [ink(0xA7A59C), ink(0xE3E1DA), ink(0xF5F5F2), ink(0xFFFFFF)])
    gradient(stem, p(330, 255), p(453, 684),
             [ink(0xFFFFFF), ink(0xFEFEFD), ink(0xF9F9F6), ink(0xEAE9E5)])
    ctx.addPath(shape(p(301, 760), p(487, 574), joint, corner))
    ctx.setFillColor(ink(0xFFFFFF, 0.9))
    ctx.fillPath()
    return ctx.makeImage()!
}

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        let destination = directory.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
        let output = CGImageDestinationCreateWithURL(destination as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(output, draw(points * scale), nil)
        precondition(CGImageDestinationFinalize(output))
    }
}
