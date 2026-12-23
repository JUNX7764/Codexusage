import AppKit
import ImageIO

/// 将参考页内嵌的透明轮廓作为遮罩。边缘、玻璃高光和明暗两套颜色只算一次，
/// 之后只随主窗口的实际余量移动亮暗交界，普通刷新不重新生成图像。
private struct EmberGlass {
    private struct Pixel {
        let offset: Int
        let alpha: UInt8
        let height: Double
        let dark: SIMD3<Double>
        let change: SIMD3<Double>
        let heat: Double
    }

    private static let side = 288
    private let pixels: [Pixel]

    private static func clamp(_ t: Double) -> Double { min(1, max(0, t)) }
    private static func smooth(_ t: Double) -> Double {
        let x = clamp(t)
        return x * x * (3 - 2 * x)
    }

    init?() {
        guard let url = Bundle.main.url(forResource: "QuotaMark", withExtension: "png"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let n = Self.side
        var rgba = [UInt8](repeating: 0, count: n * n * 4)
        let ok = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let ctx = CGContext(data: bytes.baseAddress, width: n, height: n, bitsPerComponent: 8,
                bytesPerRow: n * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard ok else { return nil }
        let mask = stride(from: 3, to: rgba.count, by: 4).map { rgba[$0] }

        // 两遍距离变换，让透明轮廓内侧形成同宽的圆角截面。
        var distance = mask.map { $0 == 255 ? 99 : Double($0) / 255 }
        let interior = (n + 1)..<(n * (n - 1) - 1)
        let diagonal = sqrt(2.0)
        for i in interior where mask[i] != 0 {
            let axis = min(distance[i - 1], distance[i - n]) + 1
            let corner = min(distance[i - n - 1], distance[i - n + 1]) + diagonal
            distance[i] = min(distance[i], axis, corner)
        }
        for i in interior.reversed() where mask[i] != 0 {
            let axis = min(distance[i + 1], distance[i + n]) + 1
            let corner = min(distance[i + n - 1], distance[i + n + 1]) + diagonal
            distance[i] = min(distance[i], axis, corner)
        }
        let radius = Double(n) * 0.0274
        var surface = distance.map { d -> Double in
            let t = 1 - Self.clamp((d - 0.36) / radius)
            return sqrt(1 - t * t) * radius
        }
        for _ in 0..<3 {
            let base = surface
            for i in interior where mask[i] != 0 {
                surface[i] = (4 * base[i] + base[i-1] + base[i+1] + base[i-n] + base[i+n]) / 8
            }
        }
        var result: [Pixel] = []
        for i in interior where mask[i] != 0 {
            let u = (Double(i % n) / Double(n) - 0.5) / 0.83
            let v = (Double(i / n) / Double(n) - 0.5) / 0.825
            let dx = (surface[i-1] - surface[i+1]) * 0.64
            let dy = (surface[i-n] - surface[i+n]) * 0.64
            let z = 1 / sqrt(dx * dx + dy * dy + 1)
            let pixel = Self.shade(offset: i * 4, alpha: mask[i], u: u, v: v, x: dx * z, y: dy * z, z: z,
                                   edge: Self.clamp((distance[i] - 0.35) / radius))
            result.append(pixel)
        }
        guard !result.isEmpty else { return nil }
        pixels = result
    }

    private static func shade(offset: Int, alpha: UInt8, u: Double, v: Double, x: Double, y: Double,
                              z: Double, edge: Double) -> Pixel {
        func bell(_ value: Double, _ center: Double, _ sigma: Double) -> Double {
            let t = (value - center) / sigma
            return exp(-t * t)
        }
        let light = clamp(-0.43 * x - 0.76 * y + 0.53 * z)
        let shine = bell(y + 0.47 * x, -0.56, 0.145) * (0.44 + 0.56 * z) + 0.53 * bell(x - y * 0.38, 0.76, 0.08)
        let strip = bell(0.78 * x + 0.6 * y, 0.48, 0.125)
        let flare = bell(x * 0.53 + y * 0.85, 0.82, 0.14)
        let rim = bell(edge, 0.115, 0.075) * 56 + bell(edge, 0.025, 0.037) * 32
        let sky = light * 38 + shine * 75 + strip * 27 + rim
        let corner = clamp(0.48 - 0.68 * u - 0.55 * v)
        let smoked = 34 + z * 25 + sky * 0.65 + 12 * corner + 2 * sin(17 * u + 7 * v)
        let warm = clamp(0.32 + v * 0.63 + u * 0.32 + y * 0.53 + x * 0.21)
        let main = 140 + 67 * z + sky + corner * 27 + flare * 48 + 13 * sin(u * 10 + v * 7)
        let dark = SIMD3(smoked * 0.94 + 3, smoked * 0.96 + 1, smoked * 1.03 + 2)
        let lit = SIMD3(main + warm * 51 + 10, main + warm * 2 + 4, main - warm * 57 + 1)
        return Pixel(offset: offset, alpha: alpha, height: 0.5 - v + 0.095 * u - 0.09 * u * u,
                     dark: dark, change: lit - dark, heat: 25 + 58 * flare + 25 * warm)
    }

    func render(remaining: Int) -> NSImage? {
        let n = Self.side
        let p = Self.clamp(Double(remaining) / 100)
        let gain = Self.smooth(p / 0.045) * Self.smooth((1 - p) / 0.045)
        let line = p + 0.06 * (Self.smooth((p - 0.92) / 0.08) - Self.smooth((0.08 - p) / 0.08))
        var bytes = [UInt8](repeating: 0, count: n * n * 4)
        for pixel in pixels {
            let d = line - pixel.height
            let light = Self.smooth(0.5 + d / 0.095)
            let edge = Self.clamp(1 - abs(d) / 0.038)
            let falloff = Self.clamp(1 - abs(d) / 0.138)
            let glow = falloff * falloff * gain
            let warm = glow * pixel.heat + edge * gain * 95
            let tint = SIMD3(warm * 1.7, warm * 0.69, warm * 0.09 - glow * 39)
            let rgb = pixel.dark + pixel.change * light + tint
            for c in 0..<3 {
                bytes[pixel.offset + c] = UInt8(min(255, max(0, rgb[c])) * Double(pixel.alpha) / 255)
            }
            bytes[pixel.offset + 3] = pixel.alpha
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: .init(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: n, height: n))
    }
}

@MainActor
enum EmberMark {
    private static let glass = EmberGlass()
    private static let cache: NSCache<NSNumber, NSImage> = {
        let cache = NSCache<NSNumber, NSImage>()
        cache.countLimit = 4
        return cache
    }()

    static func image(remaining: Int) -> NSImage? {
        let key = NSNumber(value: remaining)
        if let value = cache.object(forKey: key) { return value }
        guard let value = glass?.render(remaining: remaining) else { return nil }
        cache.setObject(value, forKey: key)
        return value
    }
}
