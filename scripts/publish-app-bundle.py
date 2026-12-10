#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Publish a staged macOS app atomically, leaving the previous app at the staging path."""
import ctypes
import errno
import os
from pathlib import Path
import sys


# Darwin sys/stdio.h.
RENAME_SWAP = 0x00000002
RENAME_EXCL = 0x00000004


def publish(staging, target):
    if not staging.is_dir() or staging.is_symlink() or staging.suffix != ".app" or target.suffix != ".app":
        raise ValueError("Expected a staged application and an application destination")
    rename = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True).renamex_np
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    # RENAME_EXCL handles first install without overwriting
    # a concurrent publication. RENAME_SWAP replaces two complete directory trees.
    source_bytes, target_bytes = os.fsencode(staging), os.fsencode(target)
    if rename(source_bytes, target_bytes, RENAME_EXCL) == 0:
        return
    error = ctypes.get_errno()
    if error == errno.EEXIST and target.is_dir() and not target.is_symlink():
        if rename(source_bytes, target_bytes, RENAME_SWAP) == 0:
            return
        error = ctypes.get_errno()
    raise OSError(error, os.strerror(error), str(target))


if __name__ == "__main__":
    publish(Path(sys.argv[1]), Path(sys.argv[2]))
