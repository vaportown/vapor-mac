#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Find one qualified reference in an agent-desktop snapshot JSON tree."""

import json
import re
import sys


def nodes(tree):
    if isinstance(tree, list):
        for node in tree:
            yield from nodes(node)
    elif isinstance(tree, dict):
        yield tree
        yield from nodes(tree.get("children", []))


snapshot = json.load(sys.stdin)
if snapshot.get("ok") is not True or snapshot.get("command") != "snapshot":
    sys.exit("error: expected a successful agent-desktop snapshot")
tree = snapshot.get("data", {}).get("tree")
if not isinstance(tree, (dict, list)):
    sys.exit("error: snapshot is missing data.tree")
pattern = re.compile(sys.argv[1])
for node in nodes(tree):
    reference = node.get("ref_id", "")
    own_fields = {key: value for key, value in node.items() if key not in ("children", "ref_id")}
    if re.fullmatch(r"@[A-Za-z0-9_-]+:e[0-9]+", reference) and pattern.search(json.dumps(own_fields)):
        print(reference)
        break
