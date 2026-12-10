// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

public struct SignedRegistryView: View {
    public let client: VaporClient
    public let hostId: String?
    public let hostName: String
    private let enabled: Bool
    private let onDevice: Bool
    @State private var packages: [RegistryPackage]?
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
        VStack(alignment: .leading, spacing: 9) {
            VaporSectionHeader(onDevice ? "Extensions on this device" : "Extensions on the selected Mac")
            if !onDevice && client.mode.isCloudRelay && hostId == nil {
                Text("Select a Mac to review its extensions.")
            } else {
                if let preview {
                    RegistryApprovalCard(preview: preview, grants: grants, destination: hostName,
                        onApprove: { Task { await install(preview) } }, onCancel: { self.preview = nil })
                } else {
                    ForEach(packages ?? [], id: \.self) { package in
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
                    if packages?.isEmpty == true { Text("The registry has no published packages.") }
                    Button(packages == nil ? "Browse extensions" : "Reload registry") { Task { await load() } }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
            }
            if busy { ProgressView().controlSize(.small) }
            if let status { Text(status).foregroundStyle(VaporTheme.inkMuted) }
        }
        .disabled(busy || !enabled)
        .font(VaporFont.regular(12))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func load() async {
        guard !busy else { return }
        busy = true
        status = nil
        defer { busy = false }
        do {
            if onDevice {
                let local = try VaporAppCoreBridge.deviceRuntime(for: client.mode).localSignedPackages()
                do {
                    let remote = try await availablePackages()
                    packages = Array(Set(local + remote)).sorted { ($0.id, $0.version, $0.sha256) < ($1.id, $1.version, $1.sha256) }
                } catch {
                    packages = local
                    status = error.localizedDescription
                }
            } else { packages = try await client.registry(hostId: hostId) }
        } catch { status = error.localizedDescription }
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
        guard !busy else { return }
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
            } else { try await client.installApprovedPackage(candidate, hostId: hostId) }
            status = candidate.id + " " + candidate.version + " installed on " + hostName + "."
        } catch { status = error.localizedDescription + " Review the package again before installing." }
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
            if grants.isEmpty { Text("This package requests no additional access.") }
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
