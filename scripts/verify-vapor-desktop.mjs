// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// Verify the exact bytes that the shipped Sparkle client will receive. Run without credentials.
import assert from "node:assert/strict";
import { createPublicKey, verify } from "node:crypto";
import { readFileSync } from "node:fs";

const [directory, version, build, publicKey] = process.argv.slice(2);
const key = createPublicKey({
  key: { kty: "OKP", crv: "Ed25519", x: Buffer.from(publicKey, "base64").toString("base64url") },
  format: "jwk",
});
const read = (name) => readFileSync(`${directory}/${name}`);
const feed = read("appcast.xml");
const xml = feed.toString("utf8");
const trailer = /<!-- sparkle-signatures:\s*edSignature: (\S+)\s*length: (\d+)\s*-->\s*$/.exec(xml);
assert(trailer, "Missing feed signature");
const length = Number(trailer[2]);
assert.equal(feed.subarray(length).toString().trim(), trailer[0].trim());
assert(verify(null, feed.subarray(0, length), key, Buffer.from(trailer[1], "base64")), "Feed signature");
assert(xml.includes("<sparkle:bundleIdentifier>town.vapor.app</sparkle:bundleIdentifier>"));
assert(xml.includes(`<sparkle:version>${build}</sparkle:version>`));
assert(xml.includes(`<sparkle:shortVersionString>${version}</sparkle:shortVersionString>`));
const name = `Vapor-${version}-macos.zip`;
const url = `https://github.com/vaportown/vapor/releases/download/desktop-v${version}-${build}/${name}`;
const archive = read(name);
assert(xml.includes(`<enclosure url="${url}" length="${archive.length}"`));
const [, signature] = /sparkle:edSignature="([^"]+)"/.exec(xml);
assert(verify(null, archive, key, Buffer.from(signature, "base64")), "Archive signature");
