// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporSpeechCore
import XPC

// One speech-service line in one XPC message: a dictionary whose one string, `line`, holds the
// codec's line (`SpeechWire`) without its newline. The message is the boundary.

public enum SpeechXPCMessage {
    public static let key = "line"

    /// A new message holding `line`, whose trailing newline is dropped.
    public static func make(_ line: [UInt8]) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        set(line, in: message)
        return message
    }

    /// The reply to `request`, holding `line`; nil when `request` awaits none.
    public static func reply(to request: xpc_object_t, _ line: [UInt8]) -> xpc_object_t? {
        guard let message = xpc_dictionary_create_reply(request) else { return nil }
        set(line, in: message)
        return message
    }

    private static func set(_ line: [UInt8], in message: xpc_object_t) {
        var bytes = line
        if bytes.last == UInt8(ascii: "\n") { bytes.removeLast() }
        bytes.append(0)
        bytes.withUnsafeBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buffer.count) { xpc_dictionary_set_string(message, key, $0) }
        }
    }

    /// The line a message holds, or nil when it is not a dictionary with a `line` string of at
    /// most `SpeechWire.maxLineBytes` bytes.
    public static func line(of message: xpc_object_t) -> [UInt8]? {
        guard xpc_get_type(message) == XPC_TYPE_DICTIONARY, let text = xpc_dictionary_get_string(message, key) else { return nil }
        let count = strnlen(text, SpeechWire.maxLineBytes)
        guard count < SpeechWire.maxLineBytes else { return nil }
        return text.withMemoryRebound(to: UInt8.self, capacity: count) { Array(UnsafeBufferPointer(start: $0, count: count)) }
    }
}
