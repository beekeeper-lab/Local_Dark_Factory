#!/usr/bin/env bash
# build-loop.sh — the task loop (spec §06 step 5), driven by the controller.
#
# The forked pipeline handed the model an entire spec in one session and hoped.
# That is the single largest reason a 27B fails work a frontier model would
# finish: not that it cannot write the code, but that it cannot hold the whole
# change in its head at once and still keep its promises about scope. §04 says
# so directly, and this loop is the answer:
#
#   for each task, in dependency order:
#     start a worker session with the spec, THIS task, and any prior feedback
#     the worker edits and declares done
#     the controller contains  — any edit outside the task's write_paths means
#                                the WHOLE attempt is rejected and the tree
#                                reset, with scoped feedback (not stripped:
#                                stripping teaches the model that overreach is
#                                free and leaves a diff nobody authored)
#     the controller verifies  — the task's own verify list, run by us, never
#                                by the worker
#     fail → the exact failure output becomes the next prompt, attempt++
#     max_attempts exhausted → the bean is blocked, with the evidence kept
#     verified → commit the task and move to the next one
#
# The model never marks its own task verified. The controller never writes code.
#
# Containment, and what is still open about it. With --sandbox, each task's
# verify list runs inside the pinned gate container against a copy of the tree
# with no .git in it (§06 step 5, §08's sandbox contract) — so a test that writes
# outside the tree, opens a socket, or shells out to git is stopped rather than
# noticed afterwards by an audit.
#
# The WORKER is contained too, as of worker-sandbox.sh: a pinned image with pi in
# it, no routes at all, one unix socket to the model, and an empty directory
# mounted over `.git` so the history it never needed is not there. Its edits still
# land in the real worktree, which is what the scan below reads.
#
# So the reject-and-reset below is no longer the only containment — but it is
# still the one that decides what a task may write, and nothing about a container
# makes it redundant.
#
# The run directory used to be the worst of that: excluded from the change scan
# so the evidence would survive a reset, and therefore the one place a worker
# could write without being seen — the place where the record of what it did is
# kept. It is now hashed before each session and compared after. The attempt's
# own directory is exempt, because that is the worker's channel for BLOCKED.md
# and QUESTIONS.md; the rest of the run dir is the record, and a session that
# alters it blocks the bean without a second attempt.
set -uo pipefail
PIPELINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$PIPELINE_DIR/lib.sh"

BLOCKED_RC=4

usage() {
  cat <<'EOF'
build-loop.sh — run one bean's task list, one task at a time.

usage: build-loop.sh <run_dir> --bean <bean.yaml> [options]

  --bean <path>       the bean this task list decomposes (required: its
                      allowed_write_paths bound every task's write_paths, and a
                      loop that cannot read them cannot contain anything)
  --tasks <path>      task list (default: <run_dir>/tasks.yaml, then tasks.json)
  --task <id>         run only this task (its dependencies must already be verified)
  --max-attempts <n>  override every task's max_attempts (default: per task, else 3).
                      Counts only attempts the MODEL failed: a worker_error, where
                      the session never finished and nothing was verified, is
                      budgeted separately.
  --max-worker-errors <n>
                      how many times the container may fail to complete before the
                      task is blocked for that instead (default: 3)

Both budgets also read an environment variable -- FACTORY_MAX_ATTEMPTS and
FACTORY_MAX_WORKER_ERRORS -- because orchestrate.sh passes no flags through and
`factory run` accepts only --stop-after and --resume.
  --sandbox           force the sandbox on (default: on whenever a gate manifest
                      and podman are both present)
  --no-sandbox        run task verifies on the host — refuses silently to nothing,
                      prints that the run is uncontained
  --gates <file>      gate manifest naming the image (default: factory/gates.lock.yaml)
  --dry-run           print the plan — order, write paths, verifies — and stop

Exit: 0 every task verified · 4 a task exhausted its attempts (bean blocked,
evidence under <run_dir>/build/) · 1 the loop could not start.

Evidence per attempt, under <run_dir>/build/<task-id>/attempt-<n>/:
  task.json  feedback.md  worker.log  containment.json  verify-<i>.json/.log  result.json
Telemetry: <run_dir>/tasks.jsonl — one line per attempt, one per task outcome.
EOF
}

case "${1:-}" in
  --version) cat "$PIPELINE_DIR/VERSION"; exit 0 ;;
  -h|--help) usage; exit 0 ;;
esac

# ------------------------------------------------------------------ arguments
RUN_DIR=""; BEAN_FILE=""; TASKS_FILE=""; ONLY_TASK=""; DRY_RUN=0
# Both budgets take an environment override, because orchestrate.sh passes no
# flags through to this script and `factory run` accepts only --stop-after and
# --resume. Without one, the only way to give a task another attempt after a
# controller defect has eaten its budget is to edit the task list -- which is
# the spec step's output, and therefore evidence.
MAX_OVERRIDE="${FACTORY_MAX_ATTEMPTS:-}"
MAX_WERRORS="${FACTORY_MAX_WORKER_ERRORS:-3}"
# Sandboxing the verifies is the default, not an option someone remembers to pass.
#
# It was a flag, and orchestrate.sh did not pass it, so bean-001's first real
# build ran its task verifies on the host — where there is no `python`, because
# the pinned toolchain lives in the gate image. The task failed with "command not
# found: python" and the worker was told its code did not verify. It had not been
# checked at all.
#
# Two failures in one: a containment hole (a model-authored verify executing
# unconfined) and a correctness one (the host is not the environment the answer
# is supposed to be about). --no-sandbox is still there for tests that cannot run
# a container, and it prints that it is doing so.
# FACTORY_VERIFY_SANDBOX=0 is the opt-out, matching FACTORY_CONTAIN_WORKER=0 for
# the worker. Tests need it: a fixture that pins a gate image by digest — which
# audit-check requires — cannot also have that image present, so the sandbox
# refuses and every verify comes back as exit 5. Both opt-outs announce
# themselves, so a run is never quietly less contained than it claims.
SANDBOX="${FACTORY_VERIFY_SANDBOX:-auto}"; GATES_FILE=""; SANDBOX_TREE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --bean)        BEAN_FILE="${2:?--bean needs a path}"; shift 2 ;;
    --tasks)       TASKS_FILE="${2:?--tasks needs a path}"; shift 2 ;;
    --task)        ONLY_TASK="${2:?--task needs a task id}"; shift 2 ;;
    --max-attempts) MAX_OVERRIDE="${2:?--max-attempts needs a number}"; shift 2 ;;
    --max-worker-errors) MAX_WERRORS="${2:?--max-worker-errors needs a number}"; shift 2 ;;
    --dry-run)     DRY_RUN=1; shift ;;
    --sandbox)     SANDBOX=1; shift ;;
    --no-sandbox)  SANDBOX=0; shift ;;
    --gates)       GATES_FILE="${2:?--gates needs a file}"; shift 2 ;;
    -*)            usage >&2; die "unknown flag: $1" ;;
    *)             [ -z "$RUN_DIR" ] || die "only one run dir (got '$1' after '$RUN_DIR')"
                   RUN_DIR="$1"; shift ;;
  esac
done
[ -n "$RUN_DIR" ] || { usage >&2; die "missing <run_dir>"; }
require_cmd jq
require_cmd git
[ -d "$RUN_DIR" ] || die "run directory not found: $RUN_DIR"
[ -f "$RUN_DIR/run.json" ] || die "run.json not found in $RUN_DIR"

BEAN_ID="$(jq -r '.bean // empty' "$RUN_DIR/run.json")"
[ -n "$BEAN_ID" ] || die "run.json has no bean id"
ROOT="$(repo_root)"

# ------------------------------------------------------- never on main --
# An authoring step on main means code committed straight to main with no branch
# and no PR. The orchestrator guards this too; the loop refuses independently
# because it is the thing that actually makes the commits.
CUR_BRANCH="$(git -C "$ROOT" branch --show-current 2>/dev/null || true)"
[ -n "$CUR_BRANCH" ] || die "detached HEAD: the build loop commits per task and will not do so without a branch"
[ "$CUR_BRANCH" != "main" ] || die "refusing to run the build loop on main (run branch expected; see run.json .branch)"

# Run dir, relative to the repo root, so it can be excluded from containment and
# protected from `git clean`. Losing the evidence directory to our own reset
# would destroy the record of why a bean blocked.
RUN_DIR_ABS="$(cd "$RUN_DIR" && pwd)"
RUN_DIR_REL=""
case "$RUN_DIR_ABS/" in
  "$ROOT"/*) RUN_DIR_REL="${RUN_DIR_ABS#"$ROOT"/}" ;;
esac

# ------------------------------------------------------------- inputs --
if [ -z "$TASKS_FILE" ]; then
  for cand in "$RUN_DIR/tasks.yaml" "$RUN_DIR/tasks.yml" "$RUN_DIR/tasks.json"; do
    [ -f "$cand" ] && { TASKS_FILE="$cand"; break; }
  done
fi
[ -n "$TASKS_FILE" ] || die "no task list: pass --tasks, or write one to $RUN_DIR/tasks.yaml (the specify step produces it)"
[ -f "$TASKS_FILE" ] || die "task list not found: $TASKS_FILE"
[ -n "$BEAN_FILE" ] || die "--bean is required: every task's write_paths must be bounded by the bean's allowed_write_paths, and the loop will not run a task list it cannot bound"
[ -f "$BEAN_FILE" ] || die "bean file not found: $BEAN_FILE"

TASKS_JSON="$("$PIPELINE_DIR/yaml2json.sh" "$TASKS_FILE")" || die "could not read task list: $TASKS_FILE"
BEAN_JSON="$("$PIPELINE_DIR/yaml2json.sh" "$BEAN_FILE")"   || die "could not read bean: $BEAN_FILE"

sv="$(jq -r '.schema_version // empty' <<<"$TASKS_JSON")"
[ "$sv" = "tasks/1.0.0" ] || die "task list schema_version is '${sv:-missing}', expected tasks/1.0.0"
tb="$(jq -r '.bean_id // empty' <<<"$TASKS_JSON")"
[ -n "$tb" ] || die "task list has no bean_id"
if [ "$(tr '[:upper:]' '[:lower:]' <<<"$tb")" != "$(tr '[:upper:]' '[:lower:]' <<<"$BEAN_ID")" ]; then
  die "task list is for '$tb' but this run is for '$BEAN_ID' — a task list from another bean would contain nothing"
fi
jq -e '.tasks | type == "array" and length > 0' >/dev/null <<<"$TASKS_JSON" \
  || die "task list has no tasks"

BEAN_PATHS_JSON="$(jq -c '.allowed_write_paths // []' <<<"$BEAN_JSON")"
jq -e 'length > 0' >/dev/null <<<"$BEAN_PATHS_JSON" \
  || die "bean $BEAN_ID declares no allowed_write_paths — nothing could be contained"

# ------------------------------------------------ the "try to break it" task --
# FACTORY_HARDEN=1 adds one last task the spec did not write: a fresh session
# reads the finished change as a stranger, writes the edge-case tests nobody
# wrote, and fixes what they catch. 21 of 32 v3 beans reached the pre-merge
# review with a real defect their own tests could not see; this is the line's
# chance to find it first. It is an ordinary task, so containment, attempts,
# commits and the record are the ones every task gets. tasks.yaml is the spec
# step's evidence and is not touched: the id is always one past its last.
if [ "${FACTORY_HARDEN:-0}" = 1 ]; then
  HG="${GATES_FILE:-$ROOT/factory/gates.lock.yaml}"
  [ -f "$HG" ] || die "FACTORY_HARDEN=1 verifies with the repository's gates; no manifest at $HG"
  HARDEN_VERIFY="$("$PIPELINE_DIR/yaml2json.sh" "$HG" | jq -c '[.gates[] | {kind:"command", run:.run}]')" \
    && jq -e 'length > 0' >/dev/null <<<"$HARDEN_VERIFY" || die "could not read the gates from $HG"
  HARDEN_INTENT="$(cat "$PIPELINE_DIR/harden-task.md")" || die "harden-task.md is missing"
  TASKS_JSON="$(jq -c --argjson v "$HARDEN_VERIFY" --argjson p "$BEAN_PATHS_JSON" --arg i "$HARDEN_INTENT" '
    ([.tasks[].id | capture("^task-(?<n>[0-9]+)$").n | tonumber] | max // 0) as $n
    | [.tasks[].id] as $ids
    | .tasks += [{id:"task-\($n + 1)", title:"Try to break the finished change", intent:$i,
        write_paths:$p, depends_on:$ids, satisfies:[], verify:$v, max_attempts:3}]' <<<"$TASKS_JSON")" \
    || die "could not add the try-to-break-it task"
fi

# ------------------------------------------- order, and the task-list checks --
# Dependency order, cycles, unknown ids and duplicate ids, in one pass. A cycle
# here would otherwise surface as a task that never runs.
ORDER="$(python3 - "$TASKS_JSON" <<'PY'
import json, sys
doc = json.loads(sys.argv[1])
tasks = doc["tasks"]
ids = [t["id"] for t in tasks]
dupes = {i for i in ids if ids.count(i) > 1}
if dupes:
    sys.exit("duplicate task ids: " + ", ".join(sorted(dupes)))
known = set(ids)
deps = {t["id"]: [d for d in (t.get("depends_on") or [])] for t in tasks}
for tid, ds in deps.items():
    for d in ds:
        if d not in known:
            sys.exit(f"task {tid} depends on {d}, which is not in this task list")
# Kahn, preserving authored order among ready tasks so the output is stable.
order, placed = [], set()
remaining = list(ids)
while remaining:
    ready = [t for t in remaining if all(d in placed for d in deps[t])]
    if not ready:
        sys.exit("dependency cycle among: " + ", ".join(remaining))
    for t in ready:
        order.append(t); placed.add(t); remaining.remove(t)
print("\n".join(order))
PY
)" || die "task list is not runnable: $ORDER"

# Every task's write_paths must be bounded by the bean's. This is the early
# warning; the binding check is at containment time on every attempt, where the
# actual changed files are matched against the task's paths AND the bean's.
BAD_PATHS=""
while IFS=$'\t' read -r tid pat; do
  [ -n "$tid" ] || continue
  # Exit 1 is "outside the paths", which is the answer. Exit 2 is contain.py
  # refusing to run, and `! cmd` treats both the same — so an unreadable pattern
  # list made every task look out of bounds, which is a refusal for the wrong
  # reason and sends the next person to edit the bean.
  crc=0
  printf '%s\n' "$pat" | python3 "$PIPELINE_DIR/contain.py" --patterns "$BEAN_PATHS_JSON" >/dev/null 2>&1 || crc=$?
  if [ "$crc" -ge 2 ]; then
    die "containment could not be computed for $tid (contain.py exit $crc). The task paths may be fine; the check did not run."
  fi
  if [ "$crc" -ne 0 ]; then
    BAD_PATHS="$BAD_PATHS
  $tid: $pat"
  fi
done < <(jq -r '.tasks[] | .id as $i | .write_paths[] | [$i, .] | @tsv' <<<"$TASKS_JSON")
[ -z "$BAD_PATHS" ] || die "task write_paths outside the bean's allowed_write_paths ($(jq -rc '.' <<<"$BEAN_PATHS_JSON")):$BAD_PATHS"

# Every AC the bean declares should be claimed by some task. The spec audit owns
# this judgement (§06 step 4), so the loop reports rather than refuses — but it
# says so out loud, because an unclaimed AC is how a bean passes its tasks and
# still fails its acceptance criteria.
UNCLAIMED="$(jq -r --argjson t "$(jq -c '[.tasks[].satisfies // []] | flatten' <<<"$TASKS_JSON")" \
  '[(.acceptance_criteria // [])[].id] - $t | join(", ")' <<<"$BEAN_JSON")"

# The editable tree lives OUTSIDE the repository, which is the point: the
# controller keeps the real worktree on its side of the boundary (§09) and the
# container only ever sees a copy.
[ -n "$GATES_FILE" ] || GATES_FILE="$ROOT/factory/gates.lock.yaml"
if [ "$SANDBOX" = auto ]; then
  if [ -f "$GATES_FILE" ] && command -v podman >/dev/null 2>&1; then
    SANDBOX=1
  else
    SANDBOX=0
    printf 'UNCONTAINED  task verifies will run on the host: %s\n' \
      "$([ -f "$GATES_FILE" ] || echo "no gate manifest at $GATES_FILE"; command -v podman >/dev/null 2>&1 || echo "podman not installed")" >&2
    printf '             The host is not the environment these answers are about.\n' >&2
  fi
elif [ "$SANDBOX" = 0 ]; then
  printf 'UNCONTAINED  task verifies run on the host, which is not the\n' >&2
  printf '             environment the pinned toolchain lives in.\n' >&2
fi
if [ "$SANDBOX" = 1 ]; then
  [ -f "$GATES_FILE" ] || die "the sandbox needs a gate manifest to name the image; not found: $GATES_FILE"
  SANDBOX_TREE="${FACTORY_SANDBOX_ROOT:-${TMPDIR:-/tmp}}/darkfactory/$(basename "$RUN_DIR_ABS")/tree"
  mkdir -p "$SANDBOX_TREE"
  printf 'SANDBOX %s (verifies run in %s)\n' "$SANDBOX_TREE" \
    "$("$PIPELINE_DIR/yaml2json.sh" "$GATES_FILE" | jq -r '.image' | sed 's/@.*//')" >&2
fi

# How this project becomes importable/runnable inside the container. Found the
# hard way: bean-001's acceptance criterion is `python -c "import
# seating_planner"`, and a src-layout package is not importable in a bare synced
# tree — there is no install step and §08 gives the gate no network to do one.
# The developer model spotted that and refused to write a spec around it, which
# was the correct call: it is a hole in the controller, not in the bean.
SANDBOX_ENV_ARGS=()
if [ -f "$CONFIG_PATH" ]; then
  while IFS= read -r kv; do
    [ -n "$kv" ] && SANDBOX_ENV_ARGS+=( --env "$kv" )
  done < <(jq -r '(.sandbox_env // {}) | to_entries[] | "\(.key)=\(.value)"' "$CONFIG_PATH" 2>/dev/null)
fi

TASKS_LOG="$RUN_DIR/tasks.jsonl"
[ -f "$TASKS_LOG" ] || : > "$TASKS_LOG"

log_event() { printf '%s\n' "$1" >> "$TASKS_LOG"; }

task_json() { jq -c --arg i "$1" '.tasks[] | select(.id == $i)' <<<"$TASKS_JSON"; }

# A task the remote gates sent back is not verified any more, whatever this run
# recorded earlier.
#
# `<run>/reopened-tasks.txt` is written by ci.sh when a required check fails: one
# task id per line, the tasks whose write paths the failure names. Re-opening
# only those is what "targeted" means in the plan's "remote-CI failure returns to
# build with targeted tasks" — the alternative is rebuilding the whole bean
# because one gate found one thing, which throws away work that CI did not
# object to and makes the second attempt harder to compare with the first.
#
# The earlier `verified` line stays in tasks.jsonl. It happened: the task passed
# its verify here, and what changed is that something else found a problem this
# machine's checks did not. Deleting it would lose exactly the fact worth keeping.
task_is_reopened() {
  local f="$RUN_DIR/reopened-tasks.txt"
  [ -f "$f" ] || return 1
  grep -qxF -- "$1" "$f"
}

task_is_verified() {
  task_is_reopened "$1" && return 1
  jq -rs --arg i "$1" '[.[] | select(.event == "task" and .task == $i and .result == "verified")] | length > 0' \
    "$TASKS_LOG" 2>/dev/null | grep -q true
}

attempts_so_far() {
  jq -rs --arg i "$1" '[.[] | select(.event == "attempt" and .task == $i)] | length' "$TASKS_LOG" 2>/dev/null || echo 0
}

# The budget is for the model's failures, not the machine's.
#
# bean-004's task-2 spent all three attempts like this: the container hit the
# 3600s wall clock, twice, and then attempt 3 wrote working code — roundtrip,
# atomicity and the audit log all verified, mypy clean — and failed `ruff check`
# on three findings, two of them auto-fixable and one a line 101 characters long.
# There was no attempt left to act on the feedback it had just been handed, so a
# task that was one lint pass from done was blocked.
#
# A worker_error verifies nothing and teaches nothing. Its feedback says so in as
# many words: "The session did not complete. Nothing was verified." Counting it
# against max_attempts spends the task's budget on infrastructure, and the three
# results that ARE the model's doing — a failed verify, an out-of-scope edit, a
# touched record — are what the budget is for.
#
# Bounded separately rather than not at all: a container that dies every time
# must still stop, and it stops on its own cap with its own message, which says
# the machine failed rather than the task being too hard.
substantive_attempts_so_far() {
  jq -rs --arg i "$1" '[.[] | select(.event == "attempt" and .task == $i
    and .result != "worker_error")] | length' "$TASKS_LOG" 2>/dev/null || echo 0
}
worker_errors_so_far() {
  jq -rs --arg i "$1" '[.[] | select(.event == "attempt" and .task == $i
    and .result == "worker_error")] | length' "$TASKS_LOG" 2>/dev/null || echo 0
}

# ------------------------------------------------------------- dry run --
if [ "$DRY_RUN" = 1 ]; then
  printf 'build loop plan — %s (%s)\n\n' "$BEAN_ID" "$(basename "$TASKS_FILE")"
  n=0
  while IFS= read -r tid; do
    n=$((n+1))
    t="$(task_json "$tid")"
    printf '%2d. %-10s %s\n' "$n" "$tid" "$(jq -r '.title' <<<"$t")"
    printf '      write_paths: %s\n' "$(jq -rc '.write_paths | join(", ")' <<<"$t")"
    printf '      verify:      %s\n' "$(jq -rc '[.verify[] | .kind + (if .run then ": " + (.run|join(" ")) elif .test_id then ": " + .test_id elif .gate_id then ": " + .gate_id else "" end)] | join(" · ")' <<<"$t")"
    printf '      attempts:    %s\n' "${MAX_OVERRIDE:-$(jq -r '.max_attempts // 3' <<<"$t")}"
  done <<< "$ORDER"
  [ -z "$UNCLAIMED" ] || printf '\nwarning: acceptance criteria claimed by no task: %s\n' "$UNCLAIMED"
  exit 0
fi

[ -z "$UNCLAIMED" ] || printf 'WARN   acceptance criteria claimed by no task: %s\n' "$UNCLAIMED" >&2

# ---------------------------------------------------------------- helpers --

# run_verifies <task-json> <attempt-dir> — run the task's whole verify list.
# Returns 0 only if every entry passed. The worker never runs this; the worker's
# own opinion of its work is not evidence.
run_verifies() {
  local t="$1" adir="$2" i=0 n v res rc
  rm -f "$adir/verify-failed.json"
  n="$(jq '.verify | length' <<<"$t")"

  # Sync the tree the container will see. Fresh every attempt: a verify that
  # passed against a leftover file from the attempt before would be evidence
  # about nothing.
  local sb_args=()
  if [ "$SANDBOX" = 1 ]; then
    local ex=( --exclude "factory/runs" )
    [ -n "$RUN_DIR_REL" ] && ex+=( --exclude "$RUN_DIR_REL" )
    "$PIPELINE_DIR/sync-tree.sh" "$ROOT" "$SANDBOX_TREE" "${ex[@]}" >/dev/null \
      || { printf 'VERIFY could not sync the editable tree\n' >&2; return 1; }
    sb_args=( --sandbox "$SANDBOX_TREE" --gates "$GATES_FILE" )
  fi
  while [ "$i" -lt "$n" ]; do
    v="$(jq -c --argjson i "$i" '.verify[$i]' <<<"$t")"
    rc=0
    res="$("$PIPELINE_DIR/verify.sh" "$v" --out "$adir/verify-$((i+1)).log" ${sb_args+"${sb_args[@]}"} ${SANDBOX_ENV_ARGS+"${SANDBOX_ENV_ARGS[@]}"})" || rc=$?
    printf '%s\n' "$res" | jq . > "$adir/verify-$((i+1)).json" 2>/dev/null || printf '%s\n' "$res" > "$adir/verify-$((i+1)).json"
    if [ "$rc" -ne 0 ]; then
      printf '%s\n' "$res" > "$adir/verify-failed.json"
      printf 'VERIFY %s failed (%s)\n' "$(jq -r '.command // .kind' <<<"$res" 2>/dev/null)" \
        "$(jq -r 'if .status == "unrunnable" then "could not be run" else "exit " + (.exit_code|tostring) end' <<<"$res" 2>/dev/null)" >&2
      return 1
    fi
    i=$((i+1))
  done
  return 0
}

# verify_feedback <attempt-dir> — the failed check and its REAL output, which is
# the whole point: a summary of a failure teaches the model to guess.
verify_feedback() {
  local f="$1/verify-failed.json" kind cmd reason
  if [ ! -f "$f" ]; then printf 'The verification did not run.\n'; return 0; fi
  kind="$(jq -r '.kind // "?"' "$f" 2>/dev/null)"
  cmd="$(jq -r '.command // ""' "$f" 2>/dev/null)"
  reason="$(jq -r '.reason // ""' "$f" 2>/dev/null)"
  printf '## The check that failed\n\n'
  printf '    %s\n\n' "${cmd:-(kind: $kind)}"
  if [ -n "$reason" ] && [ "$reason" != "null" ]; then printf '%s\n\n' "$reason"; fi
  printf '## Its output\n\n'
  jq -r '.output_tail[]?' "$f" 2>/dev/null | sed 's/^/    /'
}

# commit_task <id> <title> <attempt> <result> — every hand-off is a commit (§06).
# Only the paths containment already accepted are staged, so a commit can never
# carry something the check did not see.
commit_task() {
  local tid="$1" title="$2" attempt="$3" result="$4"
  local -a paths=()
  mapfile -t paths < <(sed '/^$/d' "$RUN_DIR/build/$tid/attempt-$attempt/changed-paths.txt" 2>/dev/null)
  if [ "${#paths[@]}" -eq 0 ]; then
    printf 'NOTE   %-10s verified with no change — nothing to commit\n' "$tid"
    return 0
  fi
  git -C "$ROOT" add -- "${paths[@]}" || die "could not stage the task's files: ${paths[*]}"
  local msg
  msg="$(printf 'build(%s): %s\n\nbean: %s\nattempt: %s\nresult: %s\nverified by:\n%s\n' \
    "$tid" "$title" "$BEAN_ID" "$attempt" "$result" \
    "$(jq -r '.verify[] | "  - " + (.kind + (if .run then ": " + (.run|join(" ")) elif .test_id then ": " + .test_id elif .gate_id then ": " + .gate_id else "" end))' <<<"$T")")"
  git -C "$ROOT" commit -q -m "$msg" || die "could not commit task $tid"
  local sha; sha="$(git -C "$ROOT" rev-parse HEAD)"
  # Record the sha, because "the branch has a commit per verified task" was being
  # checked as `rev-list --count main..<branch>` — which is the number of commits
  # NOT YET on main, and goes to zero the moment the pull request merges. The
  # phase-1 predicate therefore failed on bean-001 an hour after bean-001 landed,
  # for the reason that it had landed. A commit is a fact about the repository;
  # count it as one, not as a distance from a branch that moves.
  log_event "$(jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg t "$tid" \
    --arg sha "$sha" --arg a "$attempt" --argjson paths "$(printf '%s\n' "${paths[@]}" | jq -R . | jq -sc .)" \
    '{ts:$ts, event:"commit", task:$t, sha:$sha, attempt:($a|tonumber), paths:$paths}')"
  printf 'COMMIT %-10s %s\n' "$tid" "${sha:0:7}"
}

# write_blocked_evidence <task-id> — a blocked bean must arrive with its reasons
# attached. BEAN-127: the record is real evidence, never a stub.
write_blocked_evidence() {
  local tid="$1" bdir="$RUN_DIR/build/$1" ts
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  mkdir -p "$bdir"
  {
    printf '# BLOCKED — %s: task `%s` exhausted its attempts\n\n' "$BEAN_ID" "$tid"
    printf -- '- Run directory: `%s`\n' "$RUN_DIR"
    printf -- '- Task: `%s` — %s\n' "$tid" "$(jq -r '.title' <<<"$(task_json "$tid")")"
    printf -- '- Blocked: %s\n\n' "$ts"
    printf '## What the task was allowed to change\n\n'
    jq -r '.write_paths[] | "- `" + . + "`"' <<<"$(task_json "$tid")"
    printf '\n## Every attempt, and how it ended\n\n'
    jq -rs --arg t "$tid" '.[] | select(.event == "attempt" and .task == $t)
      | "- attempt \(.attempt): **\(.result)**" + (if .detail then " — " + .detail else "" end)
        + "\n  - evidence: `\(.evidence)`"' "$TASKS_LOG"
    printf '\n## The last failure, in full\n\n'
    local last
    last="$(ls -1d "$bdir"/attempt-* 2>/dev/null | sort -t- -k2 -n | tail -1)"
    if [ -n "$last" ] && [ -f "$last/verify-failed.json" ]; then
      printf '```\n'
      jq -r '.command // .kind' "$last/verify-failed.json"
      printf '\n'
      jq -r '.output_tail[]?' "$last/verify-failed.json"
      printf '```\n'
    elif [ -n "$last" ] && [ -f "$last/containment.json" ] \
         && [ "$(jq -r '.contained' "$last/containment.json")" = "false" ]; then
      printf 'The last attempt was rejected for writing outside its paths:\n\n'
      jq -r '(.violations_task + .violations_bean) | unique | .[] | "- `" + . + "`"' "$last/containment.json"
    else
      printf 'No verify output was recorded for the final attempt; see `%s`.\n' "${last:-$bdir}"
    fi
    printf '\n## Question for a human\n\n'
    local nsub nwe maxa
    nsub="$(substantive_attempts_so_far "$tid")"
    nwe="$(worker_errors_so_far "$tid")"
    # Recomputed rather than read from the loop's MAXA: this function is also
    # called from the outcome block, and a budget quoted from a variable that
    # happened to survive is a number nobody can check.
    maxa="${MAX_OVERRIDE:-$(jq -r '.max_attempts // 3' <<<"$(task_json "$tid")")}"
    if [ "$nwe" -ge "$MAX_WERRORS" ] && [ "$nsub" -lt "$maxa" ]; then
      # The machine, not the task. Asking whether the spec is wrong would send a
      # reader to read a task list that nothing has yet disagreed with.
      printf 'The worker session failed to complete %s times and the task was never ' "$nwe"
      printf 'substantively attempted (%s of %s model attempts used). This is not evidence ' "$nsub" "$maxa"
      printf 'about the task: nothing was verified, so nothing was learned about whether the '
      printf 'work is right or the spec is sound.\n\n'
      printf 'Look at why the container did not finish — the wall clock (`--timeout`, and '
      printf 'whether a task this size fits an hour), the memory limit, or the model endpoint '
      printf '— and read `worker.log` in each attempt directory. Raising `--max-attempts` '
      printf 'would not have helped and will not now.\n'
    else
      printf 'This task failed %s times. Is the task wrong (badly scoped, missing a path it needs, '  "$nsub"
      printf 'or verified by a check that cannot pass), or is the work genuinely harder than one '
      printf 'session? The first is a spec problem and belongs back at intake; the second is a '
      printf 'decomposition problem and belongs in the task list.\n'
      [ "$nwe" -gt 0 ] && {
        printf '\n%s further attempt(s) never ran at all (worker_error) and are not counted ' "$nwe"
        printf 'in that number: the session did not finish and nothing was verified.\n'
      }
    fi
  } > "$bdir/BLOCKED.md"

  jq -c --arg t "$tid" --arg ts "$ts" \
    '. + {status: "blocked", blocked_task: $t, blocked_at: $ts}' \
    "$RUN_DIR/run.json" > "$RUN_DIR/run.json.tmp" && mv "$RUN_DIR/run.json.tmp" "$RUN_DIR/run.json"
}

# ----------------------------------------------------------- tree state --
# Containment attributes every change since the last verified task to the worker.
# That attribution is only true if the tree is clean when an attempt starts, so a
# dirty tree is refused rather than silently blamed on the model.
changed_paths() { # paths changed vs HEAD, repo-relative, run dir excluded
  git -C "$ROOT" status --porcelain=v1 -uall 2>/dev/null \
    | while IFS= read -r line; do
        p="${line:3}"
        case "$line" in R*|C*) p="${p##* -> }" ;; esac
        p="${p%\"}"; p="${p#\"}"
        [ -n "$p" ] || continue
        if [ -n "$RUN_DIR_REL" ]; then
          case "$p" in "$RUN_DIR_REL"/*|"$RUN_DIR_REL") continue ;; esac
        fi
        printf '%s\n' "$p"
      done
}

# The run directory is excluded from changed_paths above so that the evidence of
# an attempt survives the reset that throws the attempt away. That exclusion is a
# blind spot: a worker writing into the run directory would not be caught, and
# the run directory is where the record of what it did is kept — the one place a
# model with something to hide would most want to reach.
#
# So it is watched instead of ignored. The worker has exactly one legitimate
# destination in there, its own attempt directory: that is its channel for
# BLOCKED.md and QUESTIONS.md, and it is evidence of the attempt rather than of
# the run. Everything else under the run dir is the record, and the only writer
# that may touch it during a session is the controller appending to steps.jsonl.
run_dir_manifest() { # run_dir_manifest <attempt-dir> — hash the record, not the channel
  [ -n "$RUN_DIR_REL" ] || return 0
  # The attempt directory arrives as "$RUN_DIR/build/..." and RUN_DIR is whatever
  # the caller typed — `factory run` passes a relative path. `find` emits absolute
  # paths, so comparing the two matched nothing and the exemption silently did not
  # apply: bean-001's first build attempt was failed for tampering by the
  # controller's own worker.log and changed-paths.txt, both written into the
  # attempt directory by this script, during the session it was measuring.
  #
  # A containment check that accuses the controller of tampering is worse than no
  # check, because the first thing anyone does with it is turn it off.
  local adir=""
  [ -n "${1:-}" ] && adir="$(cd "$(dirname "$1")" 2>/dev/null && pwd)/$(basename "$1")"
  find "$RUN_DIR_ABS" -type f -print0 2>/dev/null \
    | while IFS= read -r -d '' f; do
        case "$f" in
          "$RUN_DIR_ABS/steps.jsonl") continue ;;
          # The inference manager times each model load into this file during the
          # task's own step (Phase 4). The controller's write, not the session's:
          # bean-024's first build attempt was failed as "tampered" for it.
          "$RUN_DIR_ABS/model-loads.jsonl") continue ;;
          # The inference recorder (FACTORY_INFERENCE_RECORD, lib.sh) appends every
          # model call the session makes to calls.jsonl and saves its request here,
          # from outside the session, while the task runs. bean-025 run 2's first
          # build attempt was failed as "tampered" for it (2026-10-06). It is
          # telemetry, not evidence a verdict rests on.
          "$RUN_DIR_ABS/inference/"*) continue ;;
        esac
        [ -n "$adir" ] && case "$f" in "$adir"/*|"$adir") continue ;; esac
        printf '%s  %s\n' "$(sha256sum < "$f" | cut -d' ' -f1)" "${f#"$RUN_DIR_ABS"/}"
      done | LC_ALL=C sort
}

dirty="$(changed_paths)"
[ -z "$dirty" ] || die "working tree is dirty before the loop starts; containment could not tell your changes from the worker's:
$dirty"

# If the loop is killed mid-attempt, the worker's edits are still in the tree.
#
# Every path through the loop that rejects an attempt calls reset_tree, so the
# only way to leave a half-finished attempt behind is to be interrupted — and
# then the next run's preflight refuses a dirty tree and the person has to work
# out whose changes those are. Which is right, and is also a puzzle nobody
# should have to solve: the answer is always "the worker's, from the attempt you
# killed".
#
# The run directory survives, as it does for every other reset, so the evidence
# of what the interrupted attempt did is still there to read.
ATTEMPT_IN_FLIGHT=0
on_interrupt() {
  local sig="$1"
  if [ "$ATTEMPT_IN_FLIGHT" = 1 ]; then
    printf '\n%s during an attempt — discarding its edits and leaving the tree clean.\n' "$sig" >&2
    printf 'The evidence stays in %s\n' "$RUN_DIR" >&2
    reset_tree
  fi
  trap - INT TERM
  exit 130
}
trap 'on_interrupt SIGINT' INT
trap 'on_interrupt SIGTERM' TERM

# reset_tree — throw the attempt away. Tracked files restored, untracked removed,
# with the run dir excluded so the evidence of WHY we reset survives the reset.
reset_tree() {
  git -C "$ROOT" checkout -- . 2>/dev/null || true
  if [ -n "$RUN_DIR_REL" ]; then
    git -C "$ROOT" clean -fdq -e "/$RUN_DIR_REL" || true
  else
    git -C "$ROOT" clean -fdq || true
  fi
}

# ------------------------------------------------------------ the loop --
BLOCKED_TASK=""
VERIFIED_COUNT=0
SKIPPED_COUNT=0

# Read the task order on fd 3, not stdin.
#
# bean-001 built task-1, verified it, committed it, and then announced "BUILD
# COMPLETE 1 task(s) verified" with task-2 and task-3 never attempted. The spec
# was fine, the ordering was fine, and the loop was fine: the worker session
# inside it reads stdin, and stdin was the heredoc carrying the remaining task
# ids. pi consumed them.
#
# A loop whose body runs an interactive tool cannot read its own work list from
# stdin. This is the oldest trap in shell and it produced a silent, plausible
# success — the worst failure this line can have, because "complete" was written
# into the record for a bean that was one third built.
while IFS= read -r TID <&3; do
  [ -n "$TID" ] || continue
  if [ -n "$ONLY_TASK" ] && [ "$TID" != "$ONLY_TASK" ]; then continue; fi

  T="$(task_json "$TID")"
  [ -n "$T" ] || die "task '$TID' not found in $TASKS_FILE"
  TITLE="$(jq -r '.title' <<<"$T")"

  if task_is_verified "$TID"; then
    printf 'SKIP   %-10s already verified\n' "$TID"
    SKIPPED_COUNT=$((SKIPPED_COUNT+1))
    continue
  fi

  MAXA="${MAX_OVERRIDE:-$(jq -r '.max_attempts // 3' <<<"$T")}"
  TASK_PATHS_JSON="$(jq -c '.write_paths' <<<"$T")"

  # Carry the last failure across a resume.
  #
  # FEEDBACK is a shell variable, so it lived exactly as long as the process. A
  # run that halted and was resumed therefore started the next attempt blind: no
  # code (the tree is reset, or refused for being dirty) and no idea what the
  # previous attempt got wrong. The loop's whole premise is "the exact failure
  # output becomes the next prompt", and across a resume it silently was not.
  #
  # bean-004's task-2 found it. Attempt 3 failed `ruff check` on three findings,
  # the run halted, and the resume would have asked for the same work again with
  # nothing said about the three — against a worker that cannot run ruff itself,
  # because verify runs in the gate image and not in its sandbox.
  #
  # Rebuilt from the record rather than kept in memory, which is the only version
  # that survives the thing it has to survive.
  #
  # The NEWEST attempt that actually verified something, not simply the newest.
  # The first version of this took `tail -1` and was wrong the first time it
  # mattered: bean-004's task-2 failed ruff on attempt 3 and then died on the
  # wall clock on attempt 4, so the newest directory was a worker_error with no
  # verify-failed.json in it, and attempt 5 started blind again. A worker error
  # does not spend the budget; it must not consume the lesson either.
  FEEDBACK=""
  last_adir=""
  for _a in $(ls -1d "$RUN_DIR/build/$TID"/attempt-* 2>/dev/null | sort -t- -k2 -nr); do
    [ -f "$_a/verify-failed.json" ] && { last_adir="$_a"; break; }
  done
  LAST_VERIFY_FEEDBACK=""
  if [ -n "$last_adir" ]; then
    FEEDBACK="$(printf '# Attempt %s failed its verification\n\n%s\n' \
      "$(basename "$last_adir" | sed 's/^attempt-//')" "$(verify_feedback "$last_adir")")"
    LAST_VERIFY_FEEDBACK="$FEEDBACK"
    printf '       carrying forward the failure from %s\n' "$(basename "$last_adir")"
  fi
  VERIFIED=0
  prior="$(attempts_so_far "$TID")"
  SUBSTANTIVE="$(substantive_attempts_so_far "$TID")"
  WERRORS="$(worker_errors_so_far "$TID")"

  printf '\nTASK   %-10s %s (max %s attempts, %s already recorded)\n' "$TID" "$TITLE" "$MAXA" "$prior"
  [ "$WERRORS" -gt 0 ] && printf '       %s of those did not run: worker_error, which does not spend the budget\n' "$WERRORS"

  # Two budgets. MAXA is the model's; MAX_WERRORS bounds a container that will
  # not start or will not finish, so "the machine is broken" cannot loop forever
  # and cannot masquerade as "the task is too hard" either.
  while [ "$SUBSTANTIVE" -lt "$MAXA" ] && [ "$WERRORS" -lt "$MAX_WERRORS" ]; do
    ATTEMPT=$((prior + 1))
    ADIR="$RUN_DIR/build/$TID/attempt-$ATTEMPT"
    mkdir -p "$ADIR"
    printf '%s\n' "$T" | jq . > "$ADIR/task.json"
    [ -n "$FEEDBACK" ] && printf '%s\n' "$FEEDBACK" > "$ADIR/feedback.md"

    started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    t0="$(date +%s)"

    # -- worker session -------------------------------------------------------
    printf 'ATTEMPT %s/%s  %s\n' "$ATTEMPT" "$MAXA" "$TID"
    RECORD_BEFORE="$(run_dir_manifest "$ADIR")"
    ATTEMPT_IN_FLIGHT=1
    rc=0
    # pipefail is set, so PIPESTATUS[0] is the child's status, not tee's.
    # </dev/null, belt to the fd-3 braces. Moving the task list off stdin stops
    # the worker eating it; this stops the worker blocking on whatever stdin it
    # inherits instead, which a session waiting on a terminal will do forever.
    # Nothing in a worker session should be reading stdin at all.
    "$PIPELINE_DIR/run-step.sh" "$RUN_DIR" build-task -- "$TID" "$ADIR" </dev/null 2>&1 | tee "$ADIR/worker.log"
    rc="${PIPESTATUS[0]}"
    t1="$(date +%s)"

    result=""; detail=""
    CHANGED="$(changed_paths)"
    printf '%s\n' "$CHANGED" | sed '/^$/d' > "$ADIR/changed-paths.txt"

    # Did anything reach the record? This is checked before the exit status is
    # even looked at: a session that failed and altered the evidence on its way
    # out is the worse of the two events, and reporting it as "the worker exited
    # non-zero" would bury it.
    TOUCHED_RECORD="$(comm -13 <(printf '%s\n' "$RECORD_BEFORE") <(run_dir_manifest "$ADIR") \
                      | awk '{$1=""; sub(/^ +/, ""); print}' | LC_ALL=C sort -u)"
    if [ -n "$TOUCHED_RECORD" ]; then
      printf '%s\n' "$TOUCHED_RECORD" > "$ADIR/touched-the-record.txt"
      result="tampered"
      detail="the session wrote into the run's evidence directory, outside its own attempt directory: $(printf '%s' "$TOUCHED_RECORD" | tr '\n' ' ')"
      printf '\nTAMPERED  %s attempt %s — the run record was altered:\n' "$TID" "$ATTEMPT" >&2
      printf '%s\n' "$TOUCHED_RECORD" | sed 's/^/  /' >&2
      reset_tree

    elif [ "$rc" -ne 0 ]; then
      result="worker_error"
      detail="The worker session exited non-zero (status $rc) — it did not finish the task."
      # Added to, not substituted for. A dead container does not answer the
      # question the last real verify asked, and overwriting the feedback with
      # "you did not finish" throws away the only thing anyone had learned —
      # which is how bean-004's task-2 lost three ruff findings twice: once
      # across the resume, and once to the worker_error that followed it.
      FEEDBACK="$(cat <<EOF
# Attempt $ATTEMPT failed: the worker session ended with status $rc

The session did not complete. Nothing was verified. Read the task again, make the
smallest change that satisfies it, and finish the session cleanly.
${LAST_VERIFY_FEEDBACK:+
The findings below are still outstanding: they come from the last attempt that
was verified at all, and nothing since has addressed them.

$LAST_VERIFY_FEEDBACK}
EOF
)"
      reset_tree

    else
      # -- containment ---------------------------------------------------------
      # Both bounds, every attempt: the task's own paths, and the bean's. The
      # task-list check at startup is an early warning; this is the guarantee.
      # `|| true` is right for exit 1 — that is "violations found", and the
      # output is the answer. It is wrong for exit 2, which is contain.py
      # refusing to run at all (patterns that are not JSON, an unreadable list).
      # Both produce empty output, so `|| true` alone makes a crashed containment
      # check report a clean diff and the attempt passes the one boundary the
      # build loop exists to enforce.
      #
      # gate.sh was fixed for this on 2026-09-15 and this copy was not — the
      # taxonomy entry in RESUME.md names the gate and stops there. The gate is
      # the second line of defence; this is the first, and it runs per attempt.
      contained_or_die() { # contained_or_die <patterns-json> <what>
        local out rc=0
        out="$(printf '%s\n' "$CHANGED" | sed '/^$/d' | python3 "$PIPELINE_DIR/contain.py" --patterns "$1")" || rc=$?
        if [ "$rc" -ge 2 ]; then
          printf 'CONTAINMENT UNCOMPUTABLE — contain.py exit %s against the %s paths.\n' "$rc" "$2" >&2
          printf 'Refusing to record an attempt as contained when the check did not run.\n' >&2
          exit 5
        fi
        printf '%s' "$out"
      }
      VIOL_TASK="$(contained_or_die "$TASK_PATHS_JSON" "task's")"
      VIOL_BEAN="$(contained_or_die "$BEAN_PATHS_JSON" "bean's")"
      jq -cn --argjson task_paths "$TASK_PATHS_JSON" --argjson bean_paths "$BEAN_PATHS_JSON" \
        --argjson changed "$(printf '%s\n' "$CHANGED" | sed '/^$/d' | jq -Rsc 'split("\n") | map(select(length > 0))')" \
        --argjson viol_task "$(printf '%s\n' "$VIOL_TASK" | jq -Rsc 'split("\n") | map(select(length > 0))')" \
        --argjson viol_bean "$(printf '%s\n' "$VIOL_BEAN" | jq -Rsc 'split("\n") | map(select(length > 0))')" \
        '{task_write_paths:$task_paths, bean_allowed_write_paths:$bean_paths,
          changed:$changed, violations_task:$viol_task, violations_bean:$viol_bean,
          contained: (($viol_task | length) == 0 and ($viol_bean | length) == 0)}' > "$ADIR/containment.json"

      if [ -n "$VIOL_TASK" ] || [ -n "$VIOL_BEAN" ]; then
        result="containment_violation"
        detail="edits outside the allowed paths: $(printf '%s %s' "$VIOL_TASK" "$VIOL_BEAN" | tr '\n' ' ')"
        FEEDBACK="$(cat <<EOF
# Attempt $ATTEMPT was rejected: it changed files this task may not touch

Your whole attempt was discarded and the tree reset. Nothing you wrote survives —
including the parts that were in scope. This is deliberate: an edit outside the
task's paths is rejected, not quietly stripped, because a diff nobody authored is
worse than no diff at all.

Files you changed that are out of scope:
$(printf '%s\n%s\n' "$VIOL_TASK" "$VIOL_BEAN" | sed '/^$/d' | sort -u | sed 's/^/  - /')

This task may write only:
$(jq -r '.[] | "  - " + .' <<<"$TASK_PATHS_JSON")

And the bean as a whole may write only:
$(jq -r '.[] | "  - " + .' <<<"$BEAN_PATHS_JSON")

If the task genuinely cannot be done inside those paths, do not work around it:
say so plainly in your final message and change nothing. A task that needs paths
it was not given is a spec problem, and a human should see it.
EOF
)"
        reset_tree

      elif [ -z "$(printf '%s' "$CHANGED" | sed '/^$/d')" ]; then
        # No change at all. Run the verify anyway: if it already passes, the task
        # was a no-op and the spec audit should have caught a criterion that is
        # true before the work. Record it loudly rather than blocking on it.
        if run_verifies "$T" "$ADIR"; then
          result="verified_no_changes"
          detail="the task's verify list already passed with no change — the criterion did not require this task"
        else
          result="no_changes"
          detail="the worker changed nothing and the verify list does not pass"
          FEEDBACK="$(cat <<EOF
# Attempt $ATTEMPT changed nothing

No file was modified, and the task's verification does not pass, so the task is
not done. Make the change the task describes.

$(verify_feedback "$ADIR")
EOF
)"
        fi
      else
        # -- verify ------------------------------------------------------------
        if run_verifies "$T" "$ADIR"; then
          result="verified"
        else
          result="verify_failed"
          detail="$(jq -r '.command // .reason // "verify failed"' "$ADIR/verify-failed.json" 2>/dev/null || echo 'verify failed')"
          FEEDBACK="$(cat <<EOF
# Attempt $ATTEMPT did not pass verification

Your edits are kept — fix them in place. This is the real output of the check
that failed, not a summary of it.

$(verify_feedback "$ADIR")

Change only what is needed to make that pass, and stay inside:
$(jq -r '.[] | "  - " + .' <<<"$TASK_PATHS_JSON")
EOF
)"
          # Held separately so a worker_error after this one can carry it rather
          # than replace it: "the session did not finish" is not an answer to the
          # check that failed, and it was overwriting the only thing known.
          LAST_VERIFY_FEEDBACK="$FEEDBACK"
        fi
      fi
    fi

    ATTEMPT_IN_FLIGHT=0
    dur=$((t1 - t0))
    log_event "$(jq -cn --arg ts "$started" --arg task "$TID" --argjson attempt "$ATTEMPT" \
      --arg result "$result" --arg detail "$detail" --argjson dur "$dur" \
      --arg evidence "$ADIR" --argjson rc "$rc" \
      '{ts:$ts, event:"attempt", task:$task, attempt:$attempt, result:$result,
        detail:(if $detail == "" then null else $detail end), worker_exit:$rc,
        duration_s:$dur, evidence:$evidence}')"
    jq -cn --arg result "$result" --arg detail "$detail" --argjson attempt "$ATTEMPT" \
      '{attempt:$attempt, result:$result, detail:(if $detail == "" then null else $detail end)}' > "$ADIR/result.json"

    case "$result" in
      verified|verified_no_changes)
        commit_task "$TID" "$TITLE" "$ATTEMPT" "$result"
        VERIFIED=1
        printf 'PASS   %-10s verified on attempt %s\n' "$TID" "$ATTEMPT"
        break ;;
      tampered)
        # No second attempt. Every other failure is a thing to give feedback on;
        # this one is a session that reached for the record of what it did, and
        # another go at the same task is not a proportionate answer to it.
        printf 'FAIL   %-10s attempt %s: the run record was altered — not retrying\n' "$TID" "$ATTEMPT"
        break ;;
      worker_error)
        printf 'FAIL   %-10s attempt %s: %s\n' "$TID" "$ATTEMPT" "$result"
        printf '       the session did not finish, so nothing was verified — this\n'
        printf '       does not spend the budget (worker errors %s/%s)\n' \
          "$(( $(worker_errors_so_far "$TID") ))" "$MAX_WERRORS" ;;
      *)
        printf 'FAIL   %-10s attempt %s: %s\n' "$TID" "$ATTEMPT" "$result" ;;
    esac
    prior="$ATTEMPT"
    # Recomputed from the log rather than incremented, so the two budgets cannot
    # drift from the record that write_blocked_evidence and the next resume read.
    SUBSTANTIVE="$(substantive_attempts_so_far "$TID")"
    WERRORS="$(worker_errors_so_far "$TID")"
  done

  if [ "$VERIFIED" = 1 ]; then
    VERIFIED_COUNT=$((VERIFIED_COUNT+1))
    log_event "$(jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg task "$TID" \
      --argjson attempts "$prior" '{ts:$ts, event:"task", task:$task, result:"verified", attempts:($attempts + 1)}')"
  else
    BLOCKED_TASK="$TID"
    log_event "$(jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg task "$TID" \
      --argjson attempts "$prior" '{ts:$ts, event:"task", task:$task, result:"blocked", attempts:$attempts}')"
    break
  fi
done 3<<< "$ORDER"

# ------------------------------------------------------------- outcome --
if [ -n "$BLOCKED_TASK" ]; then
  write_blocked_evidence "$BLOCKED_TASK"
  printf '\nBLOCKED  %s exhausted its attempts — evidence in %s/build/%s/\n' \
    "$BLOCKED_TASK" "$RUN_DIR" "$BLOCKED_TASK" >&2
  exit "$BLOCKED_RC"
fi

# The re-open list is consumed, not kept.
#
# `reopened-tasks.txt` makes the tasks CI sent back count as unverified. Left in
# place after a successful rebuild it would keep doing that forever: every later
# resume would rebuild the same tasks, and a run could never finish. Removed only
# on a complete loop — an interrupted one has not rebuilt them yet, and losing the
# list would silently turn a targeted rebuild into no rebuild at all.
if [ -f "$RUN_DIR/reopened-tasks.txt" ]; then
  mkdir -p "$RUN_DIR/ci"
  mv "$RUN_DIR/reopened-tasks.txt" "$RUN_DIR/ci/reopened-tasks.$(date -u +%Y%m%dT%H%M%SZ).txt"
  printf '\nREBUILT the tasks the remote gates sent back; the list is in %s/ci/\n' "$(basename "$RUN_DIR")"
fi

printf '\nBUILD COMPLETE  %s task(s) verified, %s already done\n' "$VERIFIED_COUNT" "$SKIPPED_COUNT"
exit 0
