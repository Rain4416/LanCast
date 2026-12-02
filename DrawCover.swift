import AppKit

let canvas = 1024
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: canvas, height: canvas, bitsPerComponent: 8,
                    bytesPerRow: 0, space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
if CommandLine.arguments.contains("--icon") {
    ctx.addPath(CGPath(roundedRect: CGRect(x: 58, y: 58, width: 908, height: 908),
                       cornerWidth: 191, cornerHeight: 191, transform: nil))
    ctx.clip()
}

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: rgb, components: [r, g, b, a])!
}

func radial(_ colors: [CGColor], center: CGPoint, radius: CGFloat) {
    let g = CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: nil)!
    ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center,
                           endRadius: radius, options: .drawsAfterEndLocation)
}

func circle(_ radius: CGFloat) -> CGRect {
    CGRect(x: 512-radius, y: 512-radius, width: radius*2, height: radius*2)
}

radial([color(0.18, 0.35, 0.29), color(0.06, 0.12, 0.12), color(0.026, 0.045, 0.055)],
       center: CGPoint(x: 370, y: 730), radius: 900)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 3, height: -18), blur: 45, color: color(0, 0, 0, 0.7))
ctx.setFillColor(color(0.018, 0.04, 0.045))
ctx.fillEllipse(in: circle(350))
ctx.restoreGState()
ctx.saveGState()
ctx.addEllipse(in: circle(350)); ctx.clip()
radial([color(0.15, 0.28, 0.24), color(0.032, 0.075, 0.077), color(0.019, 0.035, 0.044)],
       center: CGPoint(x: 315, y: 710), radius: 710)
for r in stride(from: 176, through: 342, by: 6) {
    ctx.setStrokeColor(color(0.52, 0.82, 0.69, r % 18 == 14 ? 0.22 : 0.09))
    ctx.setLineWidth(1.7)
    ctx.strokeEllipse(in: circle(CGFloat(r)))
}
ctx.restoreGState()
ctx.setStrokeColor(color(0.61, 0.86, 0.76, 0.28))
ctx.setLineWidth(3)
ctx.strokeEllipse(in: circle(348))
ctx.setStrokeColor(color(0.53, 0.90, 0.73, 0.7))
ctx.setLineWidth(10)
ctx.setLineCap(.round)
for offset in [CGFloat(0), 33] {
    let r = 216 + offset
    for base in [CGFloat(0), .pi] {
        ctx.addArc(center: CGPoint(x: 512, y: 512), radius: r,
                   startAngle: base - 0.40, endAngle: base + 0.40, clockwise: false)
        ctx.strokePath()
    }
}
let wave: [(CGFloat, CGFloat)] = [(339, 512), (410, 512), (445, 570), (483, 442),
    (526, 621), (567, 474), (602, 512), (685, 512)]
ctx.setShadow(offset: .zero, blur: 23, color: color(0.48, 0.98, 0.71, 0.65))
ctx.setLineWidth(24)
ctx.setLineJoin(.round)
ctx.setStrokeColor(color(0.87, 1, 0.92))
ctx.move(to: CGPoint(x: wave[0].0, y: wave[0].1))
for (x, y) in wave.dropFirst() { ctx.addLine(to: CGPoint(x: x, y: y)) }
ctx.strokePath()
ctx.setShadow(offset: .zero, blur: 0)
ctx.setFillColor(color(0.99, 0.74, 0.40))
ctx.fillEllipse(in: CGRect(x: 506, y: 780, width: 12, height: 12))
let image = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
