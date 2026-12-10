// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
import Foundation
#if canImport(Security)
import Security
#endif

public enum OfficialPluginCatalog {
    public static let publisher = "d8b47631f9c92db4dd6e2e67386e7ed83e6d9819e5ff6592ea66cb60388604e7"
    private static let base = URL(string: "https://registry.vapor.town/")!

    private final class OriginOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func fetch(_ path: String, limit: Int) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        #if canImport(Security)
        config.tlsMinimumSupportedProtocolVersion = .TLSv13
        #endif
        let session = URLSession(configuration: config, delegate: OriginOnly(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(from: base.appendingPathComponent(path))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              response.expectedContentLength <= limit else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in stream {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }

    public static func list() async throws -> [RegistryPackage] {
        let data = try await fetch("index.json", limit: 131_072)
        let index = try JSONDecoder().decode(RegistryIndex.self, from: data)
        guard index.schema == 1, index.packages.count <= 256 else { throw RegistryError.version }
        for package in index.packages {
            try package.validate()
            guard package.publisher == publisher, package.id.hasPrefix("@vapor/") else { throw RegistryError.mismatchedPackage }
        }
        return index.packages
    }

    public static func bytes(_ package: RegistryPackage) async throws -> Data {
        try package.validate()
        guard package.publisher == publisher, package.id.hasPrefix("@vapor/") else { throw RegistryError.mismatchedPackage }
        let data = try await fetch("blobs/" + package.sha256 + ".vpkg", limit: Int(package.bytes))
        try verify(data, against: package)
        return data
    }

    public static func verify(_ data: Data, against package: RegistryPackage) throws {
        guard data.count == package.bytes, SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == package.sha256 else {
            throw RegistryError.mismatchedPackage
        }
    }
}
#endif
