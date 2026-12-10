// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// Chunked capture: a stream of audio buffers becomes 30-second PCM chunk files and manifest
// lines in a recording's working folder, `<root>/<id>/`.
//
// Every write is two steps. A chunk's samples are written and forced to disk, then its
// piece line is appended and forced, and only then does the manifest writer commit. So a
// line never names audio that is not on disk, and the writer never gets ahead of the file.
//
// Sealed (format 2, `CaptureAtRest.sealed`): the start gets the recording key before it
// touches anything, writes `key.seal`, then the begin and `key` lines. Each chunk is a sealed
// file: every fifth of a second of samples released past the cut hold-back is sealed as one
// segment and appended, the file is forced at every drain that appended a segment and at
// every cut, and a cut seals the rest as the final segment. Every force is timed; one over
// 250 ms is counted and reported as a miss with its duration. A failed or short write or
// force of the live chunk is not a crash: that file's writer seals nothing more, the
// segments a successful force covered get an `open` piece line, a `gap` line counts the
// samples in no named segment, and the next chunk starts after them, still listening.
//
// Plain (format 1, debug builds only): the open chunk is forced once a second of audio.
//
// Memory does not grow with the recording: the pending queue (6 s), the samples held back
// for a cut (250 ms plus one frame), and one drain buffer (250 ms) are allocated at start
// and reused. The manifest writer's state grows by one small entry a piece.
//
// The pipeline is single-threaded: the owner calls `pump` on one queue at least every
// 250 ms (and when `onPending` fires), and every other call on the same queue. The audio
// source and the system's notifications only fill the pending queue, from any thread. The
// owner pumps at once when `onPending` fires for the Mac's sleep, so the pause is written
// before the Mac sleeps; a pause handled late still ends the piece at the moment it was
// asked for, and the audio after it is recorded as a gap.
//
// Audio lost while listening (the writer more than 6 s behind) is never joined across: the
// piece ends where the loss began, a `gap` line records how many samples were lost, and the
// next piece starts after them, so sample positions keep matching time.
//
// Nothing here runs while `ChunkedCaptureSwitch` is off, which it is in every shipped build.

/// Why chunked capture refused or stopped.
public enum CaptureError: Error, Sendable, Equatable {
    /// The switch is off: nothing was touched.
    case switchedOff
    case invalidId
    /// A recording with this id is already in the folder.
    case exists
    /// Free disk space is under the limit; nothing starts.
    case diskLow(available: Int64)
    /// Another process owns the recording.
    case inUse
    /// The manifest cannot be continued: made by a newer Vapor, or another recording's.
    case notWritable
    /// The recording is not paused, so it cannot be continued or resumed.
    case notPaused(RecordingPhase?)
    /// The manifest writer refused a line.
    case refused(ManifestRefusal)
    case file(CaptureFileError)
    /// The audio source failed to start.
    case source(String)
    /// The source's rate is not one a manifest allows.
    case rate(Int64)
    /// No piece index is left.
    case full
    /// The key store could not give the recording's key: nothing was touched at a start.
    case key(AudioKeyStoreError)
    /// A sealed file or `key.seal` did not open or does not belong.
    case sealed(AudioSealFailure)
}

/// The settings of one capture.
public struct CaptureSettings: Sendable, Equatable {
    /// This device's id, written into the manifest; recovery is offered only on this device.
    public var device: String
    /// The recogniser named in the manifest.
    public var engine: String
    public var mode: RecordingMode
    /// A 10 ms frame whose peak is at or under this is quiet.
    public var quietPeak: Float
    /// Under this many free bytes nothing starts, and a running recording pauses.
    public var refuseBelowBytes: Int64
    /// Under this many free bytes the status carries a warning.
    public var warnBelowBytes: Int64
    /// How often, in seconds of audio, free space is read while listening, besides each cut.
    public var diskCheckSeconds: Int64
    /// The pending queue's length, in seconds.
    public var pendingSeconds: Int64

    public init(device: String, engine: String = "pending", mode: RecordingMode = .prompt, quietPeak: Float = 0.0005,
                refuseBelowBytes: Int64 = 500_000_000, warnBelowBytes: Int64 = 2_000_000_000, diskCheckSeconds: Int64 = 10,
                pendingSeconds: Int64 = 6) {
        self.device = device
        self.engine = engine
        self.mode = mode
        self.quietPeak = quietPeak
        self.refuseBelowBytes = refuseBelowBytes
        self.warnBelowBytes = warnBelowBytes
        self.diskCheckSeconds = diskCheckSeconds
        self.pendingSeconds = pendingSeconds
    }
}

/// What a capture shows.
public struct CaptureStatus: Sendable, Equatable {
    /// The recording's phase, as its manifest says; nil before it starts.
    public var phase: RecordingPhase?
    public var pauseReason: RecordingPauseReason?
    /// Samples in closed pieces.
    public var closedSamples: Int64
    /// Samples of the open piece written to its chunk file.
    public var openSamples: Int64
    public var piecesClosed: Int
    /// Free space is under `warnBelowBytes`.
    public var diskWarning: Bool
    /// Why capture stopped on its own, if it did.
    public var failure: CaptureError?
    /// The idle-sleep assertion is held.
    public var holdsPowerAssertion: Bool
    /// Gaps recorded while listening, and the samples of time they lost.
    public var gaps: Int
    public var droppedSamples: Int64
    /// Forces of sealed chunks, those that took longer than `ChunkedCapture.forceMissNs`,
    /// and the longest, in nanoseconds.
    public var forces: Int
    public var forceMisses: Int
    public var longestForceNs: UInt64
    /// Live chunks ended by a failed write or force.
    public var failedChunks: Int
}

public final class ChunkedCapture {
    /// A force of the live chunk slower than this misses the power-loss bound for that moment.
    public static let forceMissNs: UInt64 = 250_000_000

    private let captureSwitch: ChunkedCaptureSwitch
    private let atRest: CaptureAtRest
    private let forceClock: CaptureMonotonicClock
    private let files: CaptureFileSystem
    private let source: CaptureAudioSource
    private let clock: CaptureClock
    private let disk: CaptureDiskSpace
    private let power: CapturePowerAssertion
    private let events: CaptureSystemEvents
    private let settings: CaptureSettings

    /// Called from the audio or notification thread when the pending queue was empty and has
    /// something: the owner schedules `pump`.
    public var onPending: (@Sendable () -> Void)?
    /// Called on the capture's queue with the duration, in nanoseconds, of a force that took
    /// longer than `forceMissNs`. A number and nothing else.
    public var onForceMiss: ((UInt64) -> Void)?

    private var queue: CapturePendingQueue
    private var id: String?
    private var writer: ManifestWriter?
    private var manifestFile: CaptureFile?
    private var ownerLock: CaptureLock?
    private var rate: Int64 = 16_000
    private var rules = CutRules.standard
    private var frame = 160
    private var holdback: Int64 = 0

    // The open piece. Positions are samples from the recording's start.
    private var chunk: CaptureFile?
    private var chunkIndex: Int?
    private var pieceStartedAtMs: Int64 = 0
    /// Samples converted so far: the end of the held samples.
    private var heard: SampleCount = 0
    /// Samples written to the open chunk file: the start of the held samples.
    private var written: SampleCount = 0
    /// Samples forced to disk.
    private var synced: SampleCount = 0
    private var frameFill = 0
    private var framePeak: Float = 0
    private var quietSince: SampleCount?
    private var silences: [SampleRange] = []
    private var nextDiskCheck: SampleCount = 0

    // Fixed buffers.
    private var drain: [Float] = []
    private var held: [Int16] = []
    private var heldHead = 0

    private var listening = false
    /// A pause found inside a frame waits until the drained block is written.
    private var pendingPause: RecordingPauseReason?
    private var holdsPower = false
    private var failure: CaptureError?
    private var diskWarning = false

    // Sealing. `seal` is the recording key, nil in format 1.
    private var seal: (any RecordingSeal)?
    /// The open chunk's writer.
    private var sink: (any AudioSegmentSink)?
    /// Plaintext bytes not yet a whole segment.
    private var partial: [UInt8] = []
    /// Whole segments whose write returned, and those the last successful force covered.
    private var segmentsAppended = 0
    private var segmentsForced = 0
    private var forces = 0
    private var forceMisses = 0
    private var longestForceNs: UInt64 = 0
    private var failedChunks = 0
    /// Drains that appended a segment, for the forcing rule's checks.
    private(set) var drainsAppending = 0
    private(set) var drainForces = 0
    private var appendedThisDrain = false
    /// After a chunk failure whose lines could not be written: the open piece the capture
    /// failure names instead of reading the disk.
    private var failedOpenPiece: (index: Int, samples: Int64)?

    public init(switch captureSwitch: ChunkedCaptureSwitch, atRest: CaptureAtRest, files: CaptureFileSystem, source: CaptureAudioSource,
                clock: CaptureClock, disk: CaptureDiskSpace, power: CapturePowerAssertion, events: CaptureSystemEvents, settings: CaptureSettings,
                forceClock: CaptureMonotonicClock = SystemMonotonicClock()) {
        self.captureSwitch = captureSwitch
        self.atRest = atRest
        self.forceClock = forceClock
        self.files = files
        self.source = source
        self.clock = clock
        self.disk = disk
        self.power = power
        self.events = events
        self.settings = settings
        queue = CapturePendingQueue(capacity: 1)
    }

    /// The bytes of the buffers this capture holds, for the memory checks: fixed once started.
    public var bufferBytes: Int {
        queue.bytes + drain.capacity * MemoryLayout<Float>.stride
            + held.capacity * MemoryLayout<Int16>.stride + silences.capacity * MemoryLayout<SampleRange>.stride
    }

    public var status: CaptureStatus {
        let state = writer?.state
        return CaptureStatus(phase: state?.recording.phase, pauseReason: state?.recording.pauseReason,
                             closedSamples: state?.recording.speechSamples ?? 0, openSamples: chunk == nil ? 0 : written - (state?.endSample ?? 0),
                             piecesClosed: state?.pieces.count ?? 0, diskWarning: diskWarning, failure: failure,
                             holdsPowerAssertion: holdsPower, gaps: state?.recording.gaps ?? 0,
                             droppedSamples: state?.recording.droppedSamples ?? 0, forces: forces, forceMisses: forceMisses,
                             longestForceNs: longestForceNs, failedChunks: failedChunks)
    }

    /// The manifest's state, as written.
    public var manifest: ManifestState? { writer?.state }

    /// The most samples that ever waited in the pending queue, and its bound.
    var pendingHighWater: Int { queue.highWater }
    var pendingCapacity: Int { queue.capacity }

    deinit {
        shutdown()
    }

    // MARK: Starting

    /// Starts recording `id` in a new working folder and opens the microphone. Refuses, having
    /// touched nothing, when the switch is off, the recording key cannot be had, or free
    /// space is under the limit.
    ///
    /// Sealed: (S1) the wrapping key, a new recording key, and its wrap, in memory; (S2) the
    /// folder, the root forced; (S3) `key.seal`, forced with the folder; (S4) the audio folder
    /// and the manifest; (S5) the begin and `key` lines, each forced; (S6) the microphone.
    public func start(id: String) throws {
        guard captureSwitch.isOn else { throw CaptureError.switchedOff }
        guard self.id == nil, let folder = RecordingFolder.folder(id),
              let manifestPath = RecordingFolder.manifestPath(id), let audio = RecordingFolder.audioPath(id),
              let lockPath = RecordingFolder.lockPath(id)
        else { throw CaptureError.invalidId }
        guard ManifestFormat.rates.contains(source.rate) else { throw CaptureError.rate(source.rate) }
        var keyFile: [UInt8]?
        if let keys = atRest.keys {
            let made = try keys.newRecording(id)
            keyFile = made.keyFile
            seal = made.seal
        }
        do {
            try checkDiskBeforeListening()
        } catch {
            seal = nil
            throw error
        }
        do {
            try files.makeDirectory(.root)
            guard !files.isDirectory(folder) else { throw CaptureError.exists }
            try files.makeDirectory(folder)
            try files.syncDirectory(.root)
            guard let lock = try files.lock(lockPath) else { throw CaptureError.inUse }
            ownerLock = lock
            self.id = id
            if let keyFile { try SealedFolder.writeKeyFile(keyFile, in: folder, files: files) }
            try files.makeDirectory(audio)
            let manifest = try files.create(manifestPath)
            manifestFile = manifest
            try files.syncDirectory(folder)
            prepareBuffers(rate: source.rate)
            resetPiece(at: 0)
            writer = ManifestWriter(identity: ManifestIdentity(id))
            try append(.begin(ManifestHeader(version: seal == nil ? ManifestFormat.plainVersion : ManifestFormat.version, id: id,
                                             mode: settings.mode, device: settings.device, engine: settings.engine,
                                             rate: rate, startedAtMs: clock.nowMs())))
            if let seal { try append(.key(seal.dek)) }
        } catch {
            let reason = Self.captureError(error)
            closeAll()
            throw reason
        }
        try openMicrophone()
    }

    /// Continues recording `id`, which must be paused (a recovered recording continues as
    /// paused). The torn tail of its manifest is cut; nothing else is changed. Call `resume`
    /// to listen.
    public func open(id: String) throws {
        guard captureSwitch.isOn else { throw CaptureError.switchedOff }
        guard self.id == nil, let manifestPath = RecordingFolder.manifestPath(id), let lockPath = RecordingFolder.lockPath(id) else {
            throw CaptureError.invalidId
        }
        do {
            guard let lock = try files.lock(lockPath) else { throw CaptureError.inUse }
            ownerLock = lock
            self.id = id
            let bytes = try files.readAll(manifestPath)
            let replay = ManifestReplay.replay(bytes, identity: ManifestIdentity(id))
            guard let continued = ManifestWriter(continuing: replay, piecesOnDisk: try RecordingFolder.chunksOnDisk(id, files: files)) else {
                throw CaptureError.notWritable
            }
            guard continued.state.recording.phase == .paused, let rate = continued.state.rate, rate == source.rate else {
                throw CaptureError.notPaused(continued.state.recording.phase)
            }
            // A sealed recording continues sealed under its own key; a plain one only plain.
            if continued.state.isSealed {
                guard let folder = RecordingFolder.folder(id) else { throw CaptureError.invalidId }
                seal = try SealedFolder.openKey(in: folder, id: id, keyLine: continued.state.keyId, keys: atRest.keys, files: files)
            } else if atRest.keys != nil {
                throw CaptureError.notWritable
            }
            if replay.tornTailBytes > 0 { try files.truncate(manifestPath, to: Int64(bytes.count - replay.tornTailBytes)) }
            manifestFile = try files.openForAppending(manifestPath)
            prepareBuffers(rate: rate)
            writer = continued
            resetPiece(at: continued.state.endSample)
        } catch {
            let reason = Self.captureError(error)
            closeAll()
            throw reason
        }
    }

    // MARK: Gestures

    /// Pauses: the open piece is closed at what was heard, then the pause line is written,
    /// then the microphone closes and the idle-sleep assertion is released.
    public func pause(_ reason: RecordingPauseReason) {
        guard listening else { return }
        run { try pauseListening(reason) }
    }

    /// Listens again after a pause. Refused, still paused, when free space is under the limit.
    public func resume() throws {
        guard captureSwitch.isOn else { throw CaptureError.switchedOff }
        if let failure { throw failure }
        guard let writer, writer.state.recording.phase == .paused else { throw CaptureError.notPaused(self.writer?.state.recording.phase) }
        try checkDiskBeforeListening()
        do {
            try append(.event(.resume, atMs: clock.nowMs()))
        } catch {
            let reason = Self.captureError(error)
            fail(reason)
            throw reason
        }
        resetPiece(at: writer.state.endSample)
        try openMicrophone()
    }

    /// Done: the open piece is closed, the recording moves to processing, and the folder is
    /// released for the recogniser.
    public func finish() {
        guard failure == nil, let writer, [.listening, .paused].contains(writer.state.recording.phase) else { return }
        run {
            if listening { try stopListening() }
            try append(.event(.finish, atMs: clock.nowMs()))
        }
        closeAll()
    }

    /// Discards a paused recording this capture holds: the manifest's `discard` line, then
    /// the folder is let go. `confirmed` is the person's answer for a recording past
    /// `RecordingState.discardConfirmSamples`. The chunk files stay: removing the bytes
    /// belongs with the trash rule, which must come before the switch is turned on.
    public func discard(confirmed: Bool) throws {
        guard captureSwitch.isOn else { throw CaptureError.switchedOff }
        guard let writer, writer.state.recording.phase == .paused else { throw CaptureError.notPaused(self.writer?.state.recording.phase) }
        do {
            try append(.event(.discard(confirmed: confirmed), atMs: clock.nowMs()))
        } catch CaptureError.refused(.event(.needsConfirmation)) {
            throw CaptureError.refused(.event(.needsConfirmation))
        } catch {
            let reason = Self.captureError(error)
            fail(reason)
            throw reason
        }
        closeAll()
    }

    /// Lets everything go after the app went, as `departure` says, keeping every sample
    /// delivered; then the microphone, the observers, the idle-sleep assertion, the files, and
    /// the folder's lock are released. Dropping the capture does the same with no departure.
    ///
    /// - `.quit`: the app said goodbye. A listening recording pauses with `vaporQuit`.
    /// - `.lost`: the app went without one. An open recording gets an `app_gone` line first,
    ///   before the open piece is closed, then a listening one pauses with
    ///   `vaporQuitUnexpectedly`, or `serviceStopped` when the system stopped the service.
    /// - nil (the capture was dropped): a listening recording pauses with
    ///   `vaporQuitUnexpectedly`, with no `app_gone` line, since no cause is known.
    public func shutdown(_ departure: AppDeparture? = nil) {
        if case .lost(let cause, let host, let build)? = departure, failure == nil, let writer,
           [.listening, .paused].contains(writer.state.recording.phase) {
            run { try append(.event(.appGone(cause: cause, host: host, sample: heard, serviceBuild: build), atMs: clock.nowMs())) }
        }
        // A pause, or the failure a refused pause becomes, stops the source and observers.
        if listening { pause(departure?.pauseReason ?? .vaporQuitUnexpectedly) }
        closeAll()
    }

    /// Drains the pending queue: writes audio, cuts pieces, and acts on system events. A
    /// pause asked for by the system is acted on before any more audio is taken.
    public func pump() {
        guard listening else { return }
        run {
            while listening {
                // A sleep waits for this pause: `pauseListening` ends by letting it go.
                if let event = queue.pauseRequested, let reason = event.pauseReason {
                    try pauseListening(reason)
                    return
                }
                let item = drain.withUnsafeMutableBufferPointer { queue.take(into: $0) }
                switch item {
                case .samples(let count):
                    try ingest(count)
                    // A force after every drained block that appended a segment, so a backlog
                    // never holds more than one block unforced.
                    try endDrain()
                    if let reason = pendingPause {
                        pendingPause = nil
                        try pauseListening(reason)
                    }
                case .gap(let dropped):
                    try recordGap(dropped)
                case .inputChanged:
                    try inputChanged()
                case .pause(let event):
                    try pauseListening(event.pauseReason ?? .captureLost)
                case .empty:
                    try writeHeld(upTo: heard - holdback)
                    try endDrain()
                    return
                }
            }
        }
    }

    /// A drained block, or the drain, ends: a sealed chunk that had a segment appended since
    /// its last force is forced.
    private func endDrain() throws {
        defer { appendedThisDrain = false }
        guard appendedThisDrain else { return }
        drainsAppending += 1
        if chunk != nil, segmentsAppended > segmentsForced {
            drainForces += 1
            try forceChunk()
        }
    }

    /// Audio was lost here: the piece ends at what was heard, the gap's line follows, and the
    /// next piece starts after the lost samples.
    private func recordGap(_ dropped: Int64) throws {
        guard dropped > 0 else { return }
        try closeAtStop()
        try append(.event(.gap(droppedSamples: dropped), atMs: clock.nowMs()))
        if let writer { resetPiece(at: writer.state.endSample) }
    }

    /// The input device's name for the bar, when the source knows one that may be sent.
    public var inputName: String? {
        guard listening, let name = (source as? CaptureInputDevice)?.inputName, SpeechRecordingStatus.isInputName(name) else { return nil }
        return name
    }

    /// The input moved to another microphone: `route_changed`, then the new device's `input`.
    private func inputChanged() throws {
        try append(.event(.routeChanged, atMs: clock.nowMs()))
        try recordInput()
    }

    /// The `input` line for the device this listening run records from, if the source says.
    private func recordInput() throws {
        guard let uid = (source as? CaptureInputDevice)?.inputUID, let value = ManifestInput.value(forUID: uid) else { return }
        try append(.event(.input(uid: value), atMs: clock.nowMs()))
    }

    // MARK: Listening

    private func openMicrophone() throws {
        // Each listening run (a start, a resume, a continued recording) names its device
        // before its first piece.
        do {
            try recordInput()
        } catch {
            let reason = Self.captureError(error)
            fail(reason)
            throw reason
        }
        queue.reopen()
        let queue = queue
        let pending = onPending
        events.observe { event in
            if queue.offer(event) { pending?() }
        }
        do {
            try source.start { samples in
                if queue.offer(samples) { pending?() }
            }
        } catch {
            events.stopObserving()
            let reason = CaptureError.source(String(describing: error))
            // Nothing was heard since the last line: the failure, with nothing flushed.
            try? append(.event(.captureFailed(flushedSamples: 0), atMs: clock.nowMs()))
            fail(reason)
            throw reason
        }
        listening = true
        setPower(true)
    }

    private func pauseListening(_ reason: RecordingPauseReason) throws {
        // The pause is on disk, or has failed, before a waiting sleep may go ahead.
        defer { events.listeningEnded() }
        try stopListening()
        try append(.event(.pause(reason), atMs: clock.nowMs()))
    }

    /// Closes the microphone, keeps every sample it delivered, and closes the open piece.
    private func stopListening() throws {
        listening = false
        setPower(false)
        source.stop()
        events.stopObserving()
        queue.close()
        // Every sample delivered before the pause was asked for is kept, and every gap before
        // it recorded; what was heard after it is recorded as a gap, never joined to the piece.
        var after: Int64 = 0
        drained: while true {
            switch drain.withUnsafeMutableBufferPointer({ queue.take(into: $0) }) {
            case .samples(let count):
                try ingest(count)
                try endDrain()
            case .gap(let dropped): try recordGap(dropped)
            case .inputChanged: try inputChanged()
            case .pause:
                after = queue.discardAll()
                break drained
            case .empty: break drained
            }
        }
        pendingPause = nil
        try closeAtStop()
        if after > 0 {
            try append(.event(.gap(droppedSamples: after), atMs: clock.nowMs()))
            if let writer { resetPiece(at: writer.state.endSample) }
        }
    }

    private func setPower(_ on: Bool) {
        guard on != holdsPower else { return }
        holdsPower = on
        if on { power.hold(reason: "Recording") } else { power.release() }
    }

    private func checkDiskBeforeListening() throws {
        let available = (try? disk.availableBytes()) ?? 0
        guard available >= settings.refuseBelowBytes else { throw CaptureError.diskLow(available: available) }
        diskWarning = available < settings.warnBelowBytes
    }

    /// True when the disk is too full to keep listening.
    private func diskTooLow() -> Bool {
        let available = (try? disk.availableBytes()) ?? 0
        diskWarning = available < settings.warnBelowBytes
        return available < settings.refuseBelowBytes
    }

    // MARK: Samples

    private func prepareBuffers(rate: Int64) {
        self.rate = rate
        rules = CutRules.standard(SampleClock(rate: rate))
        frame = Int(max(1, rate / 100))
        holdback = (rules.silence - rules.silence / 2) + rules.detectorLatency + Int64(frame)
        let block = Int(rate / 4)
        queue = CapturePendingQueue(capacity: Int(rate * max(1, settings.pendingSeconds)))
        drain = [Float](repeating: 0, count: block)
        held = [Int16](repeating: 0, count: Int(holdback) + block + frame)
        silences.reserveCapacity(Int(rules.maximum / max(1, rules.silence)) + 2)
    }

    private func resetPiece(at position: SampleCount) {
        heard = position
        written = position
        synced = position
        partial.removeAll(keepingCapacity: true)
        heldHead = 0
        frameFill = 0
        framePeak = 0
        quietSince = nil
        silences.removeAll(keepingCapacity: true)
        nextDiskCheck = position + SampleClock(rate: rate).samples(seconds: settings.diskCheckSeconds)
    }

    /// Converts `count` drained samples to 16-bit, holds them back for a cut, and acts at
    /// each 10 ms frame.
    private func ingest(_ count: Int) throws {
        var offset = 0
        while offset < count {
            let room = held.count - Int(heard - written)
            if room == 0 {
                // Never reached: the hold-back and one drain fit. Write the oldest to make room.
                try writeHeld(upTo: written + Int64(min(frame, Int(heard - written))))
                continue
            }
            let tail = (heldHead + Int(heard - written)) % held.count
            let n = min(count - offset, frame - frameFill, room, held.count - tail)
            var peak = framePeak
            drain.withUnsafeBufferPointer { source in
                held.withUnsafeMutableBufferPointer { target in
                    let from = source.baseAddress! + offset, to = target.baseAddress! + tail
                    for k in 0..<n {
                        let x = from[k]
                        let clamped: Float = x < -1 ? -1 : (x > 1 ? 1 : (x == x ? x : 0))
                        to[k] = Int16(clamped * 32767 + (clamped < 0 ? -0.5 : 0.5))
                        let magnitude = x < 0 ? -x : x
                        if magnitude > peak { peak = magnitude }
                    }
                }
            }
            framePeak = peak
            offset += n
            heard += Int64(n)
            frameFill += n
            if frameFill == frame { try endFrame() }
        }
        try writeHeld(upTo: heard - holdback)
    }

    private func endFrame() throws {
        let frameStart = heard - Int64(frame)
        if framePeak.isNaN || framePeak > settings.quietPeak {
            if let since = quietSince, heard - since >= rules.silence + Int64(frame) {
                silences.append(SampleRange(since, frameStart))
            }
            quietSince = nil
        } else if quietSince == nil {
            quietSince = frameStart
        }
        frameFill = 0
        framePeak = 0
        // The quiet run still growing joins the list for this call only.
        if let since = quietSince { silences.append(SampleRange(since, heard)) }
        let cut = rules.cut(pieceStart: pieceStart, heard: heard, silences: silences)
        if quietSince != nil { silences.removeLast() }
        if let cut {
            try closePiece(at: max(cut.at, written), kind: cut.at >= written ? cut.kind : .stop)
            if listening, pendingPause == nil, diskTooLow() { pendingPause = .diskLow }
        } else if heard >= nextDiskCheck {
            nextDiskCheck = heard + SampleClock(rate: rate).samples(seconds: settings.diskCheckSeconds)
            if listening, pendingPause == nil, diskTooLow() { pendingPause = .diskLow }
        }
    }

    private var pieceStart: SampleCount { writer?.state.endSample ?? 0 }

    /// Writes held samples before `position` to the open chunk, opening it if needed, and
    /// forces the chunk to disk once a second of audio is unforced.
    private func writeHeld(upTo position: SampleCount) throws {
        let end = min(position, heard)
        guard end > written else { return }
        if seal != nil { return try sealHeld(upTo: end) }
        let file = try openChunk()
        var remaining = Int(end - written)
        while remaining > 0 {
            let n = min(remaining, held.count - heldHead)
            try held.withUnsafeBytes { bytes in
                let start = heldHead * MemoryLayout<Int16>.stride
                try files.write(file, UnsafeRawBufferPointer(rebasing: bytes[start..<(start + n * MemoryLayout<Int16>.stride)]))
            }
            heldHead = (heldHead + n) % held.count
            written += Int64(n)
            remaining -= n
        }
        if written - synced >= rate {
            try files.sync(file)
            synced = written
        }
    }

    private func openChunk() throws -> CaptureFile {
        if let chunk { return chunk }
        guard let id, let writer, let index = writer.nextPieceIndex, let path = RecordingFolder.chunkPath(id, index),
              let audio = RecordingFolder.audioPath(id)
        else { throw CaptureError.full }
        if let seal {
            // L1: a new file, its header with a salt the writer drew, the file and folder forced.
            let made = try seal.writer(.chunk(index: index, rate: rate, channels: 1, dek: seal.dek))
            let file = try files.create(path)
            chunk = file
            chunkIndex = index
            sink = made
            segmentsAppended = 0
            segmentsForced = 0
            partial.removeAll(keepingCapacity: true)
            pieceStartedAtMs = clock.nowMs()
            try files.write(file, made.headerBytes)
            try files.sync(file)
            try files.syncDirectory(audio)
            return file
        }
        let file = try files.create(path)
        chunk = file
        chunkIndex = index
        pieceStartedAtMs = clock.nowMs()
        try files.write(file, CAFAudio.header(rate: rate))
        try files.syncDirectory(audio)
        return file
    }

    // MARK: Sealed chunks

    /// L2: moves held samples before `end` into the open chunk's partial segment, sealing each
    /// whole segment and appending the drain's segments in one write. Samples never reach the
    /// file unsealed.
    private func sealHeld(upTo end: SampleCount) throws {
        let file = try openChunk()
        guard let sink else { return }
        let size = sink.segmentSize
        if partial.capacity < size { partial.reserveCapacity(size) }
        var batch: [UInt8] = []
        var sealed = 0
        var remaining = Int(end - written)
        while remaining > 0 {
            let n = min(remaining, held.count - heldHead, (size - partial.count) / 2)
            for k in heldHead..<(heldHead + n) {
                let value = UInt16(bitPattern: held[k])
                partial.append(UInt8(value & 0xFF))
                partial.append(UInt8(value >> 8))
            }
            heldHead = (heldHead + n) % held.count
            written += Int64(n)
            remaining -= n
            if partial.count == size {
                batch += try sink.segment(partial)
                sealed += 1
                partial.removeAll(keepingCapacity: true)
            }
        }
        guard sealed > 0 else { return }
        do {
            try files.write(file, batch)
        } catch {
            try chunkFailed(afterForce: false, cause: error)
            return
        }
        segmentsAppended += sealed
        appendedThisDrain = true
    }

    /// Forces the open sealed chunk, timing the force; a failure ends the chunk.
    private func forceChunk() throws {
        guard let file = chunk else { return }
        let started = forceClock.nanoseconds()
        do {
            try files.sync(file)
        } catch {
            try chunkFailed(afterForce: true, cause: error)
            return
        }
        let elapsed = forceClock.nanoseconds() &- started
        forces += 1
        longestForceNs = max(longestForceNs, elapsed)
        if elapsed > Self.forceMissNs {
            forceMisses += 1
            onForceMiss?(elapsed)
        }
        segmentsForced = segmentsAppended
    }

    /// L3: seals the partial segment as the final one, appends it, and forces the file.
    /// False when the chunk failed instead.
    private func finishSealedChunk() throws -> Bool {
        guard let file = chunk, let sink else { return false }
        let final = try sink.finish(partial)
        partial.removeAll(keepingCapacity: true)
        do {
            try files.write(file, final)
        } catch {
            try chunkFailed(afterForce: false, cause: error)
            return false
        }
        let before = failedChunks
        try forceChunk()
        return failedChunks == before
    }

    /// A failed or short write or force of the live chunk, in the same process. The chunk's
    /// writer seals nothing more; the file is forced once more, writing no byte; the
    /// segments the line may name are the verified prefix read back after a failed write
    /// whose force then succeeded, else only those a successful force covered. Those get an
    /// `open` piece line, the rest of the samples taken for the chunk a `gap` line, and the
    /// next drain opens a new chunk past them. The recording keeps listening. When the
    /// manifest cannot take these lines either, the capture stops with `capture_failed`.
    private func chunkFailed(afterForce: Bool, cause: Error) throws {
        guard let file = chunk, let index = chunkIndex, let id, let path = RecordingFolder.chunkPath(id, index), let seal else {
            throw cause
        }
        sink?.fail()
        var segments = segmentsForced
        if !afterForce, (try? files.sync(file)) != nil, case .success(let bytes)? = try? SealedFolder.boundedChunk(path, files: files),
           case .success(let opened) = seal.open(bytes) {
            segments = opened.verifiedSegments
        }
        files.close(file)
        chunk = nil
        chunkIndex = nil
        sink = nil
        partial.removeAll(keepingCapacity: true)
        failedChunks += 1
        let from = pieceStart
        let named = Int64(segments) * (rate / 5)
        let dropped = written - from - named
        // Until its line is in, a capture failure names this file's covered segments only.
        failedOpenPiece = (index, named)
        if named > 0 {
            try append(.piece(index: index, range: SampleRange(from, from + named), kind: .open, rate: rate, startedAtMs: pieceStartedAtMs))
        } else if var current = writer {
            current.skipPast(index: index)
            writer = current
        }
        failedOpenPiece = nil
        // The next chunk's name is durable before the gap's line: the failed file is never
        // again the highest, so no later run names its samples after the gap counted them.
        // Until the gap's line is in, the failed file's samples sit before the next chunk and
        // a later run can name them only where they were heard.
        if dropped > 0 {
            _ = try openChunk()
            try append(.event(.gap(droppedSamples: dropped), atMs: clock.nowMs()))
        }
        silences.removeAll { $0.to <= written }
        nextDiskCheck = written + SampleClock(rate: rate).samples(seconds: settings.diskCheckSeconds)
    }

    /// Closes the open piece at `position`: its samples are forced to disk, then its line.
    private func closePiece(at position: SampleCount, kind: CutKind) throws {
        let start = pieceStart
        guard position > start else { return }
        try writeHeld(upTo: position)
        if seal != nil {
            // A chunk that failed while its samples were written has its lines, and the next
            // piece starts after them, in a new chunk.
            let start = pieceStart
            guard position > start, chunk != nil, try finishSealedChunk(), let file = chunk, let index = chunkIndex else { return }
            try append(.piece(index: index, range: SampleRange(start, position), kind: kind, rate: rate, startedAtMs: pieceStartedAtMs))
            files.close(file)
            chunk = nil
            chunkIndex = nil
            sink = nil
            silences.removeAll { $0.to <= position }
            nextDiskCheck = position + SampleClock(rate: rate).samples(seconds: settings.diskCheckSeconds)
            return
        }
        guard let file = chunk, let index = chunkIndex else { return }
        if written > synced {
            try files.sync(file)
            synced = written
        }
        try append(.piece(index: index, range: SampleRange(start, position), kind: kind, rate: rate, startedAtMs: pieceStartedAtMs))
        files.close(file)
        chunk = nil
        chunkIndex = nil
        silences.removeAll { $0.to <= position }
        nextDiskCheck = position + SampleClock(rate: rate).samples(seconds: settings.diskCheckSeconds)
    }

    /// Closes the open piece at everything heard: a forced piece first if the hold-back took
    /// it past the longest piece.
    private func closeAtStop() throws {
        while heard - pieceStart > rules.maximum { try closePiece(at: pieceStart + rules.maximum, kind: .forced) }
        try closePiece(at: heard, kind: .stop)
    }

    // MARK: Lines

    /// Appends one manifest line: prepared, written, forced, and only then committed.
    private func append(_ entry: ManifestEntry) throws {
        guard var writer, let manifestFile else { throw CaptureError.notWritable }
        let prepared: ManifestWriter.Prepared
        switch writer.prepare(entry) {
        case .success(let line): prepared = line
        case .failure(let refusal): throw CaptureError.refused(refusal)
        }
        try files.write(manifestFile, prepared.bytes)
        try files.sync(manifestFile)
        guard writer.commit(prepared) else { throw CaptureError.refused(.format) }
        self.writer = writer
    }

    // MARK: Failure

    /// Runs `body`; a failure stops capture with a reason the status shows.
    private func run(_ body: () throws -> Void) {
        do {
            try body()
        } catch {
            fail(Self.captureError(error))
        }
    }

    /// Stops after a failure. The manifest is replayed again, its torn tail cut, and the
    /// capture failure written with the audio forced to disk, whose piece line follows; if
    /// the disk refuses that too, the launch scan does it later. Nothing is deleted.
    private func fail(_ reason: CaptureError) {
        guard failure == nil else { return }
        failure = reason
        listening = false
        setPower(false)
        source.stop()
        events.stopObserving()
        queue.close()
        pendingPause = nil
        if let id { recordFailure(id: id) }
        closeAll()
    }

    private func recordFailure(id: String) {
        guard let manifestPath = RecordingFolder.manifestPath(id), writer != nil else { return }
        let rate = rate
        do {
            if let manifestFile { files.close(manifestFile) }
            manifestFile = nil
            let bytes = try files.readAll(manifestPath)
            let replay = ManifestReplay.replay(bytes, identity: ManifestIdentity(id))
            if replay.tornTailBytes > 0 { try files.truncate(manifestPath, to: Int64(bytes.count - replay.tornTailBytes)) }
            guard let again = ManifestWriter(continuing: replay, piecesOnDisk: try RecordingFolder.chunksOnDisk(id, files: files)) else { return }
            writer = again
            manifestFile = try files.openForAppending(manifestPath)
            guard again.state.recording.phase == .listening else { return }
            // The open piece's audio on disk, unless its line made it into the file: the lowest
            // file holding audio above every named index. An empty file is no piece.
            var withAudio: [Int: Int64] = [:]
            var finished = false
            if let failedOpenPiece {
                // A live chunk failure whose lines could not be written: only the segments a
                // successful force covered, or that read back after one; none when that is 0.
                if failedOpenPiece.samples > 0 { withAudio[failedOpenPiece.index] = failedOpenPiece.samples }
            } else if let seal, let folder = RecordingFolder.folder(id) {
                sink?.fail()
                // Only the open chunk can be the open piece. After a force that succeeded, its
                // verified prefix read back; after one that failed, only the segments an
                // earlier force covered, never what the page cache returns.
                if let chunk, let index = chunkIndex {
                    if (try? files.sync(chunk)) != nil {
                        if let open = try SealedFolder.openPiece(in: folder, seal: seal, rate: rate, mode: again.state.header?.mode,
                                                                 named: again.highestNamedIndex, files: files), open.index == index {
                            withAudio[open.index] = open.samples
                            finished = open.complete
                        }
                    } else if segmentsForced > 0 {
                        withAudio[index] = Int64(segmentsForced) * (rate / 5)
                    }
                }
            } else {
                if let chunk { try? files.sync(chunk) }
                withAudio = try RecordingFolder.chunksWithAudio(id, files: files).mapValues(\.samples)
            }
            var flushed: Int64 = 0
            if let index = again.openPieceIndex(filesWithAudio: withAudio.keys), let samples = withAudio[index] {
                flushed = min(samples, ManifestFormat.maxPieceSamples(rate: rate))
            }
            try append(.event(.captureFailed(flushedSamples: flushed), atMs: clock.nowMs()))
            guard flushed > 0, let current = writer, let manifestFile else { return }
            if case .success(let prepared) = current.closeOpenPiece(flushedSamples: flushed, rate: rate, startedAtMs: pieceStartedAtMs,
                                                                     filesWithAudio: withAudio.keys, finished: finished) {
                try files.write(manifestFile, prepared.bytes)
                try files.sync(manifestFile)
                var next = current
                if next.commit(prepared) { writer = next }
            }
        } catch {
            // The launch scan finishes the crash path.
        }
    }

    private func closeAll() {
        if let chunk { files.close(chunk) }
        chunk = nil
        chunkIndex = nil
        sink?.fail()
        sink = nil
        if let manifestFile { files.close(manifestFile) }
        manifestFile = nil
        if let ownerLock { files.unlock(ownerLock) }
        ownerLock = nil
        listening = false
        setPower(false)
        events.listeningEnded()
    }

    private static func captureError(_ error: Error) -> CaptureError {
        if let error = error as? CaptureError { return error }
        if let error = error as? CaptureFileError { return .file(error) }
        return .file(.io(String(describing: error), 0))
    }
}

