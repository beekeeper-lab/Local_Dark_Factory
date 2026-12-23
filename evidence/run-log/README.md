# Run log

Long-term records for comparing builds across models, engines and settings. Times are
local (with offset) unless the field name says UTC.

| File | One line per | Written by |
|---|---|---|
| `runs.jsonl` | bean run: date, conditions (models, digests, context, thinking, engine), drafters, factory commit, stage minutes and attempts, task attempts, tokens and speeds, peak temperature | `python3 collect.py <repo>...` |
| `iterations.jsonl` | rework: what was wrong, what fixed it, who fixed it, extra minutes | `python3 add.py ...` |

Review verdicts are in `../reviews/index.jsonl`; join on `run_id`.

Per bean: run `collect.py`, add an entry for every `UNEXPLAINED` line it prints, and one
for each halt or review fix, which it cannot detect.

`fixed_by`: `model` (its own retry), `operator` (the person or assistant running the
factory) or `deferred`.

## Reading the numbers

- Judge audits are skipped in `seating-planner-py-v3` and ran in the earlier builds, even
  though `conditions.judge` is filled in for both.
- Stage minutes are summed over attempts and exclude halted time.
- `factory_commit_at_start` and `drafters_seen` are reconstructed from git history and
  bean logs. A bean with two drafters changed drafter partway.
- Remote CI failed on every v3 bean (gate image pull). It is not logged per bean.
- Build times for the earlier builds include no inference detail: only v3 has per-call
  records.
- Bean set budgets (003, 005) and two hidden tests (002, 007) changed during v3.
