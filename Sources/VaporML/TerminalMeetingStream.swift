// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import Darwin
import Foundation

/// The terminal receives only the new, confirmed words. The sequence at finish
/// lets it detect a lost line even if no later segment arrives.
struct TerminalMeetingStream {
    static let startLine = Data("meeting-v1\n".utf8)
    static let maximumSeconds = 4 * 60 * 60
    static let maximumBytes = 1_048_576

    struct Event: Encodable, Equatable {
        let kind: String
        let text: String
        let sequence: Int?

        init(_ kind: String, _ text: String = "", sequence: Int? = nil) {
            self.kind = kind
            self.text = text
            self.sequence = sequence
        }
    }

    private var confirmed = ""
    private var lastPreview = ""
    private var sequence = 0
    private(set) var closed = false

    // spec[impl app.notes.transcribe]
    mutating func update(_ committed: String, preview: String) -> [Event] {
        guard !closed else { return [] }
        let count = confirmed.utf8.count
        guard committed.utf8.count <= Self.maximumBytes else {
            return fail("Meeting transcript reached the Notes size limit.")
        }
        guard committed.utf8.starts(with: confirmed.utf8) else {
            return fail("The recorder changed already confirmed words.")
        }
        var events: [Event] = []
        if committed.utf8.count > count {
            var extra = String(decoding: committed.utf8.dropFirst(count), as: UTF8.self).unicodeScalars[...]
            while !extra.isEmpty {
                let part = extra.prefix(4096)
                sequence += 1
                events.append(Event("confirmed", String(part), sequence: sequence))
                extra = extra[part.endIndex...]
            }
            confirmed = committed
            lastPreview = ""
        }
        let caption = String(preview.unicodeScalars.prefix(2048))
        if caption != lastPreview {
            events.append(Event("preview", caption))
            lastPreview = caption
        }
        return events
    }

    mutating func finish(_ words: String, interrupted: Bool) -> [Event] {
        let events = update(words, preview: "")
        guard !closed else { return events }
        if interrupted { return events + fail("Meeting recording was interrupted.") }
        closed = true
        return events + [Event("finished", sequence: sequence)]
    }

    private mutating func fail(_ message: String) -> [Event] {
        closed = true
        return [Event("error", message)]
    }
}

/// A flag alone cannot begin a meeting. The foreground terminal must keep
/// both pipes open and send its start line after the person confirms.
enum TerminalMeetingGate {
    static func foreground() -> Bool {
        let tty = open("/dev/tty", O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard tty >= 0 else { return false }
        defer { close(tty) }
        return getppid() > 1 && tcgetpgrp(tty) == getpgrp()
    }

    /// A quiet meeting may have no output to write for minutes. A full pipe
    /// still has a listener, so only a hangup or error ends capture.
    static func hasReader(_ fd: Int32) -> Bool {
        guard fd >= 0 else { return false }
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        return poll(&descriptor, 1, 0) >= 0 && descriptor.revents & Int16(POLLHUP | POLLERR | POLLNVAL) == 0
    }

    static func connected() -> Bool {
        foreground() && hasReader(STDOUT_FILENO)
    }

    static func admit(input: Int32, output: Int32, foreground: Bool, timeout: Int32 = 5000) -> Bool {
        func pipe(_ fd: Int32) -> Bool {
            var info = stat()
            return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFIFO
        }
        guard foreground, pipe(input), pipe(output), hasReader(output) else { return false }
        var descriptor = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, timeout) == 1, descriptor.revents == Int16(POLLIN) else { return false }
        let start = TerminalMeetingStream.startLine
        var received = [UInt8](repeating: 0, count: start.count + 1)
        let size = received.withUnsafeMutableBytes { read(input, $0.baseAddress, $0.count) }
        guard size == start.count, received.prefix(size).elementsEqual(start) else { return false }
        // A suspended terminal must never block the recording timer on a full pipe.
        let flags = fcntl(output, F_GETFL)
        return flags >= 0 && fcntl(output, F_SETFL, flags | O_NONBLOCK) == 0 && hasReader(output)
    }
}
#endif
