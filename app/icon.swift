// Copyright (c) 2026 Youngmin Kim
// SPDX-License-Identifier: MIT

// 앱 아이콘을 그린다 (ICN-Q1). 저장소 루트에서 실행:
//   swift app/icon.swift build/icon.iconset && iconutil -c icns build/icon.iconset -o app/icon.icns
// 좌표는 1024x1024, 왼쪽 위가 (0, 0). 바탕은 macOS 아이콘 격자(824x824, 모서리 185)에 맞춘다
import AppKit

func rgb(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func box(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// 모서리가 둥근 재생 삼각형. x는 왼쪽 변, y는 가운데
func triangle(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, r: CGFloat) -> CGPath {
    let p = CGMutablePath()
    let a = CGPoint(x: x, y: y - h / 2), b = CGPoint(x: x + w, y: y), d = CGPoint(x: x, y: y + h / 2)
    p.move(to: CGPoint(x: x, y: y))
    p.addArc(tangent1End: a, tangent2End: b, radius: r)
    p.addArc(tangent1End: b, tangent2End: d, radius: r)
    p.addArc(tangent1End: d, tangent2End: a, radius: r)
    p.closeSubpath()
    return p
}

func wave(_ x0: CGFloat, _ x1: CGFloat, _ y: CGFloat) -> CGPath {
    let p = CGMutablePath()
    p.addLines(between: (0...100).map { i in
        let t = CGFloat(i) / 100
        return CGPoint(x: x0 + (x1 - x0) * t, y: y - 24 * sin(t * 2 * .pi))
    })
    return p
}

func stroke(_ c: CGContext, _ path: CGPath, _ color: CGColor, _ width: CGFloat) {
    c.addPath(path); c.setStrokeColor(color); c.setLineWidth(width); c.setLineCap(.round); c.setLineJoin(.round); c.strokePath()
}

/// 글꼴 없이 선으로 그린 "자막". x, y는 왼쪽 위 획의 가운데. 너비는 h의 2.24배, 획은 0.155배
func word(_ c: CGContext, x: CGFloat, y: CGFloat, h: CGFloat, color: CGColor) {
    func at(_ px: CGFloat, _ py: CGFloat) -> CGPoint { CGPoint(x: x + px * h, y: y + py * h) }
    let p = CGMutablePath()
    func lines(_ points: CGPoint...) { p.addLines(between: points) }
    lines(at(0, 0.10), at(0.57, 0.10))  // 자
    p.move(to: at(0.285, 0.10)); p.addCurve(to: at(0, 0.84), control1: at(0.285, 0.46), control2: at(0.18, 0.70))
    p.move(to: at(0.27, 0.38)); p.addCurve(to: at(0.57, 0.84), control1: at(0.31, 0.60), control2: at(0.42, 0.74))
    lines(at(0.82, 0), at(0.82, 1)); lines(at(0.82, 0.46), at(1.00, 0.46))
    p.addRect(CGRect(origin: at(1.28, 0.03), size: CGSize(width: 0.50 * h, height: 0.42 * h)))  // 막
    lines(at(2.06, 0), at(2.06, 0.50)); lines(at(2.06, 0.25), at(2.24, 0.25))
    lines(at(1.40, 0.745), at(2.06, 0.745), at(2.06, 1.02))
    stroke(c, p, color, h * 0.155)
}

func draw(_ c: CGContext) {
    c.addPath(box(CGRect(x: 100, y: 100, width: 824, height: 824), radius: 185)); c.clip()
    let shade = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [rgb(0x6A5CFF), rgb(0x2A1B8F)] as CFArray, locations: nil)!
    c.drawLinearGradient(shade, start: CGPoint(x: 300, y: 100), end: CGPoint(x: 724, y: 924), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.addPath(triangle(x: 216, y: 382, w: 330, h: 380, r: 40)); c.setFillColor(rgb(0xFFFFFF)); c.fillPath()
    stroke(c, wave(562, 791, 270), rgb(0xA79EFF), 34)
    stroke(c, wave(606, 791, 382), rgb(0xFFFFFF), 34)
    stroke(c, wave(562, 791, 494), rgb(0xA79EFF), 34)
    c.addPath(box(CGRect(x: 216, y: 636, width: 592, height: 222), radius: 50)); c.setFillColor(rgb(0x120A4A, 0.85)); c.fillPath()
    word(c, x: 353, y: 676, h: 142, color: rgb(0xFFE45C))
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = points * scale
        let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.translateBy(x: 0, y: CGFloat(size)); c.scaleBy(x: CGFloat(size) / 1024, y: -CGFloat(size) / 1024)
        draw(c)
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try! NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
    }
}
