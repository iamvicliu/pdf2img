import AppKit
import CoreGraphics
import Foundation

let outPath = CommandLine.arguments.dropFirst().first ?? "AppIcon.png"
let size: CGFloat = 512
let scale: CGFloat = size / 256.0

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(size),
    pixelsHigh: Int(size),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
)!

NSGraphicsContext.saveGraphicsState()
let ctx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = ctx
let cg = ctx.cgContext
cg.scaleBy(x: scale, y: scale)

let canvas = CGRect(x: 0, y: 0, width: 256, height: 256)
cg.clear(canvas)

// 1. 经典鲜红折角文档主体（与系统 PDF 图标同款视觉轮廓，16px 下极度醒目）
let left: CGFloat = 34
let right: CGFloat = 222
let bottom: CGFloat = 18
let top: CGFloat = 238
let radius: CGFloat = 28
let fold: CGFloat = 62

let docPath = NSBezierPath()
docPath.move(to: NSPoint(x: left + radius, y: top))
docPath.line(to: NSPoint(x: right - fold, y: top))
docPath.line(to: NSPoint(x: right, y: top - fold))
docPath.line(to: NSPoint(x: right, y: bottom + radius))
docPath.appendArc(from: NSPoint(x: right, y: bottom), to: NSPoint(x: right - radius, y: bottom), radius: radius)
docPath.line(to: NSPoint(x: left + radius, y: bottom))
docPath.appendArc(from: NSPoint(x: left, y: bottom), to: NSPoint(x: left, y: bottom + radius), radius: radius)
docPath.line(to: NSPoint(x: left, y: top - radius))
docPath.appendArc(from: NSPoint(x: left, y: top), to: NSPoint(x: left + radius, y: top), radius: radius)
docPath.close()

// 鲜亮纯红微渐变（#FA4B43 → #E52E28）
let redGrad = NSGradient(colors: [
    NSColor(calibratedRed: 0.98, green: 0.29, blue: 0.26, alpha: 1.0),
    NSColor(calibratedRed: 0.90, green: 0.18, blue: 0.16, alpha: 1.0),
])!
redGrad.draw(in: docPath, angle: -90)

// 2. 右上角浅红折角（营造经典纸张折叠立体感）
let foldPath = NSBezierPath()
foldPath.move(to: NSPoint(x: right - fold, y: top))
foldPath.line(to: NSPoint(x: right - fold, y: top - fold + 14))
foldPath.appendArc(
    from: NSPoint(x: right - fold, y: top - fold),
    to: NSPoint(x: right - fold + 14, y: top - fold),
    radius: 14
)
foldPath.line(to: NSPoint(x: right, y: top - fold))
foldPath.close()
NSColor.white.withAlphaComponent(0.36).setFill()
foldPath.fill()

// 3. 中央极简纯白图片符号（高对比、粗轮廓，16px 菜单里依然锐利清晰）
let frameRect = CGRect(x: 68, y: 54, width: 120, height: 96)
let framePath = NSBezierPath(roundedRect: frameRect, xRadius: 16, yRadius: 16)
NSColor.white.setStroke()
framePath.lineWidth = 14
framePath.stroke()

// 内部山峰（纯白实心）
let mtn = NSBezierPath()
mtn.move(to: NSPoint(x: frameRect.minX + 12, y: frameRect.minY + 12))
mtn.line(to: NSPoint(x: frameRect.minX + 44, y: frameRect.minY + 52))
mtn.line(to: NSPoint(x: frameRect.minX + 68, y: frameRect.minY + 30))
mtn.line(to: NSPoint(x: frameRect.minX + 90, y: frameRect.minY + 60))
mtn.line(to: NSPoint(x: frameRect.maxX - 12, y: frameRect.minY + 12))
mtn.close()
NSColor.white.setFill()
mtn.fill()

// 太阳圆点（纯白实心）
let sun = NSBezierPath(ovalIn: NSRect(x: frameRect.minX + 20, y: frameRect.maxY - 36, width: 18, height: 18))
NSColor.white.setFill()
sun.fill()

NSGraphicsContext.restoreGraphicsState()

let pngData = rep.representation(using: .png, properties: [:])!
try pngData.write(to: URL(fileURLWithPath: outPath))
print("ICON_GENERATED:", outPath, pngData.count, "bytes")
