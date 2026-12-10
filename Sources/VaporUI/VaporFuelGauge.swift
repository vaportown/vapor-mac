// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI

/// Relative Fuel usage. The parent supplies the amount and reference population
/// in the accessibility label. A dash marks an unavailable comparison.
struct VaporFuelGauge: View {
    let percentile: Double?
    let description: String

    #if os(iOS)
    @State private var showsDetails = false
    #endif

    var body: some View {
        #if os(iOS)
        Button {
            showsDetails = true
        } label: {
            ring.frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(description))
        .accessibilityHint("Shows Fuel comparison details.")
        .sheet(isPresented: $showsDetails) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Fuel comparison").font(VaporFont.bold(17)).accessibilityAddTraits(.isHeader)
                Text(description).font(VaporFont.regular(15)).textSelection(.enabled)
                    .accessibilityIdentifier("vapor.mission.fuel-comparison")
                Button("Done") { showsDetails = false }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                    .frame(minHeight: 44)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .foregroundStyle(VaporTheme.ink).background(VaporTheme.panelBg)
            .presentationDetents([.height(220), .medium, .large])
            .presentationDragIndicator(.visible)
        }
        #else
        ring.accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(description))
            .help(description)
        #endif
    }

    private var ring: some View {
        ZStack {
            arc(1).foregroundStyle(VaporTheme.inkSubtle)
            if let percentile {
                if percentile > 0 {
                    arc(percentile).foregroundStyle(VaporTheme.ink)
                }
            } else {
                Capsule().fill(VaporTheme.inkMuted).frame(width: 5, height: 1.5)
            }
        }
        .frame(width: 18, height: 18)
    }

    private func arc(_ fraction: Double) -> some View {
        Circle()
            .trim(from: 0, to: 0.75 * min(max(fraction, 0), 1))
            .stroke(style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            .rotationEffect(.degrees(135))
    }
}
