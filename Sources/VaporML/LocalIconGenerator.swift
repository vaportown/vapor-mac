// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreGraphics
import Foundation
import ImageIO
import VaporMacCore

/// Session micro-icon engine (`PrismML Bonsai Image 4B` 1-bit MLX + Instant Procedural Euler-Clothoid Icon).
///
/// Immediately renders crisp, deterministic `128×128` CoreGraphics anti-aliased Obsidian (`#141414`) +
/// 6-slot OKLCH geometric / Euler-spiral clothoid PNGs (`~2–4 KB`, SHA-256 addressed in `ModelArtifactStore`)
/// before `Bonsai Image 4B` weights finish downloading, and seamlessly upgrades untouched procedural icons
/// when `Bonsai` becomes available.
public final class LocalIconGenerator: @unchecked Sendable {
    public static let shared = LocalIconGenerator()

    public struct GeneratedIcon: Equatable, Sendable {
        public let sha256: String
        public let pngData: Data
        public let width: Int
        public let height: Int
        public let generator: String
    }

    private struct UntouchedProceduralRecord: Sendable {
        let request: MLIconRequest
        var currentSha256: String
    }

    private let lock = NSLock()
    private let store: ModelArtifactStore
    private let bonsaiSynthesizer: (@Sendable (MLIconRequest) -> Data?)?
    private var untouchedProceduralIcons: [String: UntouchedProceduralRecord] = [:]

    public init(
        store: ModelArtifactStore = .shared,
        bonsaiSynthesizer: (@Sendable (MLIconRequest) -> Data?)? = nil
    ) {
        self.store = store
        self.bonsaiSynthesizer = bonsaiSynthesizer
    }

    public var isBonsaiReady: Bool {
        bonsaiSynthesizer != nil
    }

    /// Generates (or returns cached) `128×128` PNG icon and persists it by SHA-256 in `ModelArtifactStore`.
    public func generate(_ request: MLIconRequest) throws -> GeneratedIcon {
        let size = max(32, min(request.sizePx, 256))

        if let customBonsai = bonsaiSynthesizer?(request) {
            let sha = try store.storeBlob(customBonsai)
            lock.lock()
            untouchedProceduralIcons.removeValue(forKey: request.seedKey)
            lock.unlock()
            return GeneratedIcon(
                sha256: sha,
                pngData: customBonsai,
                width: size,
                height: size,
                generator: "bonsai-4b"
            )
        }

        let png = Self.renderProceduralClothoidPNG(
            seedKey: "\(request.seedKey):\(request.prompt)",
            providerSlot: request.providerSlot,
            sizePx: size
        )
        let sha = try store.storeBlob(png)
        lock.lock()
        untouchedProceduralIcons[request.seedKey] = UntouchedProceduralRecord(
            request: request,
            currentSha256: sha
        )
        lock.unlock()

        return GeneratedIcon(
            sha256: sha,
            pngData: png,
            width: size,
            height: size,
            generator: "procedural-clothoid"
        )
    }

    public func generateResponse(_ request: MLIconRequest) throws -> MLIconResponse {
        let icon = try generate(request)
        return MLIconResponse(
            sha256: icon.sha256,
            pngBase64: icon.pngData.base64EncodedString(),
            width: icon.width,
            height: icon.height,
            generator: icon.generator
        )
    }

    /// Marks a procedural icon as user-pinned so automatic Bonsai background upgrades leave it untouched.
    public func markIconPinned(seedKey: String) {
        lock.lock()
        untouchedProceduralIcons.removeValue(forKey: seedKey)
        lock.unlock()
    }

    /// Upgrades all untouched procedural icons to `Bonsai Image 4B` once weights/synthesizer become ready.
    /// Returns `[seedKey: newSha256]`.
    public func upgradeUntouchedProceduralIconsIfReady(
        using synthesizer: (@Sendable (MLIconRequest) -> Data?)? = nil
    ) throws -> [String: String] {
        let activeSynth = synthesizer ?? bonsaiSynthesizer
        guard let activeSynth else { return [:] }

        lock.lock()
        let pending = untouchedProceduralIcons
        lock.unlock()

        var upgraded: [String: String] = [:]
        for (seedKey, record) in pending {
            guard let bonsaiPNG = activeSynth(record.request) else { continue }
            let newSha = try store.storeBlob(bonsaiPNG)
            upgraded[seedKey] = newSha
            lock.lock()
            untouchedProceduralIcons.removeValue(forKey: seedKey)
            lock.unlock()
        }
        return upgraded
    }

    // MARK: - Deterministic 128×128 Obsidian + OKLCH Euler-Clothoid Renderer

    /// Renders a crisp anti-aliased `sizePx × sizePx` PNG on `#141414` obsidian with the 6-slot OKLCH
    /// perceptual palette and an integrated Euler-clothoid curve (`theta(s) = a*s + b*s^2`).
    public static func renderProceduralClothoidPNG(
        seedKey: String,
        providerSlot: Int = 1,
        sizePx: Int = 128
    ) -> Data {
        let dim = max(16, sizePx)
        let hash = fnv1a64(seedKey)
        let primaryRGB = paletteRGB(slot: providerSlot, seed: hash)
        let accentRGB = paletteRGB(slot: ((providerSlot % 6) + 1), seed: hash >> 17)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: dim,
            height: dim,
            bitsPerComponent: 8,
            bytesPerRow: dim * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return Data()
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        let w = CGFloat(dim)

        // 1. Deep Obsidian background (`#141414`)
        ctx.setFillColor(red: 0.078, green: 0.078, blue: 0.078, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: w))

        // 2. Subtle architectural radial glow in provider hue
        let glowAlpha: CGFloat = 0.20
        ctx.setFillColor(red: primaryRGB.0, green: primaryRGB.1, blue: primaryRGB.2, alpha: glowAlpha)
        let orbRadius = w * (0.28 + CGFloat(hash & 0xFF) / 255.0 * 0.12)
        let orbCenter = CGPoint(
            x: w * (0.38 + CGFloat((hash >> 8) & 0x3F) / 63.0 * 0.24),
            y: w * (0.38 + CGFloat((hash >> 14) & 0x3F) / 63.0 * 0.24)
        )
        ctx.fillEllipse(
            in: CGRect(
                x: orbCenter.x - orbRadius,
                y: orbCenter.y - orbRadius,
                width: orbRadius * 2,
                height: orbRadius * 2
            )
        )

        // 3. Precision Swiss-grid concentric ring / polygon motif
        let symmetry = 3 + Int((hash >> 20) % 4) // 3..6 fold symmetry
        let baseAngle = Double((hash >> 24) & 0xFF) / 255.0 * (.pi * 2.0)
        ctx.setStrokeColor(red: accentRGB.0, green: accentRGB.1, blue: accentRGB.2, alpha: 0.42)
        ctx.setLineWidth(max(1.25, w * 0.014))

        let polyRadius = w * 0.34
        ctx.beginPath()
        for k in 0...symmetry {
            let angle = baseAngle + (Double(k) / Double(symmetry)) * (.pi * 2.0)
            let pt = CGPoint(
                x: w * 0.5 + CGFloat(cos(angle)) * polyRadius,
                y: w * 0.5 + CGFloat(sin(angle)) * polyRadius
            )
            if k == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
        }
        ctx.strokePath()

        // 4. Euler-Clothoid spiral ribbon (`dtheta/ds = k0 + k1 * s`)
        let steps = 72
        let stepLen = Double(w) * 0.0115
        let k0 = (Double((hash >> 32) & 0xFF) / 255.0 - 0.5) * 0.16
        let k1 = (0.0045 + Double((hash >> 40) & 0xFF) / 255.0 * 0.0065) * (((hash >> 48) & 1) == 0 ? 1.0 : -1.0)

        for branch in 0..<2 {
            let sign = branch == 0 ? 1.0 : -1.0
            var x = Double(w) * 0.5
            var y = Double(w) * 0.5
            var theta = baseAngle + (branch == 0 ? 0.0 : .pi)

            ctx.beginPath()
            ctx.move(to: CGPoint(x: x, y: y))
            for i in 1...steps {
                let s = Double(i) * sign
                theta += (k0 + k1 * s) * 1.35
                x += cos(theta) * stepLen
                y += sin(theta) * stepLen
                let clampedX = min(max(Double(w) * 0.12, x), Double(w) * 0.88)
                let clampedY = min(max(Double(w) * 0.12, y), Double(w) * 0.88)
                ctx.addLine(to: CGPoint(x: clampedX, y: clampedY))
            }
            ctx.setStrokeColor(red: primaryRGB.0, green: primaryRGB.1, blue: primaryRGB.2, alpha: 0.95)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.setLineWidth(max(2.2, w * 0.032))
            ctx.strokePath()
        }

        // 5. Crisp warm paper-white (`#f2f2f0`) anchor node & subtle inner rim
        let anchorR = max(2.5, w * 0.042)
        ctx.setFillColor(red: 0.949, green: 0.949, blue: 0.941, alpha: 0.96)
        ctx.fillEllipse(in: CGRect(x: w * 0.5 - anchorR, y: w * 0.5 - anchorR, width: anchorR * 2, height: anchorR * 2))

        ctx.setStrokeColor(red: 0.949, green: 0.949, blue: 0.941, alpha: 0.14)
        ctx.setLineWidth(1.0)
        ctx.stroke(CGRect(x: 0.5, y: 0.5, width: w - 1.0, height: w - 1.0))

        guard let cgImage = ctx.makeImage() else { return Data() }
        let mutableData = CFDataCreateMutable(nil, 0)!
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            "public.png" as CFString,
            1,
            nil
        ) else {
            return Data()
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return Data() }
        return mutableData as Data
    }

    private static func fnv1a64(_ text: String) -> UInt64 {
        var h: UInt64 = 14_695_981_039_346_656_037
        for b in text.utf8 {
            h ^= UInt64(b)
            h &*= 1_099_511_628_211
        }
        return h
    }

    private static func paletteRGB(slot: Int, seed: UInt64) -> (CGFloat, CGFloat, CGFloat) {
        let normalizedSlot = ((slot - 1) % 6 + 6) % 6 + 1
        let base: (CGFloat, CGFloat, CGFloat) = switch normalizedSlot {
        case 1: (0.898, 0.482, 0.306) // Claude terracotta (#e57b4e)
        case 2: (0.220, 0.741, 0.973) // Codex glacier cyan (#38bdf8)
        case 3: (0.580, 0.510, 1.000) // Antigravity iris-violet (#9482ff)
        case 4: (0.910, 0.475, 0.847) // Slot 4 rose-orchid (#e879d8)
        case 5: (0.722, 0.847, 0.306) // Slot 5 citron-chartreuse (#b8d84e)
        default: (0.176, 0.831, 0.749) // Slot 6 seafoam aqua (#2dd4bf)
        }
        let jitter = (CGFloat(seed & 0x1F) / 31.0 - 0.5) * 0.06
        return (
            min(1, max(0, base.0 + jitter)),
            min(1, max(0, base.1 - jitter * 0.5)),
            min(1, max(0, base.2 + jitter * 0.5))
        )
    }
}
