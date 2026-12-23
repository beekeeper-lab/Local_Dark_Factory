#!/usr/bin/env python3
"""Append one rework entry to iterations.jsonl; date and models come from runs.jsonl.

Usage: add.py BEAN STAGE KIND FIXED_BY MINUTES_OR_- "what was wrong" "what fixed it"
Set RUN_SET to choose a build other than seating-planner-py-v3.
"""

import datetime as dt
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
bean, stage, kind, fixed_by, minutes, wrong, fix = sys.argv[1:8]
run_set = os.environ.get("RUN_SET", "seating-planner-py-v3")
with open(HERE + "/runs.jsonl") as handle:
    runs = [json.loads(line) for line in handle]
run = [r for r in runs if r["run_set"] == run_set and r["bean"] == bean][-1]
developer = run["conditions"]["developer"]
entry = {
    "run_id": run["run_id"], "run_set": run_set, "bean": bean,
    "date": run["date"], "run_started_local": run["started_local"],
    "logged_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
    "engine": developer["provider"], "model": developer["model"],
    "thinking": developer["thinking"], "num_ctx": developer["num_ctx"],
    "drafters_seen": run["drafters_seen"],
    "stage": stage, "kind": kind, "fixed_by": fixed_by,
    "extra_minutes": None if minutes == "-" else float(minutes),
    "what_was_wrong": wrong, "what_fixed_it": fix,
}
with open(HERE + "/iterations.jsonl", "a") as handle:
    handle.write(json.dumps(entry) + "\n")
