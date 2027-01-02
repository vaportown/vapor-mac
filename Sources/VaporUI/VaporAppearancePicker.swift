// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import VaporMacCore
import enum VaporUITokens.VaporTypeface

/// Palette swatches and a Light / Dark / System switch, as in vapor.town's appearance menu.
/// The choice is saved on this device.
public struct VaporAppearancePicker: View {
    public init(model: VaporAppearanceModel = .shared) { self.model = model }
    let model: VaporAppearanceModel
    @Environment(\.colorScheme) private var scheme

    private var columns: [GridItem] {
        #if os(iOS)
        [GridItem(.adaptive(minimum: 96), spacing: 8)]
        #else
        [GridItem(.adaptive(minimum: 84), spacing: 6)]
        #endif
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("System follows this device’s light or dark appearance.")
                .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(VaporPalette.allCases, id: \.self) { palette in
                    swatch(palette)
                }
            }
            VaporMiniSegmented(
                selection: Binding(get: { model.preference.mode },
                                   set: { model.preference.mode = $0 }),
                options: VaporAppearanceMode.allCases.map {
                    VaporMiniSegmentedOption(id: $0, label: $0.label, accessibilityId: "vapor.appearance.mode.\($0.rawValue)")
                }
            )
            #if os(macOS)
            typefaces
            #endif
        }
    }

    #if os(macOS)
    private var typefaces: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Typefaces").font(VaporFont.bold(13))
            ForEach(VaporTextRole.allCases, id: \.self) { role in
                let label = switch role {
                case .ui: "Interface"
                case .reading: "Reading"
                case .code: "Code"
                }
                VStack(alignment: .leading, spacing: 4) {
                    let face = role == .reading ? model.readingFace : model.typography[keyPath: role.keyPath]
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(label).font(VaporFont.regular(12))
                        let sample = switch role {
                        case .ui: "Headings, labels, and buttons"
                        case .reading: "Read prompts, replies, and instructions."
                        case .code: "swift test"
                        }
                        Text(verbatim: sample)
                            .font(face.font(size: 12, relativeTo: .body, inheriting: VaporFont.hostRegular(12)))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    VaporMiniSegmented(
                        selection: Binding(get: { model.typography[keyPath: role.keyPath] },
                                           set: { model.setTypeface($0, for: role) }),
                        options: VaporTypeface.allCases.map { face in
                            let title = switch face {
                            case .host: "Default"
                            case .plexSans: "Plex Sans"
                            case .plexSerif: "Plex Serif"
                            case .plexMono: "Plex Mono"
                            }
                            return VaporMiniSegmentedOption(id: face, label: title,
                                accessibilityId: "vapor.appearance.type.\(role.rawValue).\(face.rawValue)")
                        }
                    )
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("\(label) typeface")
            }
        }
    }
    #endif

    private func swatch(_ palette: VaporPalette) -> some View {
        let spec = palette.spec(dark: scheme == .dark)
        let selected = model.preference.palette == palette
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return Button {
            let previous = model.preference.palette
            model.preference.palette = palette
            VaporHaptics.selectionChanged(from: previous, to: model.preference.palette)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Circle().fill(Self.color(spec.accent)).frame(width: 9, height: 9)
                    Circle().fill(Self.color(spec.ok)).frame(width: 9, height: 9)
                    Circle().fill(Self.color(spec.warn)).frame(width: 9, height: 9)
                    Circle().fill(Self.color(spec.err)).frame(width: 9, height: 9)
                }
                Text(palette.label)
                    .font(VaporFont.regular(11))
                    .foregroundStyle(Self.color(spec.ink))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(Self.color(spec.black)))
            .overlay(shape.strokeBorder(selected ? VaporTheme.accent : VaporTheme.rule, lineWidth: selected ? 1.5 : 0.5))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(palette.label) palette")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("vapor.appearance.palette.\(palette.rawValue)")
    }

    private static func color(_ rgb: UInt32) -> Color {
        Color(.sRGB, red: Double((rgb >> 16) & 255) / 255,
              green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

#if os(iOS)
/// A single open group keeps the other roles reachable at large text sizes.
/// The active choice is stored by VaporAppearanceModel, just like the Mac.
/// spec[impl ui.design.site-and-app] spec[impl ui.focus.touch]
public struct VaporPhoneTypefaces: View {
    private let model: VaporAppearanceModel
    @State private var expanded: VaporTextRole? = .ui
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: VaporAppearanceModel = .shared) { self.model = model }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(VaporTextRole.allCases, id: \.self) { role in
                let face = model.phoneFace(for: role)
                let selected = model.typography[keyPath: role.keyPath]
                let title = switch role {
                case .ui: "Interface"
                case .reading: "Reading"
                case .code: "Code"
                }
                let sample = switch role {
                case .ui: "Sessions and settings"
                case .reading: "Read prompts, replies, and instructions."
                case .code: "swift test --filter Home"
                }
                let open = expanded == role
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        withAnimation(VaporMotion.animation(VaporMotion.reveal, reduceMotion: reduceMotion)) {
                            expanded = open ? nil : role
                        }
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(title).font(VaporFont.bold(15))
                                Text(verbatim: sample)
                                    .font(face.font(size: 15, relativeTo: .body, inheriting: VaporFont.hostRegular(15)))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .foregroundStyle(VaporTheme.inkMuted)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: open ? "chevron.up" : "chevron.down")
                                .accessibilityHidden(true)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(title + " typeface"))
                    .accessibilityValue(Text(name(selected) + (open ? ", expanded" : ", collapsed")))
                    .accessibilityIdentifier("vapor.type.role." + role.rawValue)
                    if open {
                        ForEach(VaporTypeface.allCases, id: \.self) { item in
                            VaporHairline()
                            Button {
                                model.setTypeface(item, for: role)
                            } label: {
                                HStack(spacing: 8) {
                                    Text(name(item))
                                        .font((item == .host ? role.phoneDefault : item)
                                            .font(size: 15, relativeTo: .body, inheriting: VaporFont.hostRegular(15)))
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 0)
                                    if item == selected {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(VaporTheme.accent)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity, minHeight: 48)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(item == selected ? .isSelected : [])
                            .accessibilityIdentifier("vapor.type." + role.rawValue + "." + item.rawValue)
                        }
                    }
                }
                .foregroundStyle(VaporTheme.ink)
                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }

    private func name(_ face: VaporTypeface) -> String {
        switch face {
        case .host: "Default"
        case .plexSans: "Plex Sans"
        case .plexSerif: "Plex Serif"
        case .plexMono: "Plex Mono"
        }
    }
}
#endif
