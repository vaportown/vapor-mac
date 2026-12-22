// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

/// The iPhone reads chapters and file blocks over one connection. Start a
/// fresh schedule after each verified page. Only the last request's chapter
/// number, activity revision and deadlines survive between blocks.
// spec[impl session.timeline.live-history]
public struct SharedChapterRefresh: Sendable {
    public enum Step: Equatable, Sendable { case page, block, wait }

    private let expand: Int?
    private let revision: Int
    private let activity: ContinuousClock.Instant
    private let deadline: ContinuousClock.Instant
    private var transferred = false

    public init(expand: Int?, revision: Int, issued: ContinuousClock.Instant,
                received: ContinuousClock.Instant, idle: Bool) {
        self.expand = expand
        self.revision = revision
        activity = issued + .seconds(1)
        deadline = received + .seconds(idle ? 5 : 2)
    }

    public mutating func next(at now: ContinuousClock.Instant, expand: Int?, revision: Int,
                              transferring: Bool) -> Step {
        let due = self.expand != expand || now >= deadline || (self.revision != revision && now >= activity)
        // A busy conversation still lets the preview advance. Once a block
        // finishes, honor a due read before requesting any further blocks.
        if transferring && (!transferred || !due) {
            transferred = true
            return .block
        }
        // Confirm the offers again immediately after the last block.
        return transferred || due ? .page : .wait
    }
}
