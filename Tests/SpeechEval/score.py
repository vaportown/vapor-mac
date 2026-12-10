#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Score the fixed smoke corpus, including a quiet reference the evidence guard rejects."""
import argparse
import hashlib
import json
from pathlib import Path
import jiwer
from whisper_normalizer.basic import BasicTextNormalizer
from whisper_normalizer.english import EnglishTextNormalizer

ROOT = Path(__file__).resolve().parent
english = EnglishTextNormalizer()
other = BasicTextNormalizer()


def inventory():
    clips = json.loads((ROOT / "FLEURS/clips.json").read_text())
    for clip in clips:
        audio = (ROOT / "FLEURS" / (clip["language"] + ".wav")).read_bytes()
        if hashlib.sha256(audio).hexdigest() != clip["source_sha256"]:
            raise ValueError(f"Audio checksum differs for {clip['language']}")
    return clips


def score(results):
    clips = inventory()
    if [r["language"] for r in results] != [c["language"] for c in clips]:
        raise ValueError("Expected one result per pinned language in corpus order")
    total_errors = total_words = 0
    result = {}
    for clip, row in zip(clips, results, strict=True):
        language = clip["language"]
        normalize = english if language == "en_us" else other
        alignment = jiwer.process_words(normalize(clip["raw_transcript"]), normalize(row["text"]))
        errors = alignment.substitutions + alignment.insertions + alignment.deletions
        words = alignment.substitutions + alignment.deletions + alignment.hits
        total_errors += errors
        total_words += words
        result[language] = dict(reference_words=words, errors=errors, wer=alignment.wer,
                                timed_words=row.get("timedWordCount"), speech_evidence=row["speechEvidence"])
    return {"clips": result, "reference_words": total_words, "errors": total_errors, "wer": total_errors / total_words}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("results", type=Path)
    parser.add_argument("--report", required=True, type=Path)
    args = parser.parse_args()
    result = score(json.loads(args.results.read_text()))
    output = json.dumps(result, indent=2, sort_keys=True) + "\n"
    args.report.write_text(output)
    print(output, end="")
    baseline = json.loads((ROOT / "whistle-baseline.json").read_text())
    if result["wer"] > baseline["wer"] + 0.02:
        raise SystemExit("The five-clip word error rate rose by more than two percentage points")
