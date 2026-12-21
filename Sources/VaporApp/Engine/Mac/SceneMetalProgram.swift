// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Metal

/// The first window can appear while the GPU prepares its pipeline. All
/// windows share one program and submit to the same ordered command queue.
struct SceneMetalProgram: Sendable {
    let device: MTLDevice
    let pipeline: MTLRenderPipelineState
    let queue: MTLCommandQueue
    let capacity = DispatchSemaphore(value: 3)

    static let shared = Task.detached(priority: .utility) { prepare() }

    private static func prepare() -> Self? {
        autoreleasepool {
            guard let device = MTLCreateSystemDefaultDevice(),
                  let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: shader, options: nil),
                  let vertex = library.makeFunction(name: "textVertex"),
                  let fragment = library.makeFunction(name: "textFragment") else { return nil }
            let recipe = MTLRenderPipelineDescriptor()
            recipe.label = "Vapor visible text"
            recipe.vertexFunction = vertex
            recipe.fragmentFunction = fragment
            let color = recipe.colorAttachments[0]!
            color.pixelFormat = .bgra8Unorm
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .one
            color.sourceAlphaBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            guard let state = try? device.makeRenderPipelineState(descriptor: recipe) else { return nil }
            return Self(device: device, pipeline: state, queue: queue)
        }
    }

    // Each quad covers a whole number of device pixels. A read at the
    // center of a texel needs no filtering and no padding from another run.
    // Compiled once off the main actor, including in command-line builds.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Tile {
        float4 position;
        float4 source;
    };

    struct Out {
        float4 position [[position]];
        float2 texel;
    };

    vertex Out textVertex(uint v [[vertex_id]], uint id [[instance_id]],
                          device const Tile *tiles [[buffer(0)]],
                          constant float2 &canvas [[buffer(1)]]) {
        const Tile tile = tiles[id];
        const float2 corner = float2(float(v & 1), float(v >> 1));
        const float2 pixel = mix(tile.position.xy, tile.position.zw, corner);
        const float2 ndc = pixel / canvas * float2(2.0, -2.0) + float2(-1.0, 1.0);
        return { float4(ndc, 0.0, 1.0), mix(tile.source.xy, tile.source.zw, corner) };
    }

    fragment half4 textFragment(Out p [[stage_in]], texture2d<half, access::read> atlas [[texture(0)]]) {
        return atlas.read(uint2(p.texel));
    }
    """
}
