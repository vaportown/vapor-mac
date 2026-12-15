// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

@MainActor @Observable
final class NotificationFormDisplay {
    enum Phase: Equatable { case reading, current, submitting, unconfirmed, retryAvailable, unavailable }
    private(set) var phase: Phase = .reading
    private(set) var record: NotificationFormRecord?
    private var request: NotificationFormSubmission?
    private var epoch = UUID()
    private var scope: [Data]?

    func stop() {
        epoch = UUID()
        record = nil
        request = nil
        scope = nil
        phase = .unavailable
    }

    // Keep the local editor mounted while its next read verifies the request.
    // The phone withdraws the record when its paired reader suspends.
    func suspend(_ access: NotificationFormAccess) {
        guard access.surface == "mac", request == nil, record != nil else { stop(); return }
        epoch = UUID()
        phase = .reading
    }

    func read(_ id: String, access: NotificationFormAccess, refreshing: Bool = false) async {
        let binding = access.identity(for: id)
        if scope != binding { stop(); scope = binding }
        if refreshing && phase == .submitting { return }
        epoch = UUID()
        let current = epoch
        if !refreshing || record == nil { record = nil; phase = .reading }
        do {
            let fresh = try await access.show(id)
            guard epoch == current, !Task.isCancelled else { return }
            accept(fresh, for: id, access: access)
        } catch {
            guard epoch == current, !Task.isCancelled else { return }
            // Keep drafts only for transport interruptions on this Mac. A
            // refusal or a different scope must withdraw the previous record.
            if access.surface != "mac" || !VaporClientError.canRetryDraftRead(error) || request != nil {
                record = nil
            }
            phase = request == nil ? .unavailable : .unconfirmed
        }
    }

    private func accept(_ fresh: NotificationFormRecord, for id: String, access: NotificationFormAccess) {
        guard fresh.id == id, NotificationFormRecord.validID(id) else { stop(); return }
        record = fresh
        if let request, fresh.updated == request.seen_updated, request.matches(id, access: access),
           fresh.actions(for: access.surface).contains(where: { $0.id == request.action }) {
            phase = .retryAvailable
        } else {
            request = nil
            phase = .current
        }
    }

    func submit(_ input: NotificationFormSubmission, id: String, access: NotificationFormAccess) async {
        guard scope == access.identity(for: id), phase == .current, request == nil,
              let record, record.id == id, input.seen_updated == record.updated,
              input.matches(id, access: access), record.actions(for: access.surface).contains(where: { $0.id == input.action }) else { return }
        request = input
        await send(id, access: access)
    }

    func retry(_ id: String, access: NotificationFormAccess) async {
        guard scope == access.identity(for: id), phase == .retryAvailable,
              let record, record.id == id, let request, request.matches(id, access: access),
              record.updated == request.seen_updated, record.actions(for: access.surface).contains(where: { $0.id == request.action }) else { return }
        await send(id, access: access)
    }

    private func send(_ id: String, access: NotificationFormAccess) async {
        guard let request else { return }
        let current = UUID()
        epoch = current
        phase = .submitting
        do {
            let fresh = try await access.answer(id, request)
            guard epoch == current, !Task.isCancelled else { return }
            // An open response has no settlement. A new read must precede a retry.
            if fresh.id == id, fresh.updated == request.seen_updated, fresh.state != .resolved {
                record = nil
                phase = .unconfirmed
            } else { accept(fresh, for: id, access: access) }
        } catch {
            guard epoch == current else { return }
            record = nil
            phase = .unconfirmed
        }
    }
}
