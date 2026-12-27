import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Программная иконка Fortress: красный squircle + белый щит с замком и башней.
// Использование: swift draw-icon.swift <output.png> [<pixelSize>]

let args = CommandLine.arguments
let size = CGFloat(args.count > 2 ? (Int(args[1 + 1]) ?? 1024) : 1024)
let outPath = args.count > 1 ? args[1] : "AppIcon.png"

func roundedRectPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

guard let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8,
                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    fatalError("no context")
}
let S = size
let u = S / 1024.0

// фон-сквайрл с вертикальным градиентом
let inset = 0.0 // заполняем всю канву — macOS сам применит форму при желании
let bgRect = CGRect(x: 0, y: 0, width: S, height: S)
let corner = roundedRectPath(bgRect.insetBy(dx: S * 0.06, dy: S * 0.06), radius: S * 0.23)
ctx.saveGState()
ctx.addPath(corner)
ctx.clip()
let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                      colors: [CGColor(red: 0.72, green: 0.10, blue: 0.13, alpha: 1),
                               CGColor(red: 0.48, green: 0.05, blue: 0.09, alpha: 1)] as CFArray,
                      locations: [0, 1])!
ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: S), end: CGPoint(x: 0, y: 0), options: [])
// мягкий блик сверху
let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                      colors: [CGColor(red: 1, green: 1, blue: 1, alpha: 0.18),
                               CGColor(red: 1, green: 1, blue: 1, alpha: 0)] as CFArray,
                      locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: CGPoint(x: S * 0.5, y: S * 0.86), startRadius: 0,
                       endCenter: CGPoint(x: S * 0.5, y: S * 0.86), endRadius: S * 0.75, options: [])
ctx.restoreGState()

// щит (белый) с тенью
func shieldPath(scale: CGFloat, offsetY: CGFloat) -> CGPath {
    let p = CGMutablePath()
    let w = 560 * u * scale
    let h = 680 * u * scale
    let cx = S / 2
    let topY = S * 0.5 + offsetY + h / 2
    let r = w * 0.16
    let shoulderY = topY - h * 0.46
    let bottomY = topY - h
    p.move(to: CGPoint(x: cx - w / 2 + r, y: topY))
    p.addLine(to: CGPoint(x: cx + w / 2 - r, y: topY))
    p.addQuadCurve(to: CGPoint(x: cx + w / 2, y: topY - r),
                   control: CGPoint(x: cx + w / 2 - r * 0.42, y: topY - r * 0.04))
    p.addLine(to: CGPoint(x: cx + w / 2, y: shoulderY))
    p.addCurve(to: CGPoint(x: cx, y: bottomY),
               control1: CGPoint(x: cx + w / 2, y: shoulderY - h * 0.20),
               control2: CGPoint(x: cx + w * 0.26, y: topY - h * 0.80))
    p.addCurve(to: CGPoint(x: cx - w / 2, y: shoulderY),
               control1: CGPoint(x: cx - w * 0.26, y: topY - h * 0.80),
               control2: CGPoint(x: cx - w / 2, y: shoulderY - h * 0.20))
    p.addLine(to: CGPoint(x: cx - w / 2, y: topY - r))
    p.addQuadCurve(to: CGPoint(x: cx - w / 2 + r, y: topY),
                   control: CGPoint(x: cx - w / 2 + r * 0.42, y: topY - r * 0.04))
    p.closeSubpath()
    return p
}

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -6 * u), blur: 18 * u,
               color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35))
ctx.addPath(shieldPath(scale: 1, offsetY: 0))
ctx.setFillColor(CGColor(red: 0.98, green: 0.97, blue: 0.96, alpha: 1))
ctx.fillPath()
ctx.restoreGState()

// башня с зубцами (красная, «вырезана» в щите) — рисуем внутри контура щита
ctx.saveGState()
ctx.addPath(shieldPath(scale: 1, offsetY: 0))
ctx.clip()
func towerPath() -> CGPath {
    let p = CGMutablePath()
    let cx = S / 2
    let bw = 250 * u            // ширина башни
    let baseY = S * 0.5 - 245 * u
    let wallTop = S * 0.5 + 95 * u
    let merlonW = bw / 5.0
    let merlonH = 58 * u
    p.move(to: CGPoint(x: cx - bw / 2, y: baseY))
    p.addLine(to: CGPoint(x: cx - bw / 2, y: wallTop))
    var x = cx - bw / 2
    var up = true
    for _ in 0..<5 {
        p.addLine(to: CGPoint(x: x, y: wallTop + (up ? merlonH : 0)))
        x += merlonW
        p.addLine(to: CGPoint(x: x, y: wallTop + (up ? merlonH : 0)))
        if !up { p.addLine(to: CGPoint(x: x, y: wallTop)) }
        up.toggle()
    }
    p.addLine(to: CGPoint(x: cx + bw / 2, y: baseY))
    p.closeSubpath()
    return p
}
ctx.addPath(towerPath())
ctx.setFillColor(CGColor(red: 0.60, green: 0.08, blue: 0.11, alpha: 1))
ctx.fillPath()

// замок на башне: корпус + дужка (белые)
let body = CGRect(x: S/2 - 82*u, y: S*0.5 - 215*u, width: 164*u, height: 145*u)
ctx.addPath(roundedRectPath(body, radius: 24 * u))
ctx.setFillColor(CGColor(red: 0.98, green: 0.97, blue: 0.96, alpha: 1))
ctx.fillPath()
ctx.setLineWidth(28 * u)
ctx.setStrokeColor(CGColor(red: 0.98, green: 0.97, blue: 0.96, alpha: 1))
ctx.addArc(center: CGPoint(x: body.midX, y: body.maxY), radius: 56 * u,
           startAngle: 0, endAngle: .pi, clockwise: false)
ctx.replacePathWithStrokedPath()
ctx.fillPath()
// замочная скважина
ctx.setFillColor(CGColor(red: 0.60, green: 0.08, blue: 0.11, alpha: 1))
ctx.addEllipse(in: CGRect(x: S/2 - 18*u, y: body.midY - 10*u, width: 36*u, height: 36*u))
ctx.fillPath()
ctx.addPath(roundedRectPath(CGRect(x: S/2 - 9*u, y: body.minY + 20*u, width: 18*u, height: 48*u), radius: 6*u))
ctx.fillPath()
ctx.restoreGState()

guard let img = ctx.makeImage() else { fatalError("no image") }
guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL,
                                                 UTType.png.identifier as CFString, 1, nil) else {
    fatalError("no dest")
}
CGImageDestinationAddImage(dest, img, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("write failed") }
print("написано: \(outPath) (\(Int(S))px)")
