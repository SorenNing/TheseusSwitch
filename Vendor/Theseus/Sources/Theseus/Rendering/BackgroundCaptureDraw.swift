import Metal
import UIKit
import QuartzCore

/// Captures with `layer.render(in:)` into a reused bitmap, copied into one of
/// three textures so a frame still on the GPU never sees the next one's pixels.
final class BackgroundCaptureDraw {

    private final class CaptureResources {
        let width: Int
        let height: Int
        let byteCost: Int
        let context: CGContext
        let textures: [MTLTexture]
        var textureIndex = 0
        var lastUsed: UInt64

        init?(device: MTLDevice, width: Int, height: Int, colorSpace: CGColorSpace, lastUsed: UInt64) {
            let (pixels, pixelsOverflow) = width.multipliedReportingOverflow(by: height)
            let (byteCost, bytesOverflow) = pixels.multipliedReportingOverflow(by: 16)
            guard !pixelsOverflow, !bytesOverflow else { return nil }
            guard let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            ) else { return nil }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            descriptor.usage = .shaderRead
            descriptor.storageMode = .shared
            var textures: [MTLTexture] = []
            for _ in 0..<3 {
                guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
                textures.append(texture)
            }
            self.width = width
            self.height = height
            self.byteCost = byteCost
            self.context = context
            self.textures = textures
            self.lastUsed = lastUsed
        }
    }

    private let device: MTLDevice
    private var resources: [CaptureResources] = []
    private var resourceClock: UInt64 = 0
    private let maxCachedSizes = 3
    private let maxCachedBytes = 32 * 1024 * 1024
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    init(device: MTLDevice) {
        self.device = device
    }

    deinit {
        invalidate()
    }

    func captureTexture(
        from sourceView: UIView,
        region: CGRect,
        scale: CGFloat = 1.0,
        excludedViews: [UIView] = [],
        backingColor: CGColor? = nil
    ) -> (texture: MTLTexture, meanColor: CaptureColor)? {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let hiddenStates = excludedViews.map { $0.isHidden }
        excludedViews.forEach { $0.isHidden = true }

        // Must follow the exclusion hiding above so excluded subtrees are skipped.
        var compensation: [CaptureCompensation.Entry] = []
        UIView.performWithoutAnimation {
            compensation = CaptureCompensation.begin(in: sourceView, region: region)
        }

        defer {
            UIView.performWithoutAnimation { CaptureCompensation.end(compensation) }
            for (view, wasHidden) in zip(excludedViews, hiddenStates) {
                view.isHidden = wasHidden
            }
        }

        let screenScale = sourceView.window?.screen.scale ?? UIScreen.main.scale
        let effectiveScale = screenScale * scale
        let width = Int(ceil(region.width * effectiveScale - 0.001))
        let height = Int(ceil(region.height * effectiveScale - 0.001))
        guard width > 0, height > 0 else { return nil }

        resourceClock &+= 1
        let capture: CaptureResources
        if let cached = resources.first(where: { $0.width == width && $0.height == height }) {
            cached.lastUsed = resourceClock
            capture = cached
        } else {
            guard let created = CaptureResources(device: device, width: width, height: height,
                                                 colorSpace: colorSpace, lastUsed: resourceClock) else { return nil }
            if created.byteCost <= maxCachedBytes {
                while !resources.isEmpty,
                      resources.count >= maxCachedSizes || resources.reduce(0, { $0 + $1.byteCost }) > maxCachedBytes - created.byteCost {
                    guard let oldest = resources.indices.min(by: { resources[$0].lastUsed < resources[$1].lastUsed }) else { break }
                    resources.remove(at: oldest)
                }
                resources.append(created)
            }
            // Oversized captures remain usable for this frame but are not retained.
            capture = created
        }
        let ctx = capture.context
        guard let data = ctx.data else { return nil }

        ctx.saveGState()
        let pixelRect = CGRect(x: 0, y: 0, width: width, height: height)
        if let backingColor = backingColor {
            ctx.setFillColor(backingColor)
            ctx.fill(pixelRect)
        } else {
            ctx.clear(pixelRect)
        }
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: effectiveScale, y: -effectiveScale)
        ctx.translateBy(x: -region.origin.x, y: -region.origin.y)

        // layer.render(in:), not drawHierarchy: drawHierarchy snapshots the screen,
        // including this glass's own last frame, and feeds the glass back into itself.
        UIGraphicsPushContext(ctx)
        sourceView.layer.render(in: ctx)
        UIGraphicsPopContext()
        ctx.restoreGState()
        CaptureEdges.extend(
            data,
            width: width,
            height: height,
            bytesPerRow: ctx.bytesPerRow,
            region: region,
            visible: CaptureEdges.visibleBounds(of: sourceView),
            scale: effectiveScale
        )

        capture.textureIndex = (capture.textureIndex + 1) % capture.textures.count
        let texture = capture.textures[capture.textureIndex]
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data, bytesPerRow: ctx.bytesPerRow)
        return (texture, Self.meanColor(of: data, width: width, height: height, bytesPerRow: ctx.bytesPerRow))
    }

    /// Premultiplied average over a 16 x 16 grid of samples.
    static func meanColor(of data: UnsafeMutableRawPointer, width: Int, height: Int, bytesPerRow: Int) -> CaptureColor {
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var red = 0, green = 0, blue = 0, count = 0
        for row in 0..<16 {
            let y = min(height - 1, (row * 2 + 1) * height / 32)
            for column in 0..<16 {
                let x = min(width - 1, (column * 2 + 1) * width / 32)
                let offset = y * bytesPerRow + x * 4
                blue += Int(pixels[offset])
                green += Int(pixels[offset + 1])
                red += Int(pixels[offset + 2])
                count += 1
            }
        }
        let scale = CGFloat(count) * 255
        return CaptureColor(red: CGFloat(red) / scale, green: CGFloat(green) / scale, blue: CGFloat(blue) / scale)
    }

    func invalidate() {
        resources.removeAll()
        resourceClock = 0
    }
}
