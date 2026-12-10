// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// A reference to a Vapor record: `<kind>/<id>[#<fragment>][@<host>]`.
//
// - `kind`: 1 to 32 lowercase ASCII letters, digits, or `-`, starting with a letter.
// - `id`, `fragment`, and `host`: 1 to 256 ASCII letters, digits, `.`, `_`, `-`, `~`, and `%`
//   followed by two upper-case hex digits. An escape of a character the set already holds, of
//   `/`, or of a control character is refused, so a part has exactly one spelling; the decoded
//   bytes are UTF-8; a part made only of `.` and `-` (such as `.` or `..`), as written or
//   decoded, is refused.
// - A host has no upper-case letters: hosts compare without regard to case, so a host given in
//   upper case is stored and printed in lower case, and one written in upper case is not a
//   reference (reading it as one would change the text).
//
// A fragment (a revision or a part of the record) follows `#`; the origin host follows `@` and
// comes last. The set is ASCII and holds no character that a Markdown or URL reader decodes or
// ends a link at, so every reader follows the same record. A reference is made only when
// printing it and parsing the result gives the same reference.

public struct VaporReference: Sendable, Equatable, Hashable {
    public let kind: String
    public let id: String
    public let fragment: String?
    public let host: String?

    private init(unchecked kind: String, id: String, fragment: String?, host: String?) {
        self.kind = kind
        self.id = id
        self.fragment = fragment
        self.host = host
    }

    public init?(kind: String, id: String, fragment: String? = nil, host: String? = nil) {
        let host = host.map { String(decoding: $0.utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }, as: UTF8.self) }
        guard Self.validKind(kind), Self.validPart(id), fragment.map(Self.validPart) ?? true,
              host.map(Self.validHost) ?? true else { return nil }
        self.init(unchecked: kind, id: id, fragment: fragment, host: host)
        guard Self.parse(text) == self else { return nil }
    }

    /// The reference written in `text`, or nil when `text` is not exactly one reference.
    public static func parse(_ text: String) -> VaporReference? {
        let bytes = Array(text.utf8)
        guard let slash = bytes.firstIndex(of: 0x2F) else { return nil }
        var rest = bytes[(slash + 1)...]
        var host: String?
        if let at = rest.firstIndex(of: 0x40) {
            host = String(decoding: rest[(at + 1)...], as: UTF8.self)
            rest = rest[..<at]
        }
        var fragment: String?
        if let hash = rest.firstIndex(of: 0x23) {
            fragment = String(decoding: rest[(hash + 1)...], as: UTF8.self)
            rest = rest[..<hash]
        }
        let kind = String(decoding: bytes[..<slash], as: UTF8.self)
        let id = String(decoding: rest, as: UTF8.self)
        guard validKind(kind), validPart(id), fragment.map(validPart) ?? true, host.map(validHost) ?? true else {
            return nil
        }
        return VaporReference(unchecked: kind, id: id, fragment: fragment, host: host)
    }

    /// The reference as written.
    public var text: String {
        var result = kind + "/" + id
        if let fragment { result += "#" + fragment }
        if let host { result += "@" + host }
        return result
    }

    static func validKind(_ kind: String) -> Bool {
        let bytes = Array(kind.utf8)
        guard let first = bytes.first, (0x61...0x7A).contains(first), bytes.count <= 32 else { return false }
        return bytes.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }
    }

    static func validHost(_ host: String) -> Bool {
        validPart(host) && !host.utf8.contains { (0x41...0x5A).contains($0) }
    }

    static func validPart(_ part: String) -> Bool {
        let bytes = Array(part.utf8)
        guard !bytes.isEmpty, bytes.count <= 256 else { return false }
        var decoded: [UInt8] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x25 {
                guard index + 2 < bytes.count, let high = hexValue(bytes[index + 1]),
                      let low = hexValue(bytes[index + 2]) else { return false }
                let value = high << 4 | low
                // One spelling only: no escape of a character the set holds, of `/`, or of a control.
                if isUnreserved(value) || value == 0x2F || value < 0x20 || value == 0x7F { return false }
                decoded.append(value)
                index += 3
                continue
            }
            guard isUnreserved(byte) else { return false }
            decoded.append(byte)
            index += 1
        }
        if bytes.allSatisfy({ $0 == 0x2E || $0 == 0x2D }) || decoded.allSatisfy({ $0 == 0x2E || $0 == 0x2D }) {
            return false
        }
        var decoder = UTF8()
        var iterator = decoded.makeIterator()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue: continue
            case .emptyInput: return true
            case .error: return false
            }
        }
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        (0x61...0x7A).contains(byte) || (0x41...0x5A).contains(byte) || (0x30...0x39).contains(byte)
            || byte == 0x2E || byte == 0x5F || byte == 0x2D || byte == 0x7E
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        default: nil
        }
    }
}
