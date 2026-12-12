// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

@preconcurrency import BackgroundTasks
import UIKit
import VaporML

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
    private var expired = false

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
                      !job.expired else {
                    task.setTaskCompleted(success: false)
                    return
                }
                job.continuedTask = continued
                job.progress = continued.progress
                continued.progress.totalUnitCount = Int64(max(1, job.engine.framesAwaitingRecognition))
                continued.expirationHandler = { [weak job] in Task { @MainActor in job?.expire() } }
                job.endShortActivity()
            }
        }
    }

    /// Return true from deliver only after saving the confirmed words to their original draft.
    static func run(_ engine: RealtimeDictationEngine, deliver: @escaping @MainActor () -> Bool) async {
        let job = IOSSpeechFinalization(engine, deliver: deliver)
        job.start()
        _ = await engine.finishRecording(keepRecoveryFile: true)
        job.finish()
    }

    private func start() {
        activity = UIApplication.shared.beginBackgroundTask(withName: "Finish dictated prompt") { [weak self] in
            self?.expire()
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

    private func expire() {
        guard deliver != nil else { return }
        expired = true
        engine.interruptFinalization()
        finish()
    }

    private func finish() {
        // Expiration can win the race with a recognizer that returns after cancellation.
        guard let deliver else { return }
        self.deliver = nil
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
