// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Combine
import SwiftUI
import VaporMacCore

/// Only Browse extensions starts a read. The owner resets this view when
/// the selected host changes. An open review keeps its own package bytes.
struct RegistryListing {
    private var visit: UUID?
    private(set) var packages: [RegistryPackage]?
    private(set) var problem: String?
    var opened: Bool { visit != nil }

    mutating func browse() {
        visit = UUID()
        problem = nil
    }

    func request(active: Bool, connected: Bool, reviewing: Bool) -> UUID? {
        active && connected && !reviewing ? visit : nil
    }

    mutating func receive(_ result: [RegistryPackage]?, problem: String? = nil, for request: UUID) {
        guard request == visit else { return }
        if let result, packages != result { packages = result }
        self.problem = problem
    }

    mutating func beginReview(_ package: RegistryPackage) -> Bool {
        guard packages?.contains(package) == true else { return false }
        visit = UUID()
        return true
    }
}

// spec[impl plugin.region.compose-data]
// Only a matching local daemon supplies this Mac's cards. Device grants
// have their own installation and refresh path.
@MainActor
enum HostExtensionInstall {
    private static let installed = PassthroughSubject<DaemonEndpoint, Never>()

    static func changes(for mode: RelayConnectionMode?) -> some Publisher<Void, Never> {
        let local: DaemonEndpoint?
        if case let .local(endpoint) = mode { local = endpoint } else { local = nil }
        return installed.filter { SessionIdentity.same($0.rawString, local?.rawString) }.map { _ in () }
    }

    static func install(_ candidate: RegistryPreview, client: VaporClient, hostId: String?) async throws {
        try await client.installApprovedPackage(candidate, hostId: hostId)
        if case let .local(endpoint) = client.mode, endpoint.isLocalLoopback {
            installed.send(endpoint)
        }
    }
}

public struct SignedRegistryView: View {
    public let client: VaporClient
    public let hostId: String?
    public let hostName: String
    private let enabled: Bool
    private let onDevice: Bool
    @Environment(\.scenePhase) private var scene
    @State private var listing = RegistryListing()
    @State private var preview: RegistryPreview?
    @State private var grants: [RegistryPreview.Grant] = []
    @State private var busy = false
    @State private var status: String?

    public init(client: VaporClient, hostId: String?, hostName: String?, enabled: Bool, onDevice: Bool = false) {
        self.client = client
        self.hostId = hostId
        self.hostName = onDevice ? "this device" : (hostName ?? (client.mode.isCloudRelay ? "the selected Mac" : "this Mac"))
        self.onDevice = onDevice
        self.enabled = enabled
    }

    public var body: some View {
        let canBrowse = enabled && (onDevice || !client.mode.isCloudRelay || hostId != nil)
        let request = listing.request(active: scene == .active, connected: canBrowse, reviewing: busy || preview != nil)
        VStack(alignment: .leading, spacing: 9) {
            VaporSectionHeader(onDevice ? "Extensions on this device" : "Extensions on the selected Mac")
            if !onDevice && client.mode.isCloudRelay && hostId == nil {
                Text("Select a Mac to review its extensions.").font(VaporFont.reading(12))
            } else {
                if let preview {
                    RegistryApprovalCard(preview: preview, grants: grants, destination: hostName,
                        onApprove: { Task { await install(preview) } }, onCancel: { self.preview = nil })
                } else {
                    ForEach(listing.packages ?? [], id: \.self) { package in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(package.id)
                                Text(package.version).foregroundStyle(VaporTheme.inkMuted)
                            }
                            Spacer()
                            Button("Review") { Task { await review(package) } }
                                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        }
                    }
                    if listing.packages?.isEmpty == true && listing.problem == nil {
                        Text("The registry has no published packages.").font(VaporFont.reading(12))
                    }
                    if let problem = listing.problem {
                        Text(verbatim: problem).font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn)
                        Button("Retry") { listing.browse() }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    } else if !listing.opened {
                        Button("Browse extensions") { listing.browse() }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    } else if request != nil && listing.packages == nil {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            if busy { ProgressView().controlSize(.small) }
            if let status { Text(status).font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted) }
        }
        .disabled(busy || !enabled)
        .font(VaporFont.regular(12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: request) {
            guard let request else { return }
            while !Task.isCancelled {
                await load(request)
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
            }
        }
    }

    private func load(_ request: UUID) async {
        var result: [RegistryPackage]?
        var problem: String?
        do {
            if onDevice {
                let local = try VaporAppCoreBridge.deviceRuntime(for: client.mode).localSignedPackages()
                result = local
                let remote = try await availablePackages()
                result = Array(Set(local + remote)).sorted { ($0.id, $0.version, $0.sha256) < ($1.id, $1.version, $1.sha256) }
            } else {
                result = try await client.registry(hostId: hostId)
            }
        } catch {
            problem = error.localizedDescription
        }
        guard !Task.isCancelled else { return }
        listing.receive(result, problem: problem, for: request)
    }

    private func availablePackages() async throws -> [RegistryPackage] {
        if !client.mode.isCloudRelay || hostId != nil {
            return try await client.registry(hostId: hostId)
        }
        return try await OfficialPluginCatalog.list()
    }

    private func localPreview(_ package: RegistryPackage) async throws -> RegistryPreview {
        try package.validate()
        let runtime = try VaporAppCoreBridge.deviceRuntime(for: client.mode)
        if try !runtime.localSignedPackages().contains(package) {
            let bytes: Data
            if package.id.hasPrefix("@vapor/") {
                bytes = try await OfficialPluginCatalog.bytes(package)
            } else {
                bytes = try await client.registryBlob(package, hostId: hostId)
            }
            try Task.checkCancellation()
            try runtime.stagePackage(bytes, package: package)
        }
        return try runtime.previewLocalPackage(package)
    }

    private func review(_ package: RegistryPackage) async {
        guard !busy, preview == nil, listing.beginReview(package) else { return }
        busy = true
        status = nil
        defer { busy = false }
        do {
            let candidate: RegistryPreview
            if onDevice { candidate = try await localPreview(package) }
            else { candidate = try await client.previewPackage(package, hostId: hostId) }
            grants = try candidate.grants()
            preview = candidate
        } catch { status = error.localizedDescription }
    }

    private func install(_ candidate: RegistryPreview) async {
        guard !busy, preview?.approvalToken == candidate.approvalToken else { return }
        busy = true
        defer { busy = false; preview = nil }
        do {
            if onDevice {
                try VaporAppCoreBridge.deviceRuntime(for: client.mode).installReviewedLocalPackage(candidate)
            } else { try await HostExtensionInstall.install(candidate, client: client, hostId: hostId) }
            status = candidate.id + " " + candidate.version + " installed on " + hostName + "."
        } catch RegistryError.mismatchedPackage {
            status = RegistryError.mismatchedPackage.errorDescription
        } catch {
            status = error.localizedDescription + " Review the package again before installing."
        }
    }
}

/// Presents exactly the capabilities of the immutable reviewed artifact, including newly added access.
public struct RegistryApprovalCard: View {
    let preview: RegistryPreview
    let grants: [RegistryPreview.Grant]
    let destination: String
    let onApprove: () -> Void
    let onCancel: () -> Void

    public init(preview: RegistryPreview, grants: [RegistryPreview.Grant], destination: String, onApprove: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.preview = preview
        self.grants = grants
        self.destination = destination
        self.onApprove = onApprove
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(preview.id + " " + preview.version).font(VaporFont.bold(13))
            Text("Install on " + destination)
            Text("Publisher key").foregroundStyle(VaporTheme.inkMuted)
            Text(preview.publisher).font(VaporFont.regular(10)).textSelection(.enabled)
            Text("Package SHA-256").foregroundStyle(VaporTheme.inkMuted)
            Text(preview.sha256).font(VaporFont.regular(10)).textSelection(.enabled)
            if grants.isEmpty { Text("This package requests no additional access.").font(VaporFont.reading(12)) }
            ForEach(grants) { grant in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(grant.label)
                    if !grant.scope.isEmpty { Text(grant.scope).textSelection(.enabled) }
                    if grant.added { Text("New").foregroundStyle(VaporTheme.warn) }
                }
            }
            HStack {
                Button("Approve and install", action: onApprove)
                    .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
                Button("Cancel", action: onCancel)
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            }
        }.font(VaporFont.regular(12))
    }
}
