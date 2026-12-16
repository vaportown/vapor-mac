// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit)
import CryptoKit
import Foundation
import ImageIO

/// A failed exchange ends that attempt. The caller must discard outstanding input.
public enum TabLinkError: Error, Sendable {
    case invalid, unauthorized, expired, unavailable
}

/// Pairing binds all four Cloud Relay identifiers. Host names compare byte for byte,
/// even if Unicode considers two spellings equivalent.
public struct TabContext: Codable, Equatable, Sendable {
    public let ownerID: String
    public let hostID: String
    public let hostDeviceID: String
    public let deviceID: String

    public init(ownerID: String, hostID: String, hostDeviceID: String, deviceID: String) throws {
        for id in [ownerID, hostDeviceID, deviceID] {
            guard (1...128).contains(id.utf8.count), id.utf8.allSatisfy({
                switch $0 {
                case 48...57, 65...90, 97...122, 45, 95: true
                default: false
                }
            }) else { throw TabLinkError.invalid }
        }
        guard hostDeviceID != deviceID, Self.validHost(hostID) else { throw TabLinkError.invalid }
        self.ownerID = ownerID
        self.hostID = hostID
        self.hostDeviceID = hostDeviceID
        self.deviceID = deviceID
    }

    static func validHost(_ id: String) -> Bool {
        (1...256).contains(id.utf8.count) && !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(ownerID: fields.decode(String.self, forKey: .ownerID),
                      hostID: fields.decode(String.self, forKey: .hostID),
                      hostDeviceID: fields.decode(String.self, forKey: .hostDeviceID),
                      deviceID: fields.decode(String.self, forKey: .deviceID))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ownerID == rhs.ownerID && lhs.hostID.utf8.elementsEqual(rhs.hostID.utf8)
            && lhs.hostDeviceID == rhs.hostDeviceID && lhs.deviceID == rhs.deviceID
    }
}

/// Only public pins and routing identifiers survive a view. Neither the pairing
/// secret nor an open view may be reconstructed from a saved peer.
public struct TabPeer: Codable, Equatable, Sendable {
    public let context: TabContext
    public let hostPublicKey: Data
    public let viewerPublicKey: Data

    init(context: TabContext, hostPublicKey: Data, viewerPublicKey: Data) throws {
        _ = try Pins(hostID: context.hostID, host: hostPublicKey, viewer: viewerPublicKey)
        self.context = context
        self.hostPublicKey = hostPublicKey
        self.viewerPublicKey = viewerPublicKey
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(context: fields.decode(TabContext.self, forKey: .context),
                      hostPublicKey: fields.decode(Data.self, forKey: .hostPublicKey),
                      viewerPublicKey: fields.decode(Data.self, forKey: .viewerPublicKey))
    }
}

/// All coordinates refer to the displayed revision. A positive fraction moves down.
public enum TabCommand: Equatable, Sendable {
    case poll
    case updates
    /// Establish a receive-only path after opening the tab. Relay polls
    /// permanently switch this view back to relay delivery.
    case startLocal
    case heartbeat
    case localUpdate
    case tap(x: Double, y: Double, revision: UInt64)
    case scroll(fraction: Double, revision: UInt64)
    case stop
    case returnToAgent(revision: UInt64)
}

public enum TabReply: Equatable, Sendable {
    case frame(TabFrame)
    case unchanged
    /// No screen data crosses the relay while local updates are active.
    /// After a tap or scroll, wait for a refresh before taking another input.
    case acknowledged
    case ended
}

public enum TabHostEvent: Equatable, Sendable {
    case paired(TabPeer, Data)
    case reply(Data)
    case command(UUID, TabCommand)
}

public struct TabFrame: Equatable, Sendable {
    /// The JPEG covers the replacement region or the full tab on a keyframe.
    public let jpeg: Data
    public let region: TabRegion?
    public let width: Int
    public let height: Int
    public let origin: String
    public let revision: UInt64

    static let maxBytes = 480 * 1024

    public init(jpeg: Data, width: Int, height: Int, origin: String, revision: UInt64,
                region: TabRegion? = nil) throws {
        if let region {
            guard region.x + region.width <= width, region.y + region.height <= height,
                  region.base < revision else { throw TabLinkError.invalid }
        }
        // Inspect the encoded dimensions before either side allocates a decoded image.
        guard revision > 0, (1...4096).contains(width), (1...4096).contains(height),
              width * height <= 8_388_608, Self.validOrigin(origin),
              (4...Self.maxBytes).contains(jpeg.count),
              jpeg.starts(with: [0xff, 0xd8]), jpeg.suffix(2).elementsEqual([0xff, 0xd9]),
              let source = CGImageSourceCreateWithData(jpeg as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) == "public.jpeg" as CFString,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              info[kCGImagePropertyPixelWidth] as? Int == (region?.width ?? width),
              info[kCGImagePropertyPixelHeight] as? Int == (region?.height ?? height),
              (info[kCGImagePropertyOrientation] as? Int ?? 1) == 1
        else { throw TabLinkError.invalid }
        self.region = region
        self.jpeg = jpeg
        self.width = width
        self.height = height
        self.origin = origin
        self.revision = revision
    }

    private static func validOrigin(_ value: String) -> Bool {
        guard value.utf8.count <= 512, value.utf8.allSatisfy({ (33...126).contains($0) }),
              let url = URLComponents(string: value), let host = url.host,
              !host.isEmpty, host == host.lowercased(), !host.contains("%"),
              url.port.map({ (1...65535).contains($0) && $0 != 443 }) ?? true else { return false }
        return value == "https://" + host + (url.port.map { ":\($0)" } ?? "")
    }
}
#endif
