#!/usr/bin/env python3
"""Summarize PipelineTiming JSONL records grouped by (mode, polish).

Stdlib only (Python 3.9+). Percentiles use linear interpolation (R-7).
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from collections import defaultdict
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Tuple

INSUFFICIENT_THRESHOLD = 30

TOP_LEVEL_NUMERIC_FIELDS = (
    "startMs",
    "audioMs",
    "audioBytes",
    "tailMs",
    "handshakeWaitMs",
    "commitWaitMs",
    "lastCompletedLeadMs",
    "uncommittedBytesAtStop",
    "currentSegmentCharsAtStop",
    "httpMs",
    "llmMs",
    "pasteMs",
    "holdToInsertMs",
)

EVENT_FIELDS = (
    "speechStarted",
    "speechStopped",
    "delta",
    "completed",
    "failed",
)


def is_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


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


def extract_numeric_fields(record: Dict[str, Any]) -> Dict[str, float]:
    values: Dict[str, float] = {}
    for field in TOP_LEVEL_NUMERIC_FIELDS:
        raw = record.get(field)
        if is_number(raw):
            values[field] = float(raw)
    events = record.get("events")
    if isinstance(events, dict):
        for field in EVENT_FIELDS:
            raw = events.get(field)
            if is_number(raw):
                values[f"events.{field}"] = float(raw)
    return values


def summarize_records(records: Iterable[Dict[str, Any]]) -> Dict[str, Any]:
    grouped: Dict[Tuple[str, bool], List[Dict[str, Any]]] = defaultdict(list)
    total = 0
    for record in records:
        mode = str(record.get("mode", "unknown"))
        polish = bool(record.get("polish", False))
        grouped[(mode, polish)].append(record)
        total += 1

    groups_out: List[Dict[str, Any]] = []
    for (mode, polish), rows in sorted(grouped.items(), key=lambda kv: (kv[0][0], kv[0][1])):
        n = len(rows)
        status = "insufficient" if n < INSUFFICIENT_THRESHOLD else "ok"
        per_field: Dict[str, List[float]] = defaultdict(list)
        for row in rows:
            for key, val in extract_numeric_fields(row).items():
                per_field[key].append(val)

        stats: Dict[str, Dict[str, Any]] = {}
        for field in sorted(per_field.keys()):
            vals = sorted(per_field[field])
            stats[field] = {
                "n": len(vals),
                "p50": round(percentile(vals, 0.50), 2),
                "p95": round(percentile(vals, 0.95), 2),
                "p99": round(percentile(vals, 0.99), 2),
            }

        groups_out.append({
            "mode": mode,
            "polish": polish,
            "n": n,
            "status": status,
            "fields": stats,
        })

    return {"total": total, "groups": groups_out}


def load_jsonl(paths: List[Path]) -> List[Dict[str, Any]]:
    records: List[Dict[str, Any]] = []
    for path in paths:
        with path.open("r", encoding="utf-8") as fh:
            for lineno, line in enumerate(fh, start=1):
                stripped = line.strip()
                if not stripped:
                    continue
                obj = json.loads(stripped)
                if not isinstance(obj, dict):
                    raise ValueError(f"{path}:{lineno}: expected JSON object")
                records.append(obj)
    return records


def format_report(summary: Dict[str, Any]) -> str:
    lines: List[str] = [f"total_records: {summary['total']}"]
    for group in summary["groups"]:
        header = (
            f"\n[mode={group['mode']} polish={str(group['polish']).lower()}] "
            f"n={group['n']} status={group['status']}"
        )
        lines.append(header)
        lines.append(f"  {'field':<28} {'n':>4} {'p50':>10} {'p95':>10} {'p99':>10}")
        for field, st in group["fields"].items():
            lines.append(
                f"  {field:<28} {st['n']:>4} {st['p50']:>10.2f} {st['p95']:>10.2f} {st['p99']:>10.2f}"
            )
    return "\n".join(lines)


def run_selftest() -> int:
    # 5 records in (realtime, false): holdToInsertMs = [100, 200, 300, 400, 500]
    # R-7 percentiles:
    #   p50: idx = 4 * 0.50 = 2.0 -> 300.0
    #   p95: idx = 4 * 0.95 = 3.8 -> 400 + (500 - 400) * 0.8 = 480.0
    #   p99: idx = 4 * 0.99 = 3.96 -> 400 + (500 - 400) * 0.96 = 496.0
    sample: List[Dict[str, Any]] = []
    for i, val in enumerate([100, 200, 300, 400, 500], start=1):
        sample.append({
            "schema": 1,
            "mode": "realtime",
            "polish": False,
            "holdToInsertMs": val,
            "tailMs": 50,
            "httpMs": None,
            "events": {"speechStarted": 1, "speechStopped": 1, "delta": i, "completed": 1, "failed": 0},
        })
    # 30 records in (http, true): holdToInsertMs = 1..30 -> sufficient (n=30, status="ok")
    #   p50: idx = 29 * 0.50 = 14.5 -> 15.5
    #   p95: idx = 29 * 0.95 = 27.55 -> 28.55
    #   p99: idx = 29 * 0.99 = 28.71 -> 29.71
    for val in range(1, 31):
        sample.append({
            "schema": 1,
            "mode": "http",
            "polish": True,
            "holdToInsertMs": val,
            "httpMs": val * 2,
            "events": {"speechStarted": 0, "speechStopped": 0, "delta": 0, "completed": 0, "failed": 0},
        })

    result = summarize_records(sample)
    assert result["total"] == 35, f"expected total 35, got {result['total']}"
    assert len(result["groups"]) == 2, f"expected 2 groups, got {len(result['groups'])}"

    http_group, rt_group = result["groups"]
    assert (http_group["mode"], http_group["polish"]) == ("http", True)
    assert http_group["n"] == 30 and http_group["status"] == "ok"
    assert http_group["fields"]["holdToInsertMs"] == {"n": 30, "p50": 15.5, "p95": 28.55, "p99": 29.71}, http_group["fields"]["holdToInsertMs"]
    assert http_group["fields"]["httpMs"] == {"n": 30, "p50": 31.0, "p95": 57.1, "p99": 59.42}, http_group["fields"]["httpMs"]

    assert (rt_group["mode"], rt_group["polish"]) == ("realtime", False)
    assert rt_group["n"] == 5 and rt_group["status"] == "insufficient"
    assert rt_group["fields"]["holdToInsertMs"] == {"n": 5, "p50": 300.0, "p95": 480.0, "p99": 496.0}, rt_group["fields"]["holdToInsertMs"]
    assert "httpMs" not in rt_group["fields"], "null fields must be excluded"
    assert rt_group["fields"]["events.delta"] == {"n": 5, "p50": 3.0, "p95": 4.8, "p99": 4.96}

    print("timing_report.py selftest: PASS (2 groups, n=35)")
    return 0


def default_timing_path() -> Path:
    return Path.home() / "Library/Application Support/VoiceInput/diagnostics/timing.jsonl"


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Report PipelineTiming percentiles grouped by mode and polish.")
    parser.add_argument("files", nargs="*", help="timing.jsonl file(s); defaults to Application Support path")
    parser.add_argument("--json", action="store_true", help="emit JSON instead of plain-text table")
    parser.add_argument("--selftest", action="store_true", help="run built-in self-test with hand-computed expectations")
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    paths = [Path(p) for p in args.files] if args.files else [default_timing_path()]
    records = load_jsonl(paths)
    summary = summarize_records(records)
    if args.json:
        print(json.dumps(summary, ensure_ascii=False, indent=2))
    else:
        print(format_report(summary))
    return 0


if __name__ == "__main__":
    sys.exit(main())
