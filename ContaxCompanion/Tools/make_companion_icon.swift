import AppKit
// Contax Companion: the Contax "C + dot" mark in a macOS squircle, with an emerald ring
// (the iPhone app uses a white ring) and a white dot, plus a thin inner "sync" arc.
let cs = CGColorSpace(name: CGColorSpace.displayP3)!
func col(_ h: UInt32, _ a: CGFloat = 1) -> CGColor { CGColor(colorSpace: cs, components: [CGFloat((h>>16)&0xff)/255, CGFloat((h>>8)&0xff)/255, CGFloat(h&0xff)/255, a])! }
let ctx = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
// macOS icon grid: 824pt body centred, ~185pt continuous corner.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: col(0x000000, 0.35))
ctx.addPath(shape); ctx.setFillColor(col(0x1A1C20)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState(); ctx.addPath(shape); ctx.clip()
let bg = CGGradient(colorsSpace: cs, colors: [col(0x2A2D33), col(0x0B0C0F)] as CFArray, locations: nil)!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
let c = CGPoint(x: 512, y: 512)
let s: CGFloat = 0.8 // scale of the mark inside the squircle
let r: CGFloat = 268 * s, w: CGFloat = 132 * s, open: CGFloat = 0.78
let arc = CGMutablePath()
arc.addArc(center: c, radius: r, startAngle: open, endAngle: 2 * .pi - open, clockwise: false)
let stroked = arc.copy(strokingWithWidth: w, lineCap: .round, lineJoin: .round, miterLimit: 1)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 40, color: col(0x000000, 0.4))
ctx.addPath(stroked); ctx.setFillColor(col(0x10B98C)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState(); ctx.addPath(stroked); ctx.clip()
let rg = CGGradient(colorsSpace: cs, colors: [col(0x5BF2CF), col(0x0A8F7A)] as CFArray, locations: nil)!
ctx.drawLinearGradient(rg, start: CGPoint(x: 320, y: 780), end: CGPoint(x: 700, y: 240), options: [])
ctx.restoreGState()
let dr: CGFloat = 62 * s
let dp = CGPoint(x: c.x + r, y: c.y)
let glow = CGGradient(colorsSpace: cs, colors: [col(0xFFFFFF, 0.35), col(0xFFFFFF, 0)] as CFArray, locations: nil)!
ctx.drawRadialGradient(glow, startCenter: dp, startRadius: 0, endCenter: dp, endRadius: dr * 3, options: [])
ctx.addPath(CGPath(ellipseIn: CGRect(x: dp.x - dr, y: dp.y - dr, width: dr * 2, height: dr * 2), transform: nil))
ctx.setFillColor(col(0xFFFFFF)); ctx.fillPath()
ctx.restoreGState()
let img = ctx.makeImage()!
try! NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
