// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class SpaceServiceTests: XCTestCase {
    private let id = "bbab8537-801e-4b8c-a36f-7d0db169c577"
    private let item = "498c77c5-ad8b-4cc6-9746-c49beed1387c"
    private let code = "vps_" + String(repeating: "a", count: 32)

    // spec[verify shared-space.post.address]
    func testAddressIsOnlyTwoIDs() throws {
        let address = "vapor://spaces/\(id)/items/\(item)"
        let parsed = try XCTUnwrap(SpaceAddress(address))
        XCTAssertEqual(parsed.space, id)
        XCTAssertEqual(parsed.item, item)
        XCTAssertEqual(parsed.text, address)
        for input in [address + "?invite=abc", address + "#key", address + "/", address.uppercased(),
                      address.replacingOccurrences(of: id, with: code),
                      address.replacingOccurrences(of: "items", with: "apps")] {
            XCTAssertNil(SpaceAddress(input))
        }
        XCTAssertTrue(SpaceAddress.isCode(code))
        XCTAssertFalse(SpaceAddress.isCode(code + "\r\n"))
    }

    // spec[verify shared-space.post.preview]
    func testCommandsEncodeOnlyExplicitFields() throws {
        let person = SpaceMember(id: id, label: "Member", role: "member")
        let invite = SpaceInvite(id: item, spaceId: id, name: "Space", code: nil, expiresAtMs: 3)
        let post = try JSONDecoder().decode(SpaceItem.self, from: Data("""
        {"id":"\(item)","author":"\(id)","authorLabel":"Private author","revision":3,
         "title":"Hello","note":"Line 1\\nLine 2","url":"https://example.org","date":"","tag":""}
        """.utf8))
        let space = SpaceDetail(id: id, name: "Space", role: "member", me: id, generation: item, archived: false,
                                audience: 19, nowMs: 91, members: [person], invites: [invite], items: [post],
                                offers: [], transferTo: nil)
        let base: Set<String> = ["action", "requestId", "code"]
        let member = base.union(["spaceId", "generation", "audience", "reviewedAtMs"])
        let examples: [(SpaceChange, Set<String>)] = [
            (.create("Space", "Name"), base.union(["name", "label"])),
            (.accept(invite, "Name"), base.union(["spaceId", "inviteId", "label"])),
            (.decline(invite), base.union(["spaceId", "inviteId"])),
            (.invite(code), member.union(["recipient"])),
            (.revoke(invite), member.union(["inviteId"])),
            (.transfer(person), member.union(["memberId"])), (.remove(person), member.union(["memberId"])),
            (.acceptTransfer, member), (.cancelTransfer, member), (.leave, member), (.archive, member),
            (.add(post.values), member.union(["fields"])),
            (.edit(post, post.values), member.union(["itemId", "revision", "fields"])),
            (.delete(post), member.union(["itemId", "revision"])),
        ]
        for (action, keys) in examples {
            let command = SpaceCommand(code: code, detail: space, change: action)
            let data = try command.bytes()
            XCTAssertEqual(try command.bytes(), data)
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(text.contains("\\/"))
            XCTAssertFalse(text.contains("\n"))
            XCTAssertFalse(text.contains("Private author"))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(json.keys), keys)
            XCTAssertEqual(json["action"] as? String, action.action)
            XCTAssertTrue(SpaceAddress.isID(command.requestId))
            if keys.contains("revision") { XCTAssertEqual(json["revision"] as? Int, 3) }
            if keys.contains("fields") {
                let fields = try XCTUnwrap(json["fields"] as? [String: String])
                XCTAssertEqual(fields, ["title": "Hello", "note": "Line 1\nLine 2",
                                        "url": "https://example.org", "date": "", "tag": ""])
            }
        }
        XCTAssertThrowsError(try SpaceCommand(code: code, detail: nil, change: .add(post.values)).bytes())
    }

    #if canImport(Darwin)
    // spec[verify shared-space.access]
    func testNoCookiesCacheOrRedirectableAuthorityInAddress() throws {
        let config = SpaceService.configuration()
        XCTAssertEqual(config.tlsMinimumSupportedProtocolVersion, .TLSv13)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertNil(config.urlCache)
        XCTAssertFalse(config.httpShouldSetCookies)
        let bytes = Data("{}".utf8)
        for operation in [SpaceRequest.index, .detail(id: id, code: code), .submit(bytes)] {
            let request = try SpaceService.request(operation, token: "fixture")
            XCTAssertEqual(request.url?.absoluteString, "https://vapor.town/api/native/spaces")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertFalse(request.httpShouldHandleCookies)
            if case .detail = operation {
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Vapor-Space"), id)
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Vapor-Space-Reader"), code)
            } else {
                XCTAssertNil(request.value(forHTTPHeaderField: "X-Vapor-Space"))
                XCTAssertNil(request.value(forHTTPHeaderField: "X-Vapor-Space-Reader"))
            }
            if case .submit = operation {
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                XCTAssertEqual(request.httpBody, bytes)
            } else { XCTAssertEqual(request.httpMethod, "GET") }
        }
        XCTAssertThrowsError(try SpaceService.request(.index, token: ""))
        XCTAssertThrowsError(try SpaceService.request(.detail(id: id, code: "x\n"), token: "fixture"))
    }
    #endif
}
