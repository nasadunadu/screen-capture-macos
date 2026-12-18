import CoreGraphics

enum ImageEffects {
    static func apply(to image: CGImage, options: ExportOptions) -> CGImage {
        let base = options.forceSRGB ? convertToSRGB(image) : image
        let w = CGFloat(base.width), h = CGFloat(base.height)
        // Clamp corner radius to half the shorter edge to prevent CGPath(roundedRect:) crash on thin crops.
        let radius = min(max(0, options.cornerRadius.isFinite ? options.cornerRadius : 0), min(w, h) / 2)
        let pad: CGFloat = options.shadowEnabled ? 28 : 0
        guard radius > 0 || options.shadowEnabled else { return base }

        let outW = Int(w + pad * 2), outH = Int(h + pad * 2)
        let colorSpace = base.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return base }

        let target = CGRect(x: pad, y: pad, width: w, height: h)
        let path = CGPath(roundedRect: target, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.saveGState()
        if options.shadowEnabled {
            ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 18, color: CGColor(gray: 0, alpha: 0.38))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        ctx.addPath(path)
        ctx.clip()
        ctx.draw(base, in: target)
        if options.shadowEnabled { ctx.endTransparencyLayer() }
        ctx.restoreGState()
        return ctx.makeImage() ?? base
    }

    /// Converts wide-gamut images (e.g. Display P3) to standard sRGB when cross-platform compatibility is requested.
    static func convertToSRGB(_ image: CGImage) -> CGImage {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return image }
        if image.colorSpace?.name == CGColorSpace.sRGB { return image }
        let hasAlpha = image.alphaInfo != .none && image.alphaInfo != .noneSkipFirst && image.alphaInfo != .noneSkipLast
        let bitmapInfo: UInt32 = hasAlpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        guard let ctx = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: srgb, bitmapInfo: bitmapInfo
        ) else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage() ?? image
    }

    /// Flattens transparency onto a white background before JPEG encoding to avoid black corners/halos.
    static func flattenOpaque(_ image: CGImage) -> CGImage {
        let alpha = image.alphaInfo
        guard alpha != .none, alpha != .noneSkipFirst, alpha != .noneSkipLast else { return image }
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return image }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage() ?? image
    }
}
