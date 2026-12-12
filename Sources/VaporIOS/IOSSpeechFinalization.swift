// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

@preconcurrency import BackgroundTasks
import UIKit
import VaporML

/// A failed recording belongs to one draft. Ask the engine to check the closed file's
/// identity when offering a copy. Never discover recordings by scanning other drafts.
@MainActor
struct IOSSpeechRecovery: Identifiable {
    let id: UUID
    let engine: RealtimeDictationEngine
    let date = Date()

    var recording: URL? { engine.interruptedRecordingURL ?? engine.undeliveredRecordingURL }
}

/// Keeps recognition and the final draft save together in the same background allowance.
@MainActor
final class IOSSpeechFinalization {
    private static let prefix = "town.vapor.ios.dictation."
    private static var pending: [String: IOSSpeechFinalization] = [:]
    private static var registered = false

    private let identifier = prefix + UUID().uuidString
    private let engine: RealtimeDictationEngine
    private var deliver: (@MainActor () -> Bool)?
    private var activity: UIBackgroundTaskIdentifier = .invalid
    private var continuedTask: BGTask?
    private var progress: Progress?
    private var submitted = false

    private init(_ engine: RealtimeDictationEngine, deliver: @escaping @MainActor () -> Bool) {
        self.engine = engine
        self.deliver = deliver
    }

    /// Called once at launch. An unclaimed identifier never starts work on an old recording.
    static func register() {
        guard #available(iOS 26, *), !registered else { return }
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: prefix + "*", using: .main) { task in
            MainActor.assumeIsolated {
                guard let job = pending[task.identifier], let continued = task as? BGContinuedProcessingTask,
                      job.deliver != nil else {
                    task.setTaskCompleted(success: false)
                    return
                }
                job.continuedTask = continued
                job.progress = continued.progress
                continued.progress.totalUnitCount = Int64(max(1, job.engine.framesAwaitingRecognition))
                continued.expirationHandler = { [weak job] in Task { @MainActor in job?.finish(expired: true) } }
                job.endShortActivity()
            }
        }
    }

    /// Return true from deliver only after saving the confirmed words to their original draft.
    static func run(_ engine: RealtimeDictationEngine, deliver: @escaping @MainActor () -> Bool) async {
        let job = IOSSpeechFinalization(engine, deliver: deliver)
        job.start()
        // Expiry closes the recording and releases this wait even if a model
        // call continues. The expiry handler has already saved the draft then.
        await engine.finishRecording(keepRecoveryFile: true)
        job.finish(expired: false)
    }

    private func start() {
        activity = UIApplication.shared.beginBackgroundTask(withName: "Finish dictated prompt") { [weak self] in
            self?.finish(expired: true)
        }
        // Short releases usually complete within UIKit's allowance. Ask for continued processing
        // only when more than one full recognition segment is waiting in the foreground.
        guard #available(iOS 26, *), Self.registered, UIApplication.shared.applicationState == .active,
              engine.framesAwaitingRecognition > RealtimeDictationEngine.sampleRate * Int(RealtimeDictationEngine.maxRollingTailSeconds) else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Finishing dictation", subtitle: "Recognizing recorded speech on this device")
        request.strategy = .fail
        Self.pending[identifier] = self
        engine.onFinalizationProgress = { [weak self] processed, total in
            guard let progress = self?.progress else { return }
            progress.completedUnitCount = max(0, progress.totalUnitCount - Int64(max(0, total - processed)))
        }
        #if compiler(>=6.4)
        if #available(iOS 27, *) {
            Task {
                do {
                    try await BGTaskScheduler.shared.submitTaskRequest(request)
                    markSubmitted()
                } catch { Self.pending[identifier] = nil }
            }
            return
        }
        #endif
        do {
            try BGTaskScheduler.shared.submit(request)
            markSubmitted()
        } catch { Self.pending[identifier] = nil }
    }

    private func markSubmitted() {
        if Self.pending[identifier] === self { submitted = true }
        else { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
    }

    private func endShortActivity() {
        if activity != .invalid {
            UIApplication.shared.endBackgroundTask(activity)
            activity = .invalid
        }
    }

    private func finish(expired: Bool) {
        // Claim delivery before flushing the last confirmed words. Only the first
        // completion or expiration callback may save or release the allowance.
        guard let deliver else { return }
        self.deliver = nil
        if expired { engine.interruptFinalization() }
        let id = engine.pendingDeliveryID
        let saved = deliver()
        let success = saved && !expired && engine.lastError == nil && id.map { engine.acknowledgeDelivery($0) } == true
        Self.pending[identifier] = nil
        engine.onFinalizationProgress = nil
        endShortActivity()
        if let continuedTask {
            continuedTask.expirationHandler = nil
            continuedTask.setTaskCompleted(success: success)
            self.continuedTask = nil
        } else if submitted {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        }
        submitted = false
    }
}
