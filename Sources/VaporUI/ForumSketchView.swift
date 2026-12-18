// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// Only the bounded Vapor sketch profile can create drawing primitives.
/// Preserve all other diagram source as selectable, inert text.
// spec[impl summary.media.render]
package struct AttachmentDiagram: View {
    let source: String
    let sketch: ForumSketch?

    package init(source: String) {
        self.source = source
        sketch = ForumSketch.read(source)
    }

    package var body: some View {
        if let sketch {
            ForumSketchView(sketch: sketch, source: source).id(Data(source.utf8))
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Diagram source").font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
                Text(verbatim: source).font(VaporFont.code(12)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("vapor.diagram.source")
        }
    }
}

/// Keep the description next to the drawing, including when the source is open.
// spec[impl forum.page.diagrams]
struct ForumSketchView: View {
    let sketch: ForumSketch
    let source: String
    @State private var expanded = false
    @State private var showSource = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            #if os(iOS)
            // Keep Drawing within reach when the authored source is several screens long.
            controls
            description
            #endif
            if showSource {
                Text(verbatim: source).font(VaporFont.code(12)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vapor.sketch.json")
            } else if expanded {
                ScrollView([.horizontal, .vertical]) {
                    drawing.frame(width: min(3072, sketch.width), height: min(3072, sketch.height))
                }
                .frame(height: min(sketch.height, 380))
            } else {
                drawing.aspectRatio(sketch.width / sketch.height, contentMode: .fit).frame(maxHeight: 360)
            }
            #if !os(iOS)
            description
            controls
            #endif
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 8))
    }

    private var description: some View {
        Text(verbatim: sketch.ariaLabel)
            .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.secondaryInk)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("vapor.sketch.description")
    }

    private var controls: some View {
        HStack(spacing: 8) {
            if !showSource {
                Button(expanded ? "Fit drawing" : "Enlarge") { expanded.toggle() }
                    .accessibilityIdentifier("vapor.sketch.zoom")
            }
            Button(showSource ? "Drawing" : "Source") { showSource.toggle() }
                .accessibilityIdentifier("vapor.sketch.source")
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
    }

    private var drawing: some View {
        Canvas { context, size in
            let factor = min(size.width / sketch.width, size.height / sketch.height)
            context.translateBy(x: (size.width - factor * sketch.width) / 2, y: (size.height - factor * sketch.height) / 2)
            context.scaleBy(x: factor, y: factor)
            for item in sketch.items { paint(item, in: &context) }
        }
        .clipped().accessibilityHidden(true)
    }

    private func pen(_ color: ForumSketch.Pen?) -> Color {
        let dark = scheme == .dark
        let rgb: Int = switch color ?? .ink {
        case .ink: dark ? 0xF2F2F0 : 0x1D1D1D
        case .blue: dark ? 0x91A5FF : 0x4465E9
        case .purple: dark ? 0xDA97FA : 0xAE3EC9
        case .orange: dark ? 0xFFA16C : 0xE16919
        }
        return Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    private func paint(_ item: ForumSketch.Item, in context: inout GraphicsContext) {
        let ink = GraphicsContext.Shading.color(pen(item.color))
        if item.kind == .arrow {
            arrow(item, ink: ink, in: &context)
            return
        }
        let rect = CGRect(x: item.x ?? 0, y: item.y ?? 0, width: item.drawnWidth, height: item.drawnHeight)
        if item.kind != .label {
            for index in (0..<(item.copies ?? 1)).reversed() {
                let layer = rect.offsetBy(dx: CGFloat(-19 * index), dy: CGFloat(16 * index))
                let radius = item.kind == .pill ? layer.height / 2 : min(18, layer.height / 8)
                let border = Path(roundedRect: layer, cornerRadius: radius)
                context.fill(border, with: .color(VaporTheme.fieldBg))
                context.stroke(border, with: ink, style: StrokeStyle(lineWidth: 6, lineJoin: .round))
            }
        }
        guard let label = item.text else { return }
        let font = Font.system(size: item.size ?? 36, weight: .medium, design: item.font == .mono ? .monospaced : .rounded)
        let text = context.resolve(Text(verbatim: label).font(font).foregroundStyle(pen(item.color)))
        let extent = text.measure(in: CGSize(width: 100_000, height: 100_000))
        let scale = item.kind == .label ? 1 : max(0, min(1, (rect.width - 12) / max(1, extent.width),
                                                           (rect.height - 8) / max(1, extent.height)))
        let anchor: UnitPoint = switch item.align {
        case .start: .leading
        case .end: .trailing
        default: .center
        }
        var caption = context
        caption.translateBy(x: rect.midX, y: rect.midY)
        caption.scaleBy(x: scale, y: scale)
        caption.draw(text, at: .zero, anchor: anchor)
    }

    private func arrow(_ item: ForumSketch.Item, ink: GraphicsContext.Shading, in context: inout GraphicsContext) {
        guard let points = item.points?.map({ CGPoint(x: $0[0], y: $0[1]) }),
              let start = points.first, let end = points.last else { return }
        var path = Path()
        path.move(to: start)
        switch points.count {
        case 2: path.addLine(to: end)
        case 3: path.addQuadCurve(to: end, control: points[1])
        case 4: path.addCurve(to: end, control1: points[1], control2: points[2])
        default: return
        }
        context.stroke(path, with: ink, style: StrokeStyle(lineWidth: 6, lineCap: .round,
                                                           dash: item.dashed == true ? [14, 13] : []))
        guard item.head != ForumSketch.Head.none, let prior = points.last(where: { $0 != end }) else { return }
        let direction = atan2(end.y - prior.y, end.x - prior.x)
        var tip = Path()
        for angle in [direction - 0.52, direction + 0.52] {
            tip.move(to: end)
            tip.addLine(to: CGPoint(x: end.x - 21 * cos(angle), y: end.y - 21 * sin(angle)))
        }
        context.stroke(tip, with: ink, style: StrokeStyle(lineWidth: 6, lineCap: .round))
    }
}
