// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import SwiftUI

struct ModelVendor: Decodable {
    let id: String
    let name: String
    let models: [String]
    let initials: String?
    private let file: String?
    var asset: String? { file == nil ? nil : "model-vendor-" + id }

    static var bundle: Bundle { .module }

    static func lookup(_ modelID: String) -> Self? { byModel[modelID] }

    private struct Registry: Decodable {
        let vendors: [ModelVendor]
    }

    private static let byModel: [String: Self] = {
        guard let url = bundle.url(forResource: "model-vendor-icons", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let registry = try? JSONDecoder().decode(Registry.self, from: data) else { return [:] }
        var result = [String: Self]()
        for vendor in registry.vendors {
            for model in vendor.models { result[model] = vendor }
        }
        return result
    }()
}

package struct LocalModelLabel: View {
    let modelID: String
    let displayName: String

    package init(modelID: String, displayName: String? = nil) {
        self.modelID = modelID
        self.displayName = displayName ?? modelID
    }

    package var body: some View {
        let vendor = ModelVendor.lookup(modelID)
        HStack(spacing: 7) {
            Group {
                if let asset = vendor?.asset {
                    Image(decorative: asset, bundle: ModelVendor.bundle)
                        .resizable().scaledToFit()
                } else if let initials = vendor?.initials {
                    Text(verbatim: initials)
                        .font(VaporFont.bold(9))
                        .frame(width: 16, height: 16)
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(VaporTheme.inactiveInk))
                } else {
                    Image(systemName: "cpu")
                        .resizable().scaledToFit()
                }
            }
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
            Text(verbatim: displayName)
                .font(VaporFont.regular(12))
                .lineLimit(2)
        }
        .foregroundStyle(VaporTheme.ink)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: vendor.map { "\(displayName), \($0.name)" } ?? displayName))
        .help(Text(verbatim: vendor?.name ?? modelID))
    }
}
