// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Metal
import QuartzCore

/// One page of visible line images. Replacements go through the same queue
/// as draws. The CPU never overwrites pixels that a submitted frame can read.
@MainActor
final class SceneMetalPass {
    private typealias Atlas = SceneMetalLine.Atlas
    private var atlas = Atlas()
    private var sheet: MTLTexture?
    private let space = CGColorSpace(name: CGColorSpace.sRGB)
    private let program: SceneMetalProgram
    // Hold a line for precisely as long as its allocation. Its object address
    // cannot identify a newly allocated line while it is in the index.
    private var runs: [ObjectIdentifier: SceneMetalLine] = [:]
    private(set) var latest: Cost?
    private var serial: UInt64 = 0
    var onFailure: (() -> Void)?

    struct Cost: Sendable {
        let lines: Int
        let uploads: Int
        let uploadBytes: Int
        let atlasBytes: Int
        let submitted: CFTimeInterval
        let scheduled: CFTimeInterval
    }

    init(program: SceneMetalProgram) { self.program = program }

    func discard() {
        atlas = Atlas()
        sheet = nil
        runs.removeAll()
        latest = nil
        serial &+= 1
    }

    private func allocate(_ extent: Atlas.Extent) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: extent.width, height: extent.height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .private
        return program.device.makeTexture(descriptor: descriptor)
    }

    private func upload(_ plan: Atlas.Plan, from next: [ObjectIdentifier: SceneMetalLine],
                        to sheet: MTLTexture, using commands: MTLCommandBuffer) -> Int? {
        guard !plan.uploads.isEmpty else { return 0 }
        var size = 0
        for key in plan.uploads {
            guard let line = next[key] else { return nil }
            size += line.byteCount
        }
        guard let space, size <= 24 * 1024 * 1024,
              let pixels = program.device.makeBuffer(length: size, options: .storageModeShared),
              let copy = commands.makeBlitCommandEncoder() else { return nil }
        defer { copy.endEncoding() }
        var offset = 0
        for key in plan.uploads {
            guard let line = next[key], let cell = plan.cells[key],
                  line.write(into: pixels.contents().advanced(by: offset), colorSpace: space) else { return nil }
            let dimensions = MTLSize(width: cell.extent.width, height: cell.extent.height, depth: 1)
            copy.copy(from: pixels, sourceOffset: offset, sourceBytesPerRow: line.stride, sourceBytesPerImage: 0,
                      sourceSize: dimensions, to: sheet, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: cell.x, y: cell.y, z: 0))
            offset += line.byteCount
        }
        return size
    }

    /// The same shader, atlas, scale and clip run in the mounted display
    /// and in headless texture tests. A miss leaves all native ink visible.
    @discardableResult
    func submit(_ lines: [SceneMetalLine], to target: MTLTexture, drawable: CAMetalDrawable? = nil,
                presented: (@Sendable (CFTimeInterval) -> Void)? = nil) -> MTLCommandBuffer? {
        guard !lines.isEmpty, lines.count <= 4096, target.pixelFormat == .bgra8Unorm,
              target.device === program.device, program.capacity.wait(timeout: .now()) == .success else { return nil }
        var submitted = false
        defer { if !submitted { program.capacity.signal() } }
        var next: [ObjectIdentifier: SceneMetalLine] = [:]
        next.reserveCapacity(lines.count)
        var index = atlas
        var repaint = Set<ObjectIdentifier>()
        for line in lines {
            guard next.updateValue(line, forKey: line.key) == nil else { return nil }
            if let old = runs[line.key], !line.sameInk(as: old) { repaint.insert(line.key) }
        }
        guard let plan = index.plan(lines.map(\.item), repaint: repaint),
              let commands = program.queue.makeCommandBuffer() else { return nil }
        let texture: MTLTexture
        if let sheet, atlas.sheet == plan.sheet {
            texture = sheet
        } else {
            guard let page = allocate(plan.sheet), plan.uploads.count == lines.count else { return nil }
            texture = page
        }
        let canvas = CGSize(width: target.width, height: target.height)
        let size = CGSize(width: texture.width, height: texture.height)
        var tiles: [SceneTile] = []
        tiles.reserveCapacity(lines.count)
        for line in lines {
            guard let cell = plan.cells[line.key] else { return nil }
            if let instance = line.tile(cell, viewport: canvas, sheet: size) { tiles.append(instance) }
        }
        guard !tiles.isEmpty, let bytes = upload(plan, from: next, to: texture, using: commands) else { return nil }
        // Bind small draw lists directly. Metal copies the transient bytes
        // before this array goes away. Larger lists own a submission buffer.
        var instances: MTLBuffer?
        if tiles.count * MemoryLayout<SceneTile>.stride >= 4096 {
            instances = tiles.withUnsafeBytes { raw in
                raw.baseAddress.flatMap {
                    program.device.makeBuffer(bytes: $0, length: raw.count, options: .storageModeShared)
                }
            }
            guard instances != nil else { return nil }
        }
        let pass = MTLRenderPassDescriptor()
        let color = pass.colorAttachments[0]!
        color.texture = target
        color.loadAction = .clear
        color.clearColor = MTLClearColorMake(0, 0, 0, 0)
        color.storeAction = .store
        guard let drawing = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        var viewport = SIMD2(Float(target.width), Float(target.height))
        drawing.setRenderPipelineState(program.pipeline)
        if let instances {
            drawing.setVertexBuffer(instances, offset: 0, index: 0)
        } else {
            tiles.withUnsafeBytes { raw in
                drawing.setVertexBytes(raw.baseAddress!, length: raw.count, index: 0)
            }
        }
        drawing.setVertexBytes(&viewport, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
        drawing.setFragmentTexture(texture, index: 0)
        drawing.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: tiles.count)
        drawing.endEncoding()
        let epoch = serial
        let capacity = program.capacity
        commands.addCompletedHandler { [weak self] completed in
            capacity.signal()
            guard completed.status == .error else { return }
            Task { @MainActor [weak self] in
                guard let self, self.serial == epoch else { return }
                self.discard()
                self.onFailure?()
            }
        }
        // A transaction-backed drawable must be presented on this thread,
        // after scheduling. A busy queue cannot hold up the event loop.
        let ready = drawable == nil ? nil : DispatchSemaphore(value: 0)
        if let ready { commands.addScheduledHandler { _ in ready.signal() } }
        if let drawable, let presented {
            drawable.addPresentedHandler { frame in presented(frame.presentedTime) }
        }
        let start = CACurrentMediaTime()
        submitted = true
        commands.commit()
        if let drawable, let ready {
            guard ready.wait(timeout: .now() + .microseconds(500)) == .success, commands.status != .error else {
                // A late command can still write the atlas. Retire the page
                // and leave this frame's text in the native layer tree.
                discard()
                return nil
            }
            drawable.present()
        }
        latest = Cost(lines: tiles.count, uploads: plan.uploads.count, uploadBytes: bytes,
                      atlasBytes: texture.width * texture.height * 4, submitted: start, scheduled: CACurrentMediaTime())
        sheet = texture
        runs = next
        atlas = index
        return commands
    }
}
