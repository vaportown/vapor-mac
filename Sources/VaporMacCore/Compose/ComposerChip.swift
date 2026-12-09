// Chips: images, files, and references held in a composer's text as Markdown links.
//
//   image      ![<label>](att:<attachment id>)
//   file       [<label>](att:<attachment id>)
//   reference  [<label>](vapor://<kind>/<id>[#<fragment>][@<host>])
//
// A chip is exactly this text in the body. Parsing is total: anything else, including a link
// with another destination or a malformed reference, is not a chip and stays text. A chip
// keeps its label as written (escapes included), so printing a parsed chip gives back the
// same characters.

/// A reference to a Vapor record: `<kind>/<id>[#<fragment>][@<host>]`.
///
/// `kind` is 1 to 32 lowercase ASCII letters, digits, or `-`. `id` is 1 to 256 UTF-8 bytes
/// with no whitespace, control character, `#`, or `@`; it may hold `/` (the first `/` ends the
/// kind). A fragment (a revision or a part of the record) follows `#`; the origin host follows
/// `@` and comes last.
public struct ComposeReference: Sendable, Equatable, Hashable {
    public let kind: String
    public let id: String
    public let fragment: String?
    public let host: String?

    public init?(kind: String, id: String, fragment: String? = nil, host: String? = nil) {
        guard Self.validKind(kind), Self.validPart(id), fragment.map(Self.validPart) ?? true,
              host.map(Self.validHost) ?? true else { return nil }
        self.kind = kind
        self.id = id
        self.fragment = fragment
        self.host = host
    }

    /// The reference written in `text`, or nil when `text` is not exactly one reference.
    public static func parse(_ text: String) -> ComposeReference? {
        guard let slash = text.firstIndex(of: "/") else { return nil }
        let kind = String(text[..<slash])
        var rest = Substring(text[text.index(after: slash)...])
        var host: String?
        if let at = rest.firstIndex(of: "@") {
            host = String(rest[rest.index(after: at)...])
            rest = rest[..<at]
        }
        var fragment: String?
        if let hash = rest.firstIndex(of: "#") {
            fragment = String(rest[rest.index(after: hash)...])
            rest = rest[..<hash]
        }
        return ComposeReference(kind: kind, id: String(rest), fragment: fragment, host: host)
    }

    /// The reference as written: parsing it gives back this reference.
    public var text: String {
        var result = kind + "/" + id
        if let fragment { result += "#" + fragment }
        if let host { result += "@" + host }
        return result
    }

    static func validKind(_ kind: String) -> Bool {
        !kind.isEmpty && kind.utf8.count <= 32
            && kind.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }
    }

    static func validPart(_ part: String) -> Bool {
        !part.isEmpty && part.utf8.count <= 256 && part.unicodeScalars.allSatisfy { scalar in
            !scalar.properties.isWhitespace && scalar.properties.generalCategory != .control
                && scalar != "#" && scalar != "@"
        }
    }

    static func validHost(_ host: String) -> Bool {
        !host.isEmpty && host.utf8.count <= 253 && host.utf8.allSatisfy { byte in
            (0x61...0x7A).contains(byte) || (0x41...0x5A).contains(byte) || (0x30...0x39).contains(byte)
                || byte == 0x2D || byte == 0x2E || byte == 0x5F
        }
    }
}

/// What a chip points at.
public enum ComposerChipTarget: Sendable, Equatable, Hashable {
    /// A row of the writing's attachments: `att:<id>`, 1 to 64 ASCII letters, digits, `.`, `_`, or `-`.
    case attachment(String)
    /// A Vapor record: `vapor://<reference>`.
    case reference(ComposeReference)

    static let attachmentScheme = "att:"
    static let referenceScheme = "vapor://"

    /// The target written as a link destination, or nil when `destination` is not a chip's.
    public static func parse(_ destination: String) -> ComposerChipTarget? {
        if destination.hasPrefix(attachmentScheme) {
            let id = String(destination.dropFirst(attachmentScheme.count))
            return validAttachment(id) ? .attachment(id) : nil
        }
        if destination.hasPrefix(referenceScheme) {
            return ComposeReference.parse(String(destination.dropFirst(referenceScheme.count))).map(Self.reference)
        }
        return nil
    }

    public var destination: String {
        switch self {
        case .attachment(let id): Self.attachmentScheme + id
        case .reference(let reference): Self.referenceScheme + reference.text
        }
    }

    static func validAttachment(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64 && id.utf8.allSatisfy { byte in
            (0x61...0x7A).contains(byte) || (0x41...0x5A).contains(byte) || (0x30...0x39).contains(byte)
                || byte == 0x2D || byte == 0x2E || byte == 0x5F
        }
    }

    /// Whether the destination can sit inside a Markdown link without ending it early.
    var fitsLinkDestination: Bool {
        !destination.utf16.contains(where: MarkdownInline.endsDestination)
    }
}

/// One chip: an image, a file, or a reference, written as a Markdown link.
public struct ComposerChip: Sendable, Equatable, Hashable {
    public enum Kind: String, Sendable, Codable { case image, file, reference }

    /// True for `![…](…)`. Only an attachment can be an image.
    public let isImage: Bool
    /// The label as written between the brackets, backslash escapes included.
    public let label: String
    public let target: ComposerChipTarget

    public var kind: Kind {
        if isImage { return .image }
        if case .reference = target { return .reference }
        return .file
    }

    /// The label as shown: backslash escapes of ASCII punctuation resolved.
    public var name: String {
        var units: [UInt16] = []
        let source = Array(label.utf16)
        var index = 0
        while index < source.count {
            if source[index] == 0x5C, index + 1 < source.count, ComposeUnits.isASCIIPunctuation(source[index + 1]) {
                index += 1
            }
            units.append(source[index])
            index += 1
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// The chip as it is stored in the body.
    public var source: String {
        (isImage ? "![" : "[") + label + "](" + target.destination + ")"
    }

    /// A chip for `name`, with `[`, `]`, `` ` ``, and `\` escaped and line breaks replaced by spaces.
    /// Nil when the target cannot be written inside a link, or an image does not name an attachment.
    public static func make(name: String, target: ComposerChipTarget, image: Bool = false) -> ComposerChip? {
        var label = ""
        for scalar in name.unicodeScalars {
            switch scalar {
            case "[", "]", "`", "\\": label += "\\" + String(scalar)
            case "\n", "\r": label += " "
            default: label.unicodeScalars.append(scalar)
            }
        }
        return ComposerChip(isImage: image, label: label, target: target)
    }

    init?(isImage: Bool, label: String, target: ComposerChipTarget) {
        if isImage, case .reference = target { return nil }
        guard target.fitsLinkDestination, MarkdownInline.isChipLabel(Array(label.utf16)[...]) else { return nil }
        self.isImage = isImage
        self.label = label
        self.target = target
    }

    /// The chip written as exactly `source`, or nil when `source` is anything else.
    public static func parse(_ source: String) -> ComposerChip? {
        let units = Array(source.utf16)
        guard let link = MarkdownInline.link(in: units[...], at: 0), link.range == 0..<units.count else { return nil }
        return link.chip
    }
}
