// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// Chips: images, files, and references held in a composer's text as Markdown links.
//
//   image      ![<label>](att:<attachment id>)
//   file       [<label>](att:<attachment id>)
//   reference  [<label>](vapor://<kind>/<id>[#<fragment>][@<host>])
//
// A chip is exactly this text in the body. Parsing is total: anything else, including a link
// with another destination or a malformed reference, is not a chip and stays text. A chip
// keeps its label as written (escapes included), so printing a parsed chip gives back the
// same characters. A label holds no line break, no unescaped bracket or backtick, no
// character reference (`&amp;`), and no hidden character (a zero-width joiner only inside an
// emoji sequence), so
// the name the composer shows is the name a CommonMark reader shows; the target is ASCII
// with nothing a reader decodes, so every reader follows the same record.

/// What a chip points at.
public enum ComposerChipTarget: Sendable, Equatable, Hashable {
    /// A row of the writing's attachments: `att:<id>`, 1 to 64 ASCII letters, digits, `.`, `_`, or `-`.
    case attachment(String)
    /// A Vapor record: `vapor://<reference>`.
    case reference(VaporReference)

    static let attachmentScheme = "att:"
    static let referenceScheme = "vapor://"

    /// The target written as a link destination, or nil when `destination` is not a chip's.
    public static func parse(_ destination: String) -> ComposerChipTarget? {
        if destination.hasPrefix(attachmentScheme) {
            let id = String(destination.dropFirst(attachmentScheme.count))
            return validAttachment(id) ? .attachment(id) : nil
        }
        if destination.hasPrefix(referenceScheme) {
            return VaporReference.parse(String(destination.dropFirst(referenceScheme.count))).map(Self.reference)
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
        id.utf8.count <= 64 && VaporReference.validPart(id)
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

    /// A chip for `name`, with `[`, `]`, `` ` ``, `&`, and `\` escaped. The name is never altered:
    /// nil when it holds a line break or a hidden character (`MarkdownInline.isChipLabel`), or
    /// an image does not name an attachment.
    public static func make(name: String, target: ComposerChipTarget, image: Bool = false) -> ComposerChip? {
        var label = ""
        for scalar in name.unicodeScalars {
            switch scalar {
            case "[", "]", "`", "&", "\\": label += "\\" + String(scalar)
            default: label.unicodeScalars.append(scalar)
            }
        }
        guard let chip = ComposerChip(isImage: image, label: label, target: target), chip.name.utf8.elementsEqual(name.utf8) else {
            return nil
        }
        return chip
    }

    private init(unchecked isImage: Bool, label: String, target: ComposerChipTarget) {
        self.isImage = isImage
        self.label = label
        self.target = target
    }

    /// A chip, made only when printing it and parsing the result gives back the same chip.
    init?(isImage: Bool, label: String, target: ComposerChipTarget) {
        self.init(unchecked: isImage, label: label, target: target)
        guard Self.parse(source) == self else { return nil }
    }

    /// A chip found by the scanner, already known to be exactly its source.
    static func found(isImage: Bool, label: String, target: ComposerChipTarget) -> ComposerChip? {
        if isImage, case .reference = target { return nil }
        guard target.fitsLinkDestination, MarkdownInline.isChipLabel(Array(label.utf16)[...]) else { return nil }
        return ComposerChip(unchecked: isImage, label: label, target: target)
    }

    /// The chip written as exactly `source`, or nil when `source` is anything else.
    public static func parse(_ source: String) -> ComposerChip? {
        let units = Array(source.utf16)
        guard let link = MarkdownInline.link(in: units[...], at: 0), link.range == 0..<units.count else { return nil }
        return link.chip
    }
}
