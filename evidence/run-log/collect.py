#!/usr/bin/env python3
"""Append long-term run records from a target repo's factory/runs.

Usage: collect.py REPO_PATH [REPO_PATH ...]

Rewrites runs.jsonl, keyed by run_id: records for runs no longer on disk are kept.
Then lists any rework seen in a run that iterations.jsonl does not explain.
"""

import datetime as dt
import glob
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
FACTORY = os.path.dirname(os.path.dirname(HERE))
STAGES = ("spec", "build", "doc")


def when(text):
    return dt.datetime.fromisoformat(text.replace("Z", "+00:00"))


def lines(path):
    if not os.path.exists(path):
        return []
    with open(path) as handle:
        return [json.loads(line) for line in handle if line.strip()]


def stage_times(run):
    stages, opened = {}, {}
    for row in lines(run + "/steps.jsonl"):
        key = (row["step"], row["attempt"])
        if row["event"] == "start":
            opened[key] = when(row["ts"])
        elif key in opened and row["step"] in STAGES:
            entry = stages.setdefault(row["step"], {"minutes": 0.0, "attempts": 0, "failed": 0})
            entry["minutes"] += (when(row["ts"]) - opened.pop(key)).total_seconds() / 60
            entry["attempts"] += 1
            entry["failed"] += row["verdict"] != "PASS"
    for entry in stages.values():
        entry["minutes"] = round(entry["minutes"], 1)
    return stages


def inference(run):
    out = {}
    for row in lines(run + "/inference/calls.jsonl"):
        step = (row.get("tags") or {}).get("step", "?")
        total = out.setdefault(step, {})
        total["calls"] = total.get("calls", 0) + 1
        total["errors"] = total.get("errors", 0) + (row.get("status") != 200)
        for key in ("prompt_eval_count", "cached_tokens", "eval_count",
                    "eval_duration_s", "prompt_eval_duration_s", "draft_n", "draft_n_accepted"):
            total[key] = total.get(key, 0) + (row.get(key) or 0)
    for total in out.values():
        seconds = total.pop("eval_duration_s")
        total["decode_tok_s"] = round(total["eval_count"] / seconds, 1) if seconds else None
        total["prompt_eval_duration_s"] = round(total["prompt_eval_duration_s"], 1)
    return out


def peak_temp(repo, start, end):
    """perf.csv is local time; run records are UTC."""
    peak = None
    path = repo + "/factory/runs/perf.csv"
    if os.path.exists(path):
        with open(path) as handle:
            for line in handle:
                parts = line.split(",")
                try:
                    stamp = dt.datetime.fromisoformat(parts[0]).astimezone()
                    value = float(parts[1])
                except (ValueError, IndexError):
                    continue
                if start <= stamp <= end:
                    peak = value if peak is None else max(peak, value)
    return peak


def factory_commit(start):
    done = subprocess.run(["git", "-C", FACTORY, "rev-list", "-1", "--abbrev-commit",
                           f"--before={start.isoformat()}", "HEAD"], capture_output=True, text=True)
    return done.stdout.strip() or None


def record(repo, run):
    with open(run + "/run.json") as handle:
        meta = json.load(handle)
    steps = lines(run + "/steps.jsonl")
    start = when(meta["started_at"])
    end = when(steps[-1]["ts"]) if steps else start
    bean = meta["bean_id"]
    drafters = []
    for log in sorted(glob.glob(f"{repo}/factory/runs/{bean}*.log")):
        with open(log, errors="replace") as handle:
            drafters += re.findall(r"^LOADED .* drafter (\S+?),", handle.read(), re.M)
    tasks = lines(run + "/tasks.jsonl")
    for old in glob.glob(run + "/resolved/tasks.jsonl.orig"):
        tasks = lines(old) + [t for t in tasks if t not in lines(old)]
    attempts = [t for t in tasks if t.get("event") == "attempt"]
    local = start.astimezone()
    return {
        "run_id": meta["run_id"],
        "run_set": os.path.basename(repo),
        "bean": bean,
        "date": local.date().isoformat(),
        "started_local": local.isoformat(timespec="seconds"),
        "started_utc": meta["started_at"],
        "last_step_utc": end.isoformat(),
        "conditions": meta.get("conditions"),
        "bean_set": meta.get("corpus"),
        "drafters_seen": sorted(set(drafters)) or None,
        "factory_commit_at_start": factory_commit(start),
        "stages": stage_times(run),
        "task_attempts": len(attempts),
        "task_attempts_failed": sum(t.get("result") != "verified" for t in attempts),
        "inference": inference(run),
        "peak_tctl_c": peak_temp(repo, start, end),
    }


def main(repos):
    path = HERE + "/runs.jsonl"
    rows = {row["run_id"]: row for row in lines(path)}
    for repo in map(os.path.abspath, repos):
        for run in sorted(glob.glob(repo + "/factory/runs/bean-*-2*")):
            if os.path.exists(run + "/run.json"):
                row = record(repo, run)
                rows[row["run_id"]] = row
    with open(path, "w") as handle:
        for row in sorted(rows.values(), key=lambda r: r["started_utc"]):
            handle.write(json.dumps(row, sort_keys=True) + "\n")
    print(f"{len(rows)} runs")
    explained = {(r["run_id"], r["stage"]) for r in lines(HERE + "/iterations.jsonl")}
    for row in rows.values():
        if not row["run_set"].endswith("-v3"):
            continue
        reworked = [s for s, v in row["stages"].items() if v["attempts"] > 1]
        if row["task_attempts_failed"] and "build" not in reworked:
            reworked.append("build")
        for stage in reworked:
            if (row["run_id"], stage) not in explained:
                print("UNEXPLAINED", row["run_id"], stage)


if __name__ == "__main__":
    main(sys.argv[1:])
