#!/usr/bin/env python3
"""Census Realtime frame dump JSONL files.

Stdlib only (Python 3.9+). Accepts one or more .jsonl files or directories of .jsonl files.
Within a single file, an outgoing `session.update` event starts a new session if frames were already seen.
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from collections import Counter
from pathlib import Path
from typing import Any, Dict, List, Optional

SPEECH_STARTED = "input_audio_buffer.speech_started"
SPEECH_STOPPED = "input_audio_buffer.speech_stopped"
TRANSCRIPTION_COMPLETED = "conversation.item.input_audio_transcription.completed"


def percentile(sorted_values: List[float], p: float) -> float:
    if not sorted_values:
        raise ValueError("percentile requires at least one value")
    if len(sorted_values) == 1:
        return float(sorted_values[0])
    idx = (len(sorted_values) - 1) * p
    lo = math.floor(idx)
    hi = math.ceil(idx)
    if lo == hi:
        return float(sorted_values[lo])
    frac = idx - lo
    return float(sorted_values[lo] + (sorted_values[hi] - sorted_values[lo]) * frac)


def split_sessions(frames: List[Dict[str, Any]]) -> List[List[Dict[str, Any]]]:
    sessions: List[List[Dict[str, Any]]] = []
    current: List[Dict[str, Any]] = []
    for frame in frames:
        if (
            frame.get("dir") == "out"
            and frame.get("kind") == "event"
            and frame.get("type") == "session.update"
            and current
        ):
            sessions.append(current)
            current = []
        current.append(frame)
    if current:
        sessions.append(current)
    return sessions


def analyze_session(frames: List[Dict[str, Any]], label: str) -> Dict[str, Any]:
    type_counts: Counter[str] = Counter()
    speech_started = 0
    speech_stopped = 0
    completed = 0
    saw_decision = False
    completed_before_stop: Optional[bool] = None
    uncommitted_bytes_at_stop: Optional[int] = None

    for frame in frames:
        kind = frame.get("kind")
        if kind == "event":
            event_type = frame.get("type")
            if isinstance(event_type, str):
                type_counts[event_type] += 1
                if event_type == SPEECH_STARTED:
                    speech_started += 1
                elif event_type == SPEECH_STOPPED:
                    speech_stopped += 1
                elif event_type == TRANSCRIPTION_COMPLETED:
                    completed += 1
                    if not saw_decision:
                        completed_before_stop = True
        elif kind == "client" and isinstance(frame.get("decision"), dict):
            decision = frame["decision"]
            if not saw_decision:
                saw_decision = True
                if completed_before_stop is None:
                    completed_before_stop = False
                raw_bytes = decision.get("uncommittedBytes")
                if isinstance(raw_bytes, int) and not isinstance(raw_bytes, bool):
                    uncommitted_bytes_at_stop = raw_bytes

    return {
        "session": label,
        "type_counts": dict(type_counts),
        "speech_started": speech_started,
        "speech_stopped": speech_stopped,
        "completed": completed,
        "completed_before_stop": completed_before_stop,
        "uncommitted_bytes_at_stop": uncommitted_bytes_at_stop,
    }


def census_sessions(named_frame_lists: List[tuple[str, List[Dict[str, Any]]]]) -> Dict[str, Any]:
    total_types: Counter[str] = Counter()
    sessions_out: List[Dict[str, Any]] = []
    uncommitted_values: List[float] = []
    completed_before_stop_true = 0
    completed_before_stop_false = 0
    completed_before_stop_unknown = 0

    for label, frames in named_frame_lists:
        summary = analyze_session(frames, label)
        sessions_out.append(summary)
        total_types.update(summary["type_counts"])
        if summary["uncommitted_bytes_at_stop"] is not None:
            uncommitted_values.append(float(summary["uncommitted_bytes_at_stop"]))
        cbs = summary["completed_before_stop"]
        if cbs is True:
            completed_before_stop_true += 1
        elif cbs is False:
            completed_before_stop_false += 1
        else:
            completed_before_stop_unknown += 1

    uncommitted_dist: Optional[Dict[str, Any]] = None
    if uncommitted_values:
        vals = sorted(uncommitted_values)
        uncommitted_dist = {
            "n": len(vals),
            "min": int(vals[0]),
            "p50": round(percentile(vals, 0.50), 2),
            "p95": round(percentile(vals, 0.95), 2),
            "p99": round(percentile(vals, 0.99), 2),
            "max": int(vals[-1]),
            "values": [int(v) for v in uncommitted_values],
        }

    return {
        "session_count": len(sessions_out),
        "event_type_counts": dict(sorted(total_types.items())),
        "completed_before_stop_counts": {
            "true": completed_before_stop_true,
            "false": completed_before_stop_false,
            "unknown": completed_before_stop_unknown,
        },
        "uncommitted_bytes_at_stop": uncommitted_dist,
        "sessions": sessions_out,
    }


def load_sessions_from_paths(paths: List[Path]) -> List[tuple[str, List[Dict[str, Any]]]]:
    files: List[Path] = []
    for path in paths:
        if path.is_dir():
            files.extend(sorted(path.glob("*.jsonl")))
        else:
            files.append(path)

    result: List[tuple[str, List[Dict[str, Any]]]] = []
    for file_path in files:
        frames: List[Dict[str, Any]] = []
        with file_path.open("r", encoding="utf-8") as fh:
            for lineno, line in enumerate(fh, start=1):
                stripped = line.strip()
                if not stripped:
                    continue
                obj = json.loads(stripped)
                if not isinstance(obj, dict):
                    raise ValueError(f"{file_path}:{lineno}: expected JSON object")
                frames.append(obj)
        chunks = split_sessions(frames)
        if len(chunks) == 1:
            result.append((file_path.name, chunks[0]))
        else:
            for idx, chunk in enumerate(chunks):
                result.append((f"{file_path.name}#{idx}", chunk))
    return result


def format_census(census: Dict[str, Any]) -> str:
    lines: List[str] = [f"sessions: {census['session_count']}"]
    cbs = census["completed_before_stop_counts"]
    lines.append(
        f"completed_before_stop: true={cbs['true']} false={cbs['false']} unknown={cbs['unknown']}"
    )
    lines.append("\nevent_type_counts:")
    for event_type, count in census["event_type_counts"].items():
        lines.append(f"  {event_type}: {count}")

    dist = census["uncommitted_bytes_at_stop"]
    lines.append("\nuncommitted_bytes_at_stop:")
    if dist is None:
        lines.append("  (none)")
    else:
        lines.append(
            f"  n={dist['n']} min={dist['min']} p50={dist['p50']:.2f} "
            f"p95={dist['p95']:.2f} p99={dist['p99']:.2f} max={dist['max']}"
        )

    lines.append("\nper_session:")
    lines.append(
        f"  {'session':<34} {'ss':>3} {'sp':>3} {'cmp':>3} {'beforeStop':>10} {'uncommitB':>10}"
    )
    for row in census["sessions"]:
        cbs_str = "unknown" if row["completed_before_stop"] is None else str(row["completed_before_stop"]).lower()
        ub_str = "-" if row["uncommitted_bytes_at_stop"] is None else str(row["uncommitted_bytes_at_stop"])
        lines.append(
            f"  {row['session']:<34} {row['speech_started']:>3} {row['speech_stopped']:>3} "
            f"{row['completed']:>3} {cbs_str:>10} {ub_str:>10}"
        )
    return "\n".join(lines)


def run_selftest() -> int:
    s1 = [
        {"t_us": 0, "dir": "out", "kind": "event", "type": "session.update"},
        {"t_us": 1000, "dir": "out", "kind": "audio", "bytes": 4800},
        {"t_us": 2000, "dir": "in", "kind": "event", "type": SPEECH_STARTED, "payload": {"type": SPEECH_STARTED}},
        {"t_us": 3000, "dir": "in", "kind": "event", "type": SPEECH_STOPPED, "payload": {"type": SPEECH_STOPPED}},
        {"t_us": 4000, "dir": "in", "kind": "event", "type": TRANSCRIPTION_COMPLETED, "payload": {"type": TRANSCRIPTION_COMPLETED}},
        {"t_us": 5000, "kind": "client", "decision": {"shouldCommit": False, "shouldWait": False, "uncommittedBytes": 0, "currentSegmentChars": 0}},
    ]
    s2 = [
        {"t_us": 0, "dir": "out", "kind": "event", "type": "session.update"},
        {"t_us": 1000, "dir": "out", "kind": "audio", "bytes": 9600},
        {"t_us": 2000, "dir": "in", "kind": "event", "type": SPEECH_STARTED, "payload": {"type": SPEECH_STARTED}},
        {"t_us": 3000, "kind": "client", "decision": {"shouldCommit": True, "shouldWait": True, "uncommittedBytes": 4800, "currentSegmentChars": 2}},
        {"t_us": 4000, "dir": "in", "kind": "event", "type": TRANSCRIPTION_COMPLETED, "payload": {"type": TRANSCRIPTION_COMPLETED}},
    ]
    s3 = [
        {"t_us": 0, "dir": "out", "kind": "event", "type": "session.update"},
        {"t_us": 1000, "kind": "client", "decision": {"shouldCommit": True, "shouldWait": True, "uncommittedBytes": 9600, "currentSegmentChars": 0}},
    ]

    result = census_sessions([("s1", s1), ("s2", s2), ("s3", s3)])
    assert result["session_count"] == 3, result["session_count"]
    assert result["event_type_counts"] == {
        "session.update": 3,
        SPEECH_STARTED: 2,
        SPEECH_STOPPED: 1,
        TRANSCRIPTION_COMPLETED: 2,
    }, result["event_type_counts"]
    assert result["completed_before_stop_counts"] == {"true": 1, "false": 2, "unknown": 0}, result["completed_before_stop_counts"]

    # uncommittedBytesAtStop = [0, 4800, 9600]
    # R-7: p50 = 4800.0; p95 = 4800 + 4800 * 0.9 = 9120.0; p99 = 4800 + 4800 * 0.98 = 9504.0
    assert result["uncommitted_bytes_at_stop"] == {
        "n": 3,
        "min": 0,
        "p50": 4800.0,
        "p95": 9120.0,
        "p99": 9504.0,
        "max": 9600,
        "values": [0, 4800, 9600],
    }, result["uncommitted_bytes_at_stop"]

    assert result["sessions"][0]["completed_before_stop"] is True
    assert result["sessions"][1]["completed_before_stop"] is False
    assert result["sessions"][1]["completed"] == 1
    assert result["sessions"][2]["completed_before_stop"] is False

    print("frame_census.py selftest: PASS (3 sessions)")
    return 0


def default_frames_dir() -> Path:
    return Path.home() / "Library/Application Support/VoiceInput/diagnostics/frames"


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Census Realtime frame dump JSONL files.")
    parser.add_argument("paths", nargs="*", help=".jsonl file(s) or frames/ directory")
    parser.add_argument("--json", action="store_true", help="emit JSON instead of plain-text report")
    parser.add_argument("--selftest", action="store_true", help="run built-in self-test with hand-computed expectations")
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    paths = [Path(p) for p in args.paths] if args.paths else [default_frames_dir()]
    sessions = load_sessions_from_paths(paths)
    census = census_sessions(sessions)
    if args.json:
        print(json.dumps(census, ensure_ascii=False, indent=2))
    else:
        print(format_census(census))
    return 0


if __name__ == "__main__":
    sys.exit(main())
