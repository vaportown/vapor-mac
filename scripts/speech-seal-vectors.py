#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Known-answer vectors for sealed audio files and the wrapped recording key, format 1.

Computed with Python's `cryptography` package (AESGCM, HKDF), independently of the Swift
sealer, which must reproduce them byte for byte. Run:

    uv run --no-project --with-requirements scripts/speech-seal-vectors.requirements.txt \
        python3 -I scripts/speech-seal-vectors.py > Tests/VaporMacCaptureTests/Fixtures/seal-vectors-v1.json

The fixture records, for each vector, the header, the file key, the nonce prefix, and for
every segment its index, final byte, nonce, associated data, and tag, plus the whole file
in hex for V3, V5, and K1 and the file's SHA-256 for the rest.
"""
import hashlib
import json
import struct

import cryptography
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

MAGIC = bytes([0x89, 0x56, 0x41, 0x55, 0x44, 0x0D, 0x0A, 0x1A])
KEY_MAGIC = bytes([0x89, 0x56, 0x4B, 0x45, 0x59, 0x0D, 0x0A, 0x1A])
RECORDING_KEY = bytes(range(0x00, 0x20))
DEVICE_KEY = bytes(range(0x40, 0x60))
KEK_ID = bytes.fromhex("0102030405060708")
DEK_ID = bytes.fromhex("1112131415161718")
RECORDING = "rec_01TESTVECTOR"
OTHER_RECORDING = "rec_02TESTVECTOR"
WRAP_NONCE = bytes(range(0x60, 0x6C))

VECTORS = [
    # name, kind, S, index, first, last, rate, channels, codec, bits, plaintext bytes
    ("V1", 1, 6400, 7, 7, 7, 16000, 1, 1, 16, 80000),
    ("V2", 1, 38400, 8, 8, 8, 48000, 2, 1, 16, 96000),
    ("V3", 1, 6400, 9, 9, 9, 16000, 1, 1, 16, 0),
    ("V4", 2, 65536, 7, 7, 7, 16000, 1, 2, 0, 131072),
    ("V5", 3, 65536, 0, 0, 9, 16000, 1, 2, 0, 1000),
]
WHOLE_FILE = {"V3", "V5"}


def salt(v):
    return bytes((32 * v + i) % 256 for i in range(32))


def plaintext(n):
    return bytes(k % 251 for k in range(n))


def header(kind, s, index, first, last, rate, channels, codec, bits, salt_bytes):
    return (MAGIC + bytes([1, kind, 1, 0]) + struct.pack(">HH", 80, 0) + struct.pack(">IIIII", s, index, first, last, rate)
            + bytes([channels, codec, bits, 0]) + DEK_ID + salt_bytes)


def id_bytes(recording):
    raw = recording.encode("ascii")
    return bytes([len(raw)]) + raw


def file_vector(number, spec):
    name, kind, s, index, first, last, rate, channels, codec, bits, length = spec
    head = header(kind, s, index, first, last, rate, channels, codec, bits, salt(number))
    okm = HKDF(algorithm=hashes.SHA256(), length=39, salt=salt(number), info=b"vapor-audio-file-v1").derive(RECORDING_KEY)
    key, prefix = okm[:32], okm[32:]
    data = plaintext(length)
    pieces = [data[i:i + s] for i in range(0, len(data) - len(data) % s, s)]
    pieces.append(data[len(pieces) * s:])
    out = bytearray(head)
    segments = []
    for i, piece in enumerate(pieces):
        final = 1 if i == len(pieces) - 1 else 0
        nonce = prefix + struct.pack(">I", i) + bytes([final])
        ad = head + id_bytes(RECORDING) + struct.pack(">I", i) + bytes([final])
        sealed = AESGCM(key).encrypt(nonce, piece, ad)
        out += sealed
        segments.append({"index": i, "final": final, "plaintext_bytes": len(piece), "nonce": nonce.hex(), "ad": ad.hex(), "tag": sealed[-16:].hex()})
    vector = {
        "name": name,
        "salt_v": number,
        "fields": {"kind": kind, "segment_size": s, "index": index, "first": first, "last": last, "rate": rate,
                   "channels": channels, "codec": codec, "bits": bits, "dek_id": DEK_ID.hex()},
        "plaintext_bytes": length,
        "header": head.hex(),
        "file_key": key.hex(),
        "nonce_prefix": prefix.hex(),
        "segments": segments,
        "file_bytes": len(out),
        "file_sha256": hashlib.sha256(out).hexdigest(),
    }
    if name in WHOLE_FILE:
        vector["file"] = bytes(out).hex()
    return vector


def key_vector():
    bound = KEY_MAGIC + bytes([1, 1, 0, 0]) + KEK_ID + DEK_ID
    ad = bound + id_bytes(RECORDING)
    sealed = AESGCM(DEVICE_KEY).encrypt(WRAP_NONCE, RECORDING_KEY, ad)
    out = bound + WRAP_NONCE + sealed
    other_ad = bound + id_bytes(OTHER_RECORDING)
    try:
        AESGCM(DEVICE_KEY).decrypt(WRAP_NONCE, sealed, other_ad)
        k2_fails = False
    except Exception:
        k2_fails = True
    return {
        "name": "K1",
        "kek_id": KEK_ID.hex(),
        "dek_id": DEK_ID.hex(),
        "nonce": WRAP_NONCE.hex(),
        "ad": ad.hex(),
        "file": out.hex(),
        "file_sha256": hashlib.sha256(out).hexdigest(),
        "k2_recording": OTHER_RECORDING,
        "k2_fails": k2_fails,
    }


def main():
    fixture = {
        "format": "vapor sealed audio, version 1",
        "computed_with": "python cryptography " + cryptography.__version__,
        "recording": RECORDING,
        "recording_key": RECORDING_KEY.hex(),
        "device_key": DEVICE_KEY.hex(),
        "plaintext": "byte k is k mod 251, from 0 for each file",
        "salt": "salt of vector v has byte i = (32 * v + i) mod 256",
        "vectors": [file_vector(n + 1, spec) for n, spec in enumerate(VECTORS)],
        "key_file": key_vector(),
    }
    print(json.dumps(fixture, indent=1, sort_keys=True))


if __name__ == "__main__":
    main()
