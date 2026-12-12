// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

#if canImport(VaporCoreBindings)
    import VaporCoreBindings
#endif

/// Public workflow information supplied by the offline SDK. A selection has no host actor.
public struct PublicWorkflow: Decodable, Sendable {
    public struct Step: Decodable, Sendable, Identifiable {
        public let id: String
        public let label: String
        public let details: [[String]]
    }

    public struct Edge: Decodable, Sendable {
        public let source: String
        public let target: String
        public let condition: String
    }

    public struct Example: Decodable, Sendable, Identifiable {
        public let id: String
        public let observations: [[String]]
        public let outcomes: [String: String]

        public func status(of step: String, at position: Int) -> String? {
            let count = min(max(position, 0), observations.count)
            if let row = observations.prefix(count).first(where: { $0.first == step && $0.count == 2 }) {
                return row[1]
            }
            return count == observations.count ? outcomes[step] : nil
        }
    }

    public let id: String
    public let slug: String
    public let revision: String
    public let title: String
    public let steps: [Step]
    public let edges: [Edge]
    public let examples: [Example]

    public func link(to step: Step) -> URL? {
        guard steps.contains(where: { $0.id == step.id }) else { return nil }
        return URL(string: "https://vapor.town/workflows/\(slug)?rev=\(revision)#step-\(step.id)")
    }
}

public struct PublicWorkflowSelection: Decodable, Sendable {
    public let workflow: PublicWorkflow
    public let index: Int

    public static func open(_ link: String) -> Self? {
        #if canImport(VaporCoreBindings)
            guard link.utf8.count <= 256, let data = publicWorkflowStep(link: link),
                let result = try? JSONDecoder().decode(Self.self, from: data),
                result.workflow.steps.indices.contains(result.index)
            else { return nil }
            return result
        #else
            return nil
        #endif
    }

    /// Recognizes a well-formed link even when this installation lacks that revision.
    public static func isReference(_ url: URL) -> Bool {
        let string = url.absoluteString
        return string.utf8.count <= 256 && links(in: string) == [string]
    }

    public static func links(in text: String) -> [String] {
        #if canImport(VaporCoreBindings)
            guard text.utf8.prefix(32 * 1024 + 1).count <= 32 * 1024 else { return [] }
            return publicWorkflowLinks(text: text)
        #else
            return []
        #endif
    }
}
