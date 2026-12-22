#!/usr/bin/env bash
# orchestrate.sh — the pipeline driver.
#
# Owns the loop, the tier, the retry cap, and the halt. It NEVER does a step's
# work itself:
#   - child steps (spec, implement, doc, audit-*, pr) go through run-step.sh,
#     which launches the step's skill in a fresh child pi process;
#   - the two script steps (preflight, checks) invoke the canonical scripts,
#     which are the authoritative implementation of those steps.
#
# Tiers — read from the `**Pipeline Tier**` row of the bean's table; absent → full:
#   small: preflight → spec → build → gate → audit-impl → audit-package → pr
#   full:  preflight → spec → audit-spec → build → gate → audit-impl
#          → doc → audit-doc → audit-package → pr
#
# `gate` is "contain, classify, gate" (§06 step 6): the WHOLE diff checked
# against the bean's paths intersected with the repo's approved surface, the
# binding tier computed from the paths the diff actually touched, the size
# budget, a secret scan, then every gate, acceptance criterion and independent
# invariant run inside the sandbox. It replaces the older `checks` step, which
# only ran the gate commands.
#
# `build` is the task loop (spec §06 step 5), and it is a CONTROLLER step, not a
# model step: build-loop.sh drives it, opening one worker session per task and
# deciding each task itself. The one-shot `implement` step it replaces handed the
# whole spec to a single session — the largest single reason a 27B fails work it
# is otherwise capable of (§04).
# small still runs `spec` (JSON, no HTML): every audit needs a contract to
# judge against, and the package audit's scope check needs the spec's file list.
#
# Retry and halt (VERDICT-SCHEMA rule 3 — key off failed attempts, not
# attempts started):
#   - An audit FAIL is routed back to the step that made the artifact: that
#     step is re-entered with the FAIL verdict's findings, then the audit is
#     re-run. Each failed attempt is recorded under failed-attempts/.
#   - After the second failed attempt on the same step the run halts:
#     QUESTIONS.md is written at the run dir root and no third attempt is
#     started — not on resume either (the cap counts recorded failures).
#   - A non-audit step failing without a verdict is never retried blindly:
#     there are no findings to pass to a retry, so the run halts and
#     escalates immediately.
#
# --resume <run_dir>: continue at the first tier step with no recorded PASS;
# completed steps are not re-run. On resume the run keeps the branch run.json
# recorded — it is checked out, never recreated.
# --stop-after <step>: end the run cleanly after that step.
#
# Branching: the pipeline never authors on main. After preflight, the run
# branch bean/BEAN-NNN-<slug> (config branch_pattern, slug from the bean dir
# name) is created off main; run.json records it. A run that finds itself on
# main at an authoring step halts (PIPELINE_SKIP_BRANCH_CREATION=1 is a test
# seam that bypasses creation so the guard can be exercised).
#
# On a completed run (fully done, or clean stop), telemetry-report.sh runs
# and its table is printed.
set -euo pipefail
PIPELINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$PIPELINE_DIR/lib.sh"

HALT_RC=3

usage() {
  cat <<'EOF'
orchestrate.sh — the pipeline driver (tier, loop, retry cap, halt, rollup).

usage:
  orchestrate.sh <BEAN_ID> [--stop-after <step>]
  orchestrate.sh <BEAN_ID> --resume <run_dir>

Tiers (from the bean's `**Pipeline Tier**` table row; absent → full):
  small: preflight spec build gate audit-impl audit-package pr
  full:  preflight spec audit-spec build gate audit-impl doc audit-doc audit-package pr

An audit FAIL re-enters the authoring step with the verdict's findings, then
re-audits; a second failed attempt on the same step halts the run and writes
QUESTIONS.md. A non-audit step failure halts immediately (no findings to
retry with). --resume continues at the first step with no recorded PASS.
EOF
}

# ------------------------------------------------------------------ arguments
BEAN_ID=""
RESUME_DIR=""
STOP_AFTER=""
# Advisory audits: the judge still runs, still writes a judgement, and the
# controller still stamps a verdict from it — but a verdict short of accept does
# not halt the run. Only the model's opinion is softened; spec-check, gate.sh,
# package-check and every other deterministic check stay blocking, and a run that
# used this says so in its record and in its pull request.
ADVISORY_AUDITS="${FACTORY_ADVISORY_AUDITS:-0}"

# Killing the controller has to stop the line, not orphan it.
#
# The steps run as children — build-loop.sh, run-step.sh, and a worker container
# under those. A `kill` of this process alone leaves them running: build-loop
# carries on editing the repository, committing to the branch and writing into
# the run directory, for a run whose controller no longer exists. Ctrl+C in a
# terminal happens to work, because the shell signals the whole process group;
# anything that kills by pid does not. `tests/test-faults.sh` found this by
# doing exactly that.
#
# So: forward the signal down, wait for the children to take their own cleanup
# paths — build-loop resets the tree on INT/TERM — and only then leave.
#
# One limit worth knowing: bash does not run a trap while blocked on a foreground
# child, so a TERM sent to this process alone is deferred until the current step
# returns. Ctrl+C in a terminal does not have that problem, because the shell
# signals the whole process group and the child dies first. To stop a detached
# run promptly, signal the group: `kill -TERM -<pgid>`.
on_signal() {
  local sig="$1" kid
  printf '\n%s — stopping the line. Waiting for the current step to clean up.\n' "$sig" >&2
  # By parent, not by name and not by process group. `kill -$$` needs this to be
  # a group leader, which it is not when something else launched it; a name
  # pattern would match any shell whose command line mentions the pipeline,
  # including the one running the tests. pgrep -P is exact.
  for kid in $(pgrep -P $$ 2>/dev/null); do
    kill -TERM "$kid" 2>/dev/null || true
  done
  wait 2>/dev/null || true
  if [ -n "${RUN_DIR:-}" ] && [ -f "$RUN_DIR/run.json" ]; then
    jq -c --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg s "$sig" \
      '. + {status:"interrupted", interrupted_by:$s, interrupted_at:$ts}' \
      "$RUN_DIR/run.json" > "$RUN_DIR/run.json.tmp" 2>/dev/null \
      && mv "$RUN_DIR/run.json.tmp" "$RUN_DIR/run.json"
    printf 'The run record is at %s and says it was interrupted.\n' "$RUN_DIR" >&2
  fi
  trap - INT TERM
  exit 130
}
trap 'on_signal SIGINT' INT
trap 'on_signal SIGTERM' TERM
while [ $# -gt 0 ]; do
  case "$1" in
    --version) cat "$PIPELINE_DIR/VERSION"; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    --stop-after)
      [ $# -ge 2 ] || die "--stop-after requires a step name"
      STOP_AFTER="$2"; shift ;;
    --advisory-audits) ADVISORY_AUDITS=1 ;;
    --resume)
      [ $# -ge 2 ] || die "--resume requires a run directory"
      RESUME_DIR="$2"; shift ;;
    -*) die "unknown flag '$1' (only --stop-after and --resume are supported)" ;;
    *)
      [ -z "$BEAN_ID" ] || die "only one <BEAN_ID> is allowed (got '$1' after '$BEAN_ID')"
      BEAN_ID="$1" ;;
  esac
  shift
done
[ -n "$BEAN_ID" ] || { usage >&2; die "missing <BEAN_ID>"; }
# bean.schema.json says `^bean-[0-9]+$` and the benchmark corpus uses it; the
# forked scripts were written against an uppercase BEAN-NNN convention. The
# schema is the contract, so both spellings are accepted and the id is used as
# written from here on.
[[ "$BEAN_ID" =~ ^([Bb][Ee][Aa][Nn])-[0-9]+$ ]] || die "bean id must look like bean-NNN (got: $BEAN_ID)"
[ "$STOP_AFTER" = "" ] || [[ "$STOP_AFTER" =~ ^[a-z]+(-[a-z]+)*$ ]] \
  || die "--stop-after step name must be lowercase alphanumeric/hyphen (got: $STOP_AFTER)"
require_cmd jq
require_config

# -------------------------------------------------------------------- tier --
bean_dir() {
  local pattern d
  pattern="$(jq -r '.bean_dir_pattern // "ai/beans/BEAN-NNN-<slug>"' "$CONFIG_PATH")"
  pattern="${pattern//BEAN-NNN/$BEAN_ID}"
  local root
  root="$(repo_root)"
  local glob
  glob="$(cd "$root" && printf '%s ' "${pattern//<slug>/*}")"
  for d in $glob; do
    if [ -d "$d" ]; then printf '%s\n' "$d"; return 0; fi
  done
  return 1
}

BEAN_DIR="$(bean_dir)" || die "no bean directory for $BEAN_ID (looked under $(repo_root))"
BEAN_MD="$BEAN_DIR/bean.md"
[ -f "$BEAN_MD" ] || die "bean file not found: $BEAN_MD"

# -------------------------------------------------------------- run branch --
# The pipeline exists to end at a pull request, so its code changes land on the
# bean's branch: bean_pattern with the slug taken from the bean directory name
# (ai/beans/BEAN-125-pipeline-version -> bean/BEAN-125-pipeline-version).
branch_pattern="$(jq -r '.branch_pattern' "$CONFIG_PATH")"
[[ "$branch_pattern" == *"<slug>"* ]] || die "config branch_pattern must contain <slug>: $branch_pattern"
base="$(basename "$BEAN_DIR")"
if [[ "$base" == "$BEAN_ID-"* ]]; then slug="${base#"$BEAN_ID"-}"; else slug="$base"; fi
RUN_BRANCH="${branch_pattern//BEAN-NNN/$BEAN_ID}"
RUN_BRANCH="${RUN_BRANCH//<slug>/$slug}"
[ "$RUN_BRANCH" != "main" ] || die "branch_pattern resolves to 'main' — refuse to run on main: $branch_pattern"

# bean_tier — the value of the `**Pipeline Tier**` table row; "" if there is no row.
bean_tier() {
  local line val
  line="$(grep -m 1 -Ei 'pipeline[ _]tier' "$BEAN_MD" || true)"
  [ -n "$line" ] || { printf ''; return 0; }
  val="$(printf '%s\n' "$line" | awk -F'|' '
    { for (i = 1; i < NF; i++) {
        c = $i; gsub(/[^A-Za-z]/, "", c)
        if (c == "PipelineTier") { v = $(i+1); gsub(/^[ \t]+|[ \t]+$/, "", v); print v; exit }
      }
  }')"
  printf '%s\n' "${val:-}" | tr '[:upper:]' '[:lower:]' | sed -e 's/[[:space:]]//g'
}

if [ -n "$RESUME_DIR" ]; then
  # A resumed run keeps the tier it started with (stamped into run.json).
  TIER="$(jq -r '.tier // empty' "$RESUME_DIR/run.json" 2>/dev/null || true)"
  [ -n "$TIER" ] || TIER="$(bean_tier)"
else
  TIER="$(bean_tier)"
fi
[ -n "$TIER" ] || TIER="full"

case "$TIER" in
  small) STEPS=(preflight spec build gate audit-impl audit-package sync pr ci) ;;
  full)  STEPS=(preflight spec audit-spec build gate audit-impl doc audit-doc audit-package sync pr ci) ;;
  *) die "unknown pipeline tier '$TIER' in $BEAN_MD (expected small|full)" ;;
esac

if [ -n "$STOP_AFTER" ]; then
  found=0
  for s in "${STEPS[@]}"; do [ "$s" = "$STOP_AFTER" ] && found=1; done
  [ "$found" = 1 ] || die "--stop-after '$STOP_AFTER' is not in the $TIER tier: ${STEPS[*]}"
fi

# ------------------------------------------------------------------- lease --
# Nothing works on a bean without its lease (§09). Taken before preflight: the
# lease and the event log live in factory/runs/.state, which git ignores, so
# taking it does not dirty the tree preflight inspects. Released on every exit,
# including a signal; the bean's STATE stays where the run left it, which is what
# reconciliation reads. FACTORY_STATE=0 skips it (the suites that drive this
# script without a target repository).
LEASE_OWNER="$(hostname):$$"
if [ "${FACTORY_STATE:-1}" = 1 ]; then
  # Beside the runs it describes, under the config's runs_root, which the target
  # repository already ignores. A fixed factory/runs/.state dirtied the tree of a
  # repository whose runs live somewhere else (the suites use ai/runs).
  export FACTORY_STATE_DIR="${FACTORY_STATE_DIR:-$(runs_root_dir)/.state}"
  lease_args=(lease "$BEAN_ID" --owner "$LEASE_OWNER")
  if [ -n "$RESUME_DIR" ]; then
    export FACTORY_RESUME=1
    lease_args+=(--resume)
  fi
  lease_out="$("$(factory_python)" "$PIPELINE_DIR/beanstate.py" "${lease_args[@]}" 2>&1)" \
    || die "$lease_out"
  printf 'LEASE  %s\n' "$lease_out"
  trap '"$(factory_python)" "$PIPELINE_DIR/beanstate.py" release "$BEAN_ID" --owner "$LEASE_OWNER" >/dev/null 2>&1 || true' EXIT
fi

# ---------------------------------------------------------------- run dir --
if [ -n "$RESUME_DIR" ]; then
  RUN_DIR="$RESUME_DIR"
  [ -f "$RUN_DIR/run.json" ] || die "run directory has no run.json: $RUN_DIR"
  bean_recorded="$(jq -r '.bean // empty' "$RUN_DIR/run.json")"
  [ "$bean_recorded" = "$BEAN_ID" ] || die "run.json bean is '$bean_recorded', expected '$BEAN_ID'"

  # Close attempts the previous process left open, before anything tries to
  # start a new one.
  #
  # step.sh refuses a second `start` while one is open, which is right: without
  # it steps.jsonl could carry an `end` with no `start` and telemetry would
  # misattribute the work. But a process that was killed — Ctrl-C, a reboot, or
  # me stopping a run to fix the bug it had just exposed — leaves exactly that
  # shape, and a resume then cannot record the step at all. Seen on bean-002:
  #
  #   pipeline: error: step audit-doc already has an open attempt
  #             (starts=1, ends=0); close it before starting another
  #
  # The run carried on and the step went unrecorded, which is the worst of both:
  # the invariant held and the record lost the step.
  #
  # An attempt open at the moment a run is RESUMED belongs to a process that is
  # gone. ABANDONED says that and nothing more — it is not a FAIL, because
  # nothing judged the work, and `step_is_pass` treats it as not-passed, so the
  # step runs again, which is what a resume is for.
  if [ -s "$RUN_DIR/steps.jsonl" ]; then
    while IFS= read -r _st; do
      [ -n "$_st" ] || continue
      printf 'RESUME %-14s closing an attempt the previous process left open
' "$_st"
      "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$_st" end ABANDONED >/dev/null 2>&1 || true
    done < <(jq -rs '
      [.[] | select(.event == "start" or .event == "end")]
      | group_by(.step)
      | map({step: .[0].step,
             open: (([.[] | select(.event == "start")] | length)
                    - ([.[] | select(.event == "end")] | length))})
      | .[] | select(.open > 0) | .step' "$RUN_DIR/steps.jsonl" 2>/dev/null)
  fi
else
  # A fresh run creates NO run dir before preflight has run: the run dir
  # itself (ai/runs/…) dirties the tree that preflight inspects.
  RUN_DIR=""
fi

# A fresh run creates its run dir on first need (idempotent). In the
# preflight path this happens after the check, so the clean-tree state is
# intact while preflight runs.
ensure_run_dir() {
  [ -n "$RUN_DIR" ] && return 0
  RUN_DIR="$("$PIPELINE_DIR/new-run.sh" "$BEAN_ID")"
  jq -c --arg t "$TIER" '. + {tier: $t}' "$RUN_DIR/run.json" > "$RUN_DIR/run.json.tmp"
  mv "$RUN_DIR/run.json.tmp" "$RUN_DIR/run.json"
  FAILDIR="$RUN_DIR/failed-attempts"
}

FAILDIR=""
if [ -n "$RUN_DIR" ]; then
  [ -f "$RUN_DIR/steps.jsonl" ] || : > "$RUN_DIR/steps.jsonl"
  FAILDIR="$RUN_DIR/failed-attempts"
fi

# ------------------------------------------------------------------ helpers --
is_audit_step() { case "$1" in audit-*) return 0 ;; *) return 1 ;; esac; }

authoring_for_audit() {
  case "$1" in
    audit-spec)    printf 'spec' ;;
    audit-impl)    printf 'build' ;;
    audit-doc)     printf 'doc' ;;
    audit-package) printf 'build' ;;
    *) : ;;
  esac
}

# failed_count — how many recorded failures this step has, which is what stops a
# third attempt.
#
# `failed-attempts/resolved/` is the operator's escape hatch, and it is a
# directory rather than a delete on purpose. A failed attempt caused by something
# outside the model — a killed container, a controller bug since fixed — should
# stop counting against the step without the evidence disappearing. Move the
# records into resolved/ with a note saying why, and the glob below no longer
# sees them because it does not recurse.
#
# Used once already: a doc step with two recorded failures, one a real narration
# failure now fixed in the skill, the other this project's own test suite sending
# SIGTERM to a process group it wrongly believed was its own.
failed_count() {
  local s="$1" n=0 f
  for f in "$FAILDIR/${s}".*; do
    [ -e "$f" ] || continue
    # Advisories live here too, deliberately — they are a record of a verdict the
    # run went past. They are not failed attempts, and counting them would halt a
    # run in advisory mode on exactly the attempts it was told to continue past.
    case "$f" in *".advisory."*) continue ;; esac
    n=$((n+1))
  done
  printf '%s\n' "$n"
}

# record_advisory — the judge said no and the run went on anyway.
#
# This exists so that "advisory" cannot mean "discarded". A run that continued
# past a verdict it did not satisfy has to say so in its own record, in a file
# named like a failure, because that is what it is: the difference is only that a
# person decided in advance to read it afterwards rather than be stopped by it.
# pr.sh reads this directory, so a PR cannot be opened without the advisories
# being visible.
record_advisory() { # <step> <exit-status> [context note...]
  local s="$1" ec="$2"
  shift 2
  ensure_run_dir
  mkdir -p "$FAILDIR"
  local n
  n="$(ls -1 "$FAILDIR/${s}.advisory."* 2>/dev/null | wc -l)"
  {
    printf 'recorded:  %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'step:      %s\n' "$s"
    printf 'exit:      %s\n' "$ec"
    printf 'mode:      advisory — this did NOT stop the run\n'
    for note in "$@"; do printf 'note:      %s\n' "$note"; done
    printf 'why:       the judge was measured as not reproducible on identical input\n'
    printf '           (bench/judge-variance.sh), so its verdict was recorded rather\n'
    printf '           than used as a gate for this run. Every deterministic check\n'
    printf '           remained blocking.\n'
  } > "$FAILDIR/${s}.advisory.$((n+1))"
}

record_failure() { # <step> <exit-status> [context note...]
  # BEAN-127: the record must be real evidence, not a zero-byte stub. It
  # carries what is actually known: when, which step, the exit status, the
  # verdict last recorded in steps.jsonl, and context notes from the caller.
  local s="$1" ec="$2"
  shift 2
  ensure_run_dir
  mkdir -p "$FAILDIR"
  local n v
  n="$(failed_count "$s")"
  v="$(jq -rs --arg x "$s" '[.[] | select(.step == $x and .event == "end")] | last.verdict // "none recorded"' \
    "$RUN_DIR/steps.jsonl" 2>/dev/null || echo 'none recorded')"
  {
    printf 'recorded:  %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'step:      %s\n' "$s"
    printf 'exit:      %s\n' "$ec"
    printf 'verdict:   %s\n' "$v"
    for note in "$@"; do printf 'note:      %s\n' "$note"; done
  } > "$FAILDIR/${s}.$((n+1))"
}

# mark_step_failed <step> <why> — the step ran, and the controller rejected what
# it produced. Amend the last `end` record so the verdict says so.
#
# Without this a resumed run walks straight past it. `doc` is recorded PASS by
# run-step because the model wrote a document and exited cleanly; doc-check then
# rejects it and the run halts — correctly. On resume, `step_is_pass doc` reads
# the PASS, prints "SKIP doc already PASS", and the run continues with the
# document the controller refused. Seen on bean-002 on 2026-09-17: the resume
# skipped a document missing a required section and went on to audit it.
#
# That is the fail-open shape this repository keeps finding, in the one place
# that decides whether a halt means anything after the terminal is closed. A
# halt that a resume forgets is not a halt.
#
# Amends rather than appends: step.sh's invariant is that no `end` exists without
# a matching `start`, and a second end for one attempt is exactly the unpaired
# shape that broke telemetry once already.
mark_step_failed() {
  local s="$1" why="$2" tmp="$RUN_DIR/steps.jsonl.tmp"
  [ -f "$RUN_DIR/steps.jsonl" ] || return 0
  # `-sc`, not `-s`. Without `-c` jq pretty-prints and steps.jsonl stops being
  # JSONL — one object spread over five lines. Every jq reader in this
  # repository survives that, because jq parses a stream of values rather than
  # lines, which is exactly why the first version of this went unnoticed: the
  # test asserted the verdict with `jq -rs` and passed against a corrupted file.
  # A test that checks the value and not the shape cannot see a format break.
  jq -sc --arg s "$s" --arg why "$why" '
    . as $arr
    | ([ to_entries[] | select(.value.step == $s and .value.event == "end") | .key ]) as $idx
    | if ($idx | length) == 0 then $arr
      else $arr | .[ ($idx | last) ] |= (.verdict = "FAIL" | .rejected_by = $why)
      end
    | .[]' "$RUN_DIR/steps.jsonl" > "$tmp" 2>/dev/null     && mv "$tmp" "$RUN_DIR/steps.jsonl"
  rm -f "$tmp"
}

step_is_pass() {
  local s="$1" v
  v="$(jq -rs --arg x "$s" '[.[] | select(.step == $x and .event == "end")] | last.verdict // "missing"' \
    "$RUN_DIR/steps.jsonl" 2>/dev/null || echo missing)"
  [ "$v" = "PASS" ]
}

# ensure_run_branch — create (or check out) the run branch off main; record it
# in run.json. A run resuming keeps the branch run.json already recorded, so a
# second branch is never created for the same bean.
ensure_run_branch() {
  local root cur recorded dirty
  root="$(repo_root)"
  cur="$(git -C "$root" branch --show-current 2>/dev/null || true)"
  recorded=""
  if [ -n "$RUN_DIR" ] && [ -f "$RUN_DIR/run.json" ]; then
    recorded="$(jq -r '.branch // empty' "$RUN_DIR/run.json")"
  fi
  if [ -n "$recorded" ] && [ "$recorded" != "main" ] \
     && git -C "$root" show-ref --verify --quiet "refs/heads/$recorded"; then
    [ "$cur" = "$recorded" ] || git -C "$root" checkout -q "$recorded"
    RUN_BRANCH="$recorded"
    return 0
  fi
  [ "$cur" = "$RUN_BRANCH" ] && return 0
  dirty="$(git -C "$root" status --porcelain)"
  [ -z "$dirty" ] || die "cannot switch to run branch '$RUN_BRANCH': working tree is dirty:
$dirty"
  if git -C "$root" show-ref --verify --quiet "refs/heads/$RUN_BRANCH"; then
    git -C "$root" checkout -q "$RUN_BRANCH"
  else
    # Fresh run: preflight already verified on main, clean tree, main current.
    git -C "$root" branch "$RUN_BRANCH" main
    git -C "$root" checkout -q "$RUN_BRANCH"
  fi
  # Record the run branch (not main) now that the run dir exists (post-preflight).
  if [ -n "$RUN_DIR" ] && [ -f "$RUN_DIR/run.json" ]; then
    jq -c --arg b "$RUN_BRANCH" '.branch = $b' "$RUN_DIR/run.json" > "$RUN_DIR/run.json.tmp"
    mv "$RUN_DIR/run.json.tmp" "$RUN_DIR/run.json"
  fi
}

# assert_off_main — a pipeline that can silently write to main is worse than one
# that stops. Authoring steps (spec, implement, doc, pr) never run on main.
halt_on_main() { # <step> — never returns
  local step="$1"
  local cur ts repo
  preserve_worker_questions "$step" >/dev/null
  repo="$(repo_root)"
  cur="$(git -C "$repo" branch --show-current 2>/dev/null || true)"
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  {
    printf '# QUESTIONS — %s: pipeline halted before `%s`\n\n' "$BEAN_ID" "$step"
    printf -- '- Run directory: `%s`\n' "${RUN_DIR:--}"
    printf -- '- Stopped: %s\n\n' "$ts"
    printf '## What happened\n\n'
    printf 'Authoring step `%s` was about to run while the repo is on `%s`.\n'
    printf 'The run branch for this bean is `%s`. The pipeline never authors\n' "$step" "${cur:--(no branch, detached HEAD)}" "$RUN_BRANCH"
    printf 'on main — that would mean code committed straight to main with no\n'
    printf 'branch and no PR. This is a pipeline defect, not a task problem.\n'
  } > "${RUN_DIR}/QUESTIONS.md"
  if [ -n "$RUN_DIR" ] && [ -f "$RUN_DIR/run.json" ]; then
    jq -c --arg s "$step" --arg t "$ts" --arg g "on-main" \
      '. + {status: "halted", halted_at_step: $s, halted_at: $t, halt_reason: $g}' \
      "$RUN_DIR/run.json" > "$RUN_DIR/run.json.tmp"
    mv "$RUN_DIR/run.json.tmp" "$RUN_DIR/run.json"
  fi
  printf '\nHALT   authoring step `%s` blocked on branch `%s` (run branch is `%s`)\n' "$step" "${cur:--}" "$RUN_BRANCH" >&2
  exit "$HALT_RC"
}

assert_off_main() { # <authoring step>
  local repo cur
  repo="$(repo_root)"
  cur="$(git -C "$repo" branch --show-current 2>/dev/null || true)"
  if [ "$cur" = "main" ] || [ -z "$cur" ]; then
    halt_on_main "$1"
  fi
}

latest_verdict_file() { # <target> → path of the highest attempt-<n> verdict file ("" if none)
  local target="$1" best="" bestn=0 f n
  for f in "$RUN_DIR/verdicts/$target".attempt-*.json; do
    [ -e "$f" ] || continue
    # The judge's own output sits beside the verdict under the same stem:
    # spec.attempt-1.json is the verdict, spec.attempt-1.judgement.json is what
    # the model said. The glob catches both, and the second parses as attempt
    # "1.judgement", which `-gt` refuses with "integer expected" — printed to
    # stderr, in the middle of a step, where it read like noise. Every other
    # place that walks this directory already skips them; this one did not.
    case "$f" in *.judgement.json) continue ;; esac
    n="${f##*attempt-}"; n="${n%.json}"
    case "$n" in ''|*[!0-9]*) continue ;; esac
    if [ "$n" -gt "$bestn" ]; then bestn="$n"; best="$f"; fi
  done
  printf '%s\n' "$best"
}

# --------------------------------------------------------------- step runner --
# Script steps (preflight, checks): the canonical script IS the step; we only
# add the start/end bookkeeping around it.
run_script_step() {
  local step="$1"; shift
  local rc=0
  if [ -n "$RUN_DIR" ]; then
    "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" start
  fi
  "$@" || rc=$?
  # A fresh run's dir is created after the command has run, so preflight
  # inspects an untouched tree.
  if [ -z "$RUN_DIR" ]; then
    ensure_run_dir
    "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" start
  fi
  if [ "$rc" -eq 0 ]; then
    "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end PASS
  else
    "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end FAIL
  fi
  return "$rc"
}

# bean_yaml — the machine-readable bean (bean/2.0.0). The build loop needs its
# `allowed_write_paths` to bound every task, and refuses to run without them; the
# fork's `bean.md` carries prose and a tier row, not paths.
bean_yaml() {
  local pat cand
  pat="$(jq -r '.bean_file_pattern // empty' "$CONFIG_PATH")"
  if [ -n "$pat" ]; then
    cand="$(resolve_repo_path "${pat//BEAN-NNN/$BEAN_ID}")"
    [ -f "$cand" ] && { printf '%s\n' "$cand"; return 0; }
  fi
  for cand in "$BEAN_DIR/bean.yaml" "$BEAN_DIR/$BEAN_ID.yaml" "$BEAN_DIR/../$BEAN_ID.yaml"; do
    [ -f "$cand" ] && { printf '%s\n' "$cand"; return 0; }
  done
  return 1
}

run_step() { # <step> [-- <extra args carried through to the child>]
  local step="$1"; shift
  # Opt-in inference recording (FACTORY_INFERENCE_RECORD=1, lib.sh): one
  # recorder per run, started on the first step that has a run dir to write
  # into, and ended by this process exiting. Off, this line does nothing.
  if [ -n "$RUN_DIR" ]; then inference_record_start "$RUN_DIR" "$BEAN_ID" "$$"; fi
  case "$step" in
    preflight) run_script_step "$step" "$PIPELINE_DIR/preflight.sh" "$BEAN_ID" ;;
    ci)
      # Exit 9 is the remote gates disagreeing with the local ones, which is a
      # finding rather than a failure of the step: ci.sh wrote what failed, which
      # tasks it touches, and a rewind. The step did its job.
      local crc=0
      "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" start
      "$PIPELINE_DIR/ci.sh" "$RUN_DIR" || crc=$?
      if [ "$crc" -eq 0 ] || [ "$crc" -eq 9 ]; then
        "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end PASS
        return 0
      fi
      "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end FAIL
      return "$crc"
      ;;
    sync)
      # Exit 9 is sync doing its job rather than failing at it: the branch was
      # behind, it is not any more, and the step succeeded. What changes is what
      # comes after it, which sync says in rewind.json and the loop acts on.
      local src=0
      "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" start
      "$PIPELINE_DIR/sync.sh" "$RUN_DIR" || src=$?
      if [ "$src" -eq 0 ] || [ "$src" -eq 9 ]; then
        "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end PASS
        return 0
      fi
      "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end FAIL
      return "$src"
      ;;
    audit-*)
      local rc=0 ay
      mkdir -p "$RUN_DIR/verdicts"
      # Record the step, like every other step does.
      #
      # This branch handles its own control flow — judge, then audit-check, then
      # advisory or halt — and in doing so it never called step.sh, so four of a
      # full tier's ten steps left no trace at all in steps.jsonl. The run's own
      # account of itself was missing every audit.
      #
      # It stayed invisible because the thing that checks the step log is
      # package-check.sh, which verifies that each start has a matching end — and
      # an entry that was never written cannot be unpaired. A record with a hole
      # in it passes every consistency check you can run over what it does
      # contain. Found by bench/phase1-audit.sh asking whether each step of the
      # tier ended PASS, which is a different question and the right one.
      "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" start
      # The package rubric is arithmetic on files the controller wrote: matching
      # start/end pairs, a status that agrees with the log, verdict files under
      # names the driver can read. The controller settles those before the judge
      # is asked anything, and the judge is left with the part counting cannot
      # reach — whether the run, taken whole, tells a coherent story.
      if [ "$step" = audit-package ]; then
        local pc=0
        "$PIPELINE_DIR/package-check.sh" "$RUN_DIR" --current-step "$step" || pc=$?
        if [ "$pc" -ne 0 ]; then
          printf '\nPACKAGE CHECK FAILED — the run record contradicts itself. Not asking a judge\n'
          printf 'to have an opinion about a record that is already known to be wrong.\n'
          record_failure "$step" "$pc" "the run record is not internally consistent"
          halt "$step" "$pc"
        fi
      fi
      # FACTORY_SKIP_AUDITS=1: no judge at all (the deterministic package check above
      # still ran). Recorded the way an advisory
      # audit that reached no verdict is, so the PR says nothing audited it.
      if [ "${FACTORY_SKIP_AUDITS:-0}" = 1 ]; then
        printf '\nSKIPPED  %s — FACTORY_SKIP_AUDITS=1, no judge was asked.\n' "$step"
        record_advisory "$step" 0 "SKIPPED by the operator: no judge ran"
        "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end PASS
        return 0
      fi
      # The judge does not run as a pi session. gpt-oss reaches for a
      # `repo_browser` tool namespace that does not exist here, gets nothing, and
      # answers anyway — a fluent audit of a document it never read. judge.sh
      # puts the artifacts in the question instead. See its header.
      #
      # The judge's model through the inference manager first (§09, Phase 4 task
      # 3): the developer out, the judge in and healthy, the load timed. Only for a
      # real run — the suites run uncontained with a stub judge, and loading 64GB
      # for a stub is wrong whether or not a test is watching (run-step.sh says the
      # same of the developer). A judge that cannot be loaded halts the step.
      JUDGE_GATED=0
      if [ "${FACTORY_ENSURE_LOADED:-1}" = 1 ] && [ "${FACTORY_CONTAIN_WORKER:-1}" != 0 ]; then
        # One model at a time across in-flight beans (infergate.py): held from
        # the judge's load until judge.sh returns.
        "$(factory_python)" "$PIPELINE_DIR/infergate.py" acquire --role judge --bean "$BEAN_ID" \
          --owner "$(hostname):$$" && JUDGE_GATED=1
        el_rc=0
        "$PIPELINE_DIR/ensure-loaded.sh" judge --healthcheck \
          --expect-digest "$(jq -r '.conditions.judge.digest // empty' "$RUN_DIR/run.json")" \
          --record "$RUN_DIR/model-loads.jsonl" || el_rc=$?
        if [ "$el_rc" -ge 2 ]; then
          record_failure "$step" "$el_rc" "the judge model could not be loaded healthy (ensure-loaded exit $el_rc)"
          halt "$step" "$el_rc"
        fi
      fi
      inference_tag judge "$step"
      "$PIPELINE_DIR/judge.sh" "$RUN_DIR" --target "${step#audit-}" --bean "$(bean_yaml)" || rc=$?
      [ "$JUDGE_GATED" = 1 ] && "$(factory_python)" "$PIPELINE_DIR/infergate.py" release --owner "$(hostname):$$" || true
      # The judge's own exit code was being captured and then thrown away by an
      # unconditional reset on the next line, so a judge that never answered was
      # handed to audit-check, which reported a missing judgement — a true
      # statement about the wrong thing. 8 is the one worth naming: it means the
      # model spent its whole token budget reasoning and wrote nothing. That is
      # ours to fix, not the authoring step's, and re-running the spec would be
      # spending an attempt on a problem the spec does not have.
      if [ "$rc" -ne 0 ] && [ "$ADVISORY_AUDITS" = 1 ]; then
        printf '\nNO JUDGEMENT  %s (exit %s) — advisory, so the run continues.\n' "$step" "$rc"
        record_advisory "$step" "$rc" "the judge produced no judgement"
        "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end PASS
        return 0
      elif [ "$rc" -eq 8 ]; then
        printf '\nNO ANSWER  %s — the judge ran out of room before writing one.\n' "$step"
        printf '           Raise JUDGE_NUM_PREDICT and resume; the spec is not what failed.\n'
        record_failure "$step" 8 "the judge exhausted its token budget before answering"
        "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end FAIL
        halt "$step" 8
      elif [ "$rc" -ne 0 ]; then
        printf '\nNO JUDGEMENT  %s — the judge did not produce one (exit %s).\n' "$step" "$rc"
        say_advisory_exists
        record_failure "$step" "$rc" "the judge produced no judgement"
        "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end FAIL
        halt "$step" "$rc"
      fi
      # The judge wrote a judgement; the controller turns it into a verdict,
      # stamping the SHAs, digests, tier and versions it must not have invented.
      ay="$(bean_yaml)" || die "no bean YAML for $BEAN_ID; a verdict cannot be stamped without it"
      rc=0
      "$PIPELINE_DIR/audit-check.sh" "$RUN_DIR" --target "${step#audit-}" --bean "$ay" || rc=$?
      # 7 means the judge abstained. There is nothing for the authoring step to
      # act on — "the judge was unsure" is not a finding — so the run stops for a
      # person instead of spending an attempt.
      if [ "$rc" -eq 7 ] && [ "$ADVISORY_AUDITS" != 1 ]; then
        printf '\nABSTAINED  %s — the judge could not form a judgement. A human decides.\n' "$step"
        say_advisory_exists
        record_failure "$step" 7 "the judge abstained; routed to a human rather than retried"
        "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end FAIL
        halt "$step" 7
      fi
      if [ "$rc" -ne 0 ] && [ "$ADVISORY_AUDITS" = 1 ]; then
        printf '\nADVISORY  %s verdict: %s — recorded, not blocking.\n' "$step" \
          "$(jq -r '.verdict // "none"' "$(ls -1t "$RUN_DIR/verdicts/${step#audit-}".attempt-*.json 2>/dev/null | grep -v judgement | head -1)" 2>/dev/null || echo unknown)"
        record_advisory "$step" "$rc" "the judge did not accept; advisory mode, so the run continued"
        "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end PASS
        return 0
      fi
      if [ "$rc" -eq 0 ]; then
        "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end PASS
      else
        "$PIPELINE_DIR/step.sh" "$RUN_DIR" "$step" end FAIL
      fi
      return "$rc" ;;
    doc)
      local rc=0
      # The document is written FROM the diff, so put the diff where the skill
      # can read it. A model asked to describe a change it has to remember will
      # describe the change it expected.
      local mb
      mb="$(git -C "$(repo_root)" merge-base main HEAD 2>/dev/null || echo main)"
      git -C "$(repo_root)" diff "$mb"...HEAD > "$RUN_DIR/diff.txt" 2>/dev/null || true
      # What the document looked like before this attempt. A resumed run arrives
      # with an earlier attempt's file already on disk, and "does the file exist"
      # then answers yes no matter what this session did — which is how a third
      # doc attempt that wrote nothing was recorded as a failure *after* the
      # work, halted the run, and cost an evening.
      local doc_before="-"
      [ -s "$RUN_DIR/impl-detail.md" ] && doc_before="$(sha256sum "$RUN_DIR/impl-detail.md" | cut -d' ' -f1)"
      "$PIPELINE_DIR/run-step.sh" "$RUN_DIR" "$step" "$@" || rc=$?
      local doc_after="-"
      [ -s "$RUN_DIR/impl-detail.md" ] && doc_after="$(sha256sum "$RUN_DIR/impl-detail.md" | cut -d' ' -f1)"

      # A step that wrote nothing gets one retry, with that as the feedback.
      #
      # Two real doc sessions ended with the model saying it was about to write
      # the document — "From now on, I'll create the documentation", "I'm
      # currently writing the documentation" — and closing without writing it.
      # Thirty-odd minutes each, and the run halted for a human whose entire job
      # would have been to say "you did not write the file".
      #
      # That is not a judgement call, but "the file is there" is the wrong way to
      # ask it. A third attempt, on a resumed run, wrote nothing while an earlier
      # attempt's document sat on disk — so the check said the output was present,
      # no retry was offered, and the run halted for a human. The question is
      # whether THIS session wrote it, which is a hash comparison.
      #
      # "You produced nothing" is the most actionable feedback in the line. Once,
      # and only once: a second empty session means something is wrong that saying
      # it again will not fix.
      if [ "$doc_after" = "$doc_before" ] && [ "${DOC_RETRIED:-0}" != 1 ]; then
        DOC_RETRIED=1
        if [ "$doc_after" = "-" ]; then
          printf '\nRETRY  doc produced no document → asking again, with that as the finding\n'
        else
          printf '\nRETRY  doc left the previous attempt'"'"'s document untouched → asking again\n'
        fi
        if [ "$doc_after" = "-" ]; then
          cat > "$RUN_DIR/doc-findings.md" <<'FINDINGS'
# You did not write the document

The session ended with no `impl-detail.md` on disk. If your last message described
the document you were about to write, that is the failure: describing it is not
writing it.

Write the file first, with the write tool, before saying anything about it. Then
say what you did.
FINDINGS
        else
          cat > "$RUN_DIR/doc-findings.md" <<'FINDINGS'
# You did not write the document

`impl-detail.md` is on disk, but it is byte-for-byte what an earlier attempt
left there. Your session changed nothing. If your last message described the
document you were about to write, that is the failure: describing it is not
writing it, and a file someone else wrote is not your output.

Write the file first, with the write tool, before saying anything about it.
Overwrite it whole rather than editing around what is already there — the diff it
has to describe has changed since that version was written.
FINDINGS
        fi
        rc=0
        # `--` before the findings path: run-step treats what follows as EXTRA and
        # appends it to the prompt. Without it the argument is parsed as a flag,
        # silently ignored, and the retry asks the identical question again.
        "$PIPELINE_DIR/run-step.sh" "$RUN_DIR" "$step" -- "$RUN_DIR/doc-findings.md" || rc=$?
      fi

      [ "$rc" -eq 0 ] || return "$rc"
      local dc_out="$RUN_DIR/doc-check.txt"
      "$PIPELINE_DIR/doc-check.sh" "$RUN_DIR" 2>&1 | tee "$dc_out"
      rc="${PIPESTATUS[0]}"
      [ "$rc" -eq 0 ] && return 0

      # Hand the findings back and try once, exactly as the spec branch does.
      #
      # doc-check has the same property spec-check has: its complaints are more
      # actionable than any judge has managed. bean-002 halted on "deviations
      # from the spec — section missing" and "changed files the walkthrough never
      # covers: src/seating_planner/domain/__init__.py tests/domain/test_group.py".
      # A person reading that halt would have had one job — retyping those two
      # lines into a prompt. That is a transcription, not a decision, and the
      # machinery to avoid it was already here: doc-findings.md and the `--`
      # EXTRA argument, used for the "you did not write the document" retry a few
      # lines up. Only this failure, the far more common one, did not use it.
      #
      # Once, and only once. A second failure against findings this specific
      # means the model cannot act on them, which is a real question for a person.
      # The guard is on re-ENTRY to this branch, not on the inline retry below,
      # because a resumed run reaches here again with the variable unset.
      if [ "${DOC_CHECK_RETRIED:-0}" = 1 ]; then
        printf '\nDOC CHECK failed again. Not retrying further.\n' >&2
        mark_step_failed doc "doc-check"
        return "$rc"
      fi
      DOC_CHECK_RETRIED=1
      {
        printf '# The controller checked your document and it did not pass\n\n'
        printf 'These are not opinions. Each line is a check the controller ran against\n'
        printf 'what you wrote and the diff it describes. Fix every one, then finish.\n\n'
        printf 'Overwrite `impl-detail.md` whole rather than editing around what is there.\n\n'
        printf '```\n'
        cat "$dc_out"
        printf '```\n'
      } > "$RUN_DIR/doc-findings.md"
      printf '\nRETRY  doc-check FAIL → re-entering `doc` with the findings, then re-checking\n'
      rc=0
      "$PIPELINE_DIR/run-step.sh" "$RUN_DIR" "$step" -- "$RUN_DIR/doc-findings.md" || rc=$?
      [ "$rc" -eq 0 ] || return "$rc"
      "$PIPELINE_DIR/doc-check.sh" "$RUN_DIR" 2>&1 | tee "$dc_out"
      rc="${PIPESTATUS[0]}"
      # Said here, where the second failure actually happens. The guard above
      # only fires on a THIRD entry, which a single run never reaches — so the
      # message that explains the halt has to be on this path or it is
      # unreachable, which is what the first version of it was.
      if [ "$rc" -ne 0 ]; then
        printf '\nDOC CHECK failed again after re-entry with the findings.\n       Not retrying further: a model that cannot act on complaints this specific\n       is a question for a person, not for a third attempt.\n' >&2
        mark_step_failed doc "doc-check"
      fi
      return "$rc" ;;
    spec)
      local rc=0 sy
      if [ $# -gt 0 ]; then
        "$PIPELINE_DIR/run-step.sh" "$RUN_DIR" "$step" "$@" || rc=$?
      else
        "$PIPELINE_DIR/run-step.sh" "$RUN_DIR" "$step" || rc=$?
      fi
      [ "$rc" -eq 0 ] || return "$rc"
      # A session that wrote QUESTIONS.md and no spec has stopped, as the skill
      # tells it to when the bean contradicts the code. That is a question for the
      # owner, not a thin spec: handing it to spec-check turned "no spec.md" into
      # findings, and the retry below told the model "do not argue with them".
      # bean-012 stopped again twelve minutes later; bean-006 planned around the
      # conflict and spent a build and a gate finding it a second time. halt()
      # keeps the model's file under questions-from-worker/.
      if [ ! -e "$RUN_DIR/spec.md" ] && [ -s "$RUN_DIR/QUESTIONS.md" ] \
         && ! head -1 "$RUN_DIR/QUESTIONS.md" | grep -q 'pipeline halted'; then
        printf '\nSTOPPED  the spec session stopped with questions and wrote no spec — not retried\n'
        # One failure record, written by handle_other_failure: two would hit the
        # retry cap, and the --resume after the owner answers would refuse to run.
        mark_step_failed spec "worker-stopped"
        return 1
      fi
      # The controller half: sections, schema, claimed criteria, paths, budget,
      # and the rendering. A judge should spend its attention on whether the plan
      # is right, not on whether it is a plan.
      sy="$(bean_yaml)" || die "no bean YAML for $BEAN_ID; the spec cannot be checked against the bean"
      local sc_out="$RUN_DIR/spec-check.txt"
      "$PIPELINE_DIR/spec-check.sh" "$RUN_DIR" --bean "$sy" 2>&1 | tee "$sc_out"
      rc="${PIPESTATUS[0]}"
      [ "$rc" -eq 0 ] && return 0

      # Hand the findings back and try once, the way a failed audit does.
      #
      # An audit that says revise re-enters the authoring step with its findings.
      # spec-check, which produces far more actionable complaints than any judge
      # has managed, halted the run instead — so the single most common spec
      # defect needed a human to read "proposed change: only 77 characters — too
      # thin to be worth a reader's time (min 80)" and tell the model to write
      # more. That is not a decision. It is a transcription.
      #
      # Once, and only once: a second failure means the model cannot act on
      # findings this specific, which is a real question for a person and not
      # something to spend more attempts on.
      if [ "${SPEC_CHECK_RETRIED:-0}" = 1 ]; then
        printf '\nSPEC CHECK failed again after re-entry. Not retrying further.\n' >&2
        mark_step_failed spec "spec-check"
        return "$rc"
      fi
      SPEC_CHECK_RETRIED=1
      {
        printf '# The controller checked your spec and it did not pass\n\n'
        printf 'These are not opinions. Each line is a check the controller ran, and the\n'
        printf 'run cannot continue until every FAIL is fixed. Rewrite `spec.md` and\n'
        printf '`tasks.yaml` to satisfy them; do not argue with them and do not work around\n'
        printf 'them by removing what they complain about.\n\n```\n'
        cat "$sc_out"
        printf '```\n'
      } > "$RUN_DIR/spec-check-findings.md"

      printf '\nRETRY  spec-check FAIL → re-entering `spec` with the findings, then re-checking\n'
      rc=0
      run_step spec -- "$RUN_DIR/spec-check-findings.md" || rc=$?
      if [ "$rc" -ne 0 ]; then
        record_failure spec "$rc" "re-entered spec step after a failed spec-check exited non-zero"
        return "$rc"
      fi
      return 0 ;;
    pr)
      local py
      py="$(bean_yaml)" || die "no bean YAML for $BEAN_ID; a pull request names the bean it came from"
      run_script_step "$step" "$PIPELINE_DIR/pr.sh" "$RUN_DIR" --bean "$py" ;;
    gate)
      local gy
      gy="$(bean_yaml)" || die "no bean YAML for $BEAN_ID; the gate cannot contain a diff without the bean's allowed_write_paths"
      run_script_step "$step" "$PIPELINE_DIR/gate.sh" "$RUN_DIR" --bean "$gy" ;;
    build)
      local by
      by="$(bean_yaml)" || die "no bean YAML for $BEAN_ID (looked for bean_file_pattern in config, then $BEAN_DIR/bean.yaml). The build loop bounds every task by the bean's allowed_write_paths and will not run without them."
      run_script_step "$step" "$PIPELINE_DIR/build-loop.sh" "$RUN_DIR" --bean "$by" ;;
    *)
      local rc=0
      if [ $# -gt 0 ]; then
        "$PIPELINE_DIR/run-step.sh" "$RUN_DIR" "$step" "$@" || rc=$?
      else
        "$PIPELINE_DIR/run-step.sh" "$RUN_DIR" "$step" || rc=$?
      fi
      return "$rc"
      ;;
  esac
}

# ------------------------------------------------------------------- halt --
# preserve_worker_questions <step> — never overwrite what the model wrote.
#
# The skills tell a worker that when the bean conflicts with the code, it should
# stop and write QUESTIONS.md rather than invent a workaround. On the first real
# run a 27B did exactly that, and correctly: it found that an acceptance
# criterion could not pass in the gate container. Then halt() wrote its own
# QUESTIONS.md over the top, and the single most valuable thing the run produced
# — the model's reasoning, addressed to a human — was gone.
#
# A controller that destroys the evidence it asked for is worse than one that
# never asked.
preserve_worker_questions() {
  local step="$1" existing="$RUN_DIR/QUESTIONS.md" kept
  [ -f "$existing" ] || { printf ''; return 0; }
  # Our own halt output is recognisable; leave it to be replaced.
  if head -1 "$existing" | grep -q 'pipeline halted'; then printf ''; return 0; fi
  mkdir -p "$RUN_DIR/questions-from-worker"
  kept="questions-from-worker/${step}-$(date -u +%Y%m%dT%H%M%SZ).md"
  mv "$existing" "$RUN_DIR/$kept"
  printf '%s' "$kept"
}

halt() { # <step> [exit-status] — write QUESTIONS.md, mark the run, stop. Never returns.
  local step="$1" ec="${2:-?}"
  local worker_questions
  worker_questions="$(preserve_worker_questions "$step")"
  local n target f att v summary authoring ts
  n="$(failed_count "$step")"
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  {
    printf '# QUESTIONS — %s: pipeline halted at `%s`\n\n' "$BEAN_ID" "$step"
    printf -- '- Run directory: `%s`\n' "$RUN_DIR"
    printf -- '- Tier: %s\n' "$TIER"
    printf -- '- Stopped: %s\n' "$ts"
    if [ -n "$worker_questions" ]; then
      printf '\n> **The model stopped and wrote its own questions first: `%s`.**\n' "$worker_questions"
      printf '> Read that before anything below it. It is the account of someone who had the\n'
      printf '> bean and the code in front of it; this file is only what the controller could\n'
      printf '> see from outside.\n'
    fi
    if is_audit_step "$step"; then
      target="${step#audit-}"
      printf '\n## Failed audit attempts on `%s` (%s recorded)\n\n' "$step" "$n"
      local listing
      listing="$(ls "$RUN_DIR/verdicts/$target".attempt-*.json 2>/dev/null | sort -t'-' -k3 -n || true)"
      if [ -n "$listing" ]; then
        while IFS= read -r f; do
          [ -e "$f" ] || continue
          att="${f##*attempt-}"; att="${att%.json}"
          v="$(jq -r '.verdict // "?"' "$f" 2>/dev/null || echo '?')"
          summary="$(jq -r '[(.findings // [])[] | select(.severity=="blocker" or .severity=="major")] | map("\(.severity): \(.summary)") | join("; ")' "$f" 2>/dev/null || true)"
          printf -- '- attempt %s: `%s` — %s\n' "$att" "$v" "${summary:-no blocker/major findings recorded}"
          printf '  - verdict file: `%s`\n' "$f"
        done <<< "$listing"
      else
        printf -- '- no `%s` verdict file (expected name: `%s/verdicts/%s.attempt-*.json`)\n' "$target" "$RUN_DIR" "$target"
        others="$(ls "$RUN_DIR/verdicts/" 2>/dev/null || true)"
        others="${others//$'\n'/ }"
        [ -z "$others" ] || printf '  - verdicts/ does contain: %s — not counted, wrong target name in the file name\n' "$others"
      fi
      authoring="$(authoring_for_audit "$step")"
      printf '\n## Question for a human\n\n'
      if [ "$n" -ge 2 ]; then
        printf '%s failed on %s recorded attempt(s). I re-entered `%s` with the findings and re-ran the audit, and it failed again. What should %s be doing differently, and which of the findings above must drive the fix?\n' \
          "$step" "$n" "${authoring:-the authoring step}" "${authoring:-the authoring step}"
      else
        printf '%s failed on its single recorded attempt with no usable (correctly named) verdict file, so there were no findings to pass to a retry. Where is the verdict from that attempt, and what should %s be doing differently?\n' \
          "$step" "${authoring:-the authoring step}"
      fi
    else
      printf '\n## What happened\n\n'
      printf -- '- Step `%s` exited with status %s (non-zero).\n' "$step" "$ec"
      local rv
      rv="$(jq -rs --arg x "$step" '[.[] | select(.step == $x and .event == "end")] | last.verdict // "none"' "$RUN_DIR/steps.jsonl" 2>/dev/null || echo '?')"
      printf -- '- Last recorded verdict for `%s` in steps.jsonl: `%s`\n' "$step" "$rv"
      if [ -f "$RUN_DIR/gate.json" ] && [ "$(jq -r '.overall // ""' "$RUN_DIR/gate.json" 2>/dev/null)" = "fail" ]; then
        printf '\n- The gate failed. What it found, in `%s/gate.json`:\n' "$RUN_DIR"
        # The summary lives in gate-summary.sh, not here. Embedded, it could only be
        # tested by driving a whole run to a failing gate — so it was not tested,
        # and it was wrong: it knew about containment, gates, criteria and
        # invariants, and nothing about the two checks added after it was written.
        # A run halted by a hidden-test failure said "the gate failed" and then
        # listed nothing.
        "$PIPELINE_DIR/gate-summary.sh" "$RUN_DIR/gate.json" 2>/dev/null
      fi
      local blocked
      blocked="$(ls -1 "$RUN_DIR"/build/*/BLOCKED.md 2>/dev/null | head -1 || true)"
      if [ -n "$blocked" ]; then
        printf '\n- A task exhausted its attempts. Its evidence — every attempt, the '
        printf 'containment result and the last failure in full — is in `%s`.\n' "$blocked"
      fi
      # What the controller's own check said, when there is one.
      #
      # bean-002 halted at `doc` and this file told a person "the failure carries
      # no findings a retry could address" while doc-check.txt sat beside it
      # naming two — a missing section and two changed files the walkthrough
      # never covers. The sentence was written for the steps that genuinely have
      # nothing to hand back; `spec` and `doc` are not those steps, and saying it
      # about them sends a reader away from the answer.
      local checkfile="" checkname=""
      case "$step" in
        doc)  checkfile="$RUN_DIR/doc-check.txt";  checkname="doc-check" ;;
        spec) checkfile="$RUN_DIR/spec-check.txt"; checkname="spec-check" ;;
      esac
      if [ -n "$checkfile" ] && [ -s "$checkfile" ]; then
        printf '\n- The controller checked what `%s` produced, and `%s` said:\n\n```\n' "$step" "$checkname"
        grep -E '^\s*(FAIL|ok|note)' "$checkfile" 2>/dev/null | head -40
        printf '```\n'
        printf '\nThe step was re-entered once with exactly these lines and they were not\nfixed. Full output: `%s`.\n' "$checkfile"
      fi
      printf '\n## Question for a human\n\n'
      if [ -n "$worker_questions" ]; then
        # The step wrote its own account and it is quoted at the top of this
        # file. Saying "the failure carries no findings a retry could address"
        # under it is the flat opposite of what is sitting three lines above —
        # which is what `ci` got: a full page on why the remote run never opened
        # the tree, and then a sentence saying there was nothing to go on.
        printf '`%s` stopped and said why, in `%s`. That account is the findings. What it asks for is a decision, not a retry: read it, and say whether the thing it names should be fixed or the run should continue without it.\n' \
          "$step" "$worker_questions"
      elif [ -n "$checkfile" ] && [ -s "$checkfile" ]; then
        printf '`%s` failed its controller check twice — once on its own, once with the findings above in its prompt. The findings are specific and were handed back verbatim, so this is not a transcription job: either they are wrong about what the bean needs, or the model cannot act on them. Which?\n' "$step"
      else
        printf 'I do not retry `%s` blindly: the failure carries no findings a retry could address. What precondition or fix does `%s` need before this run can continue?\n' "$step" "$step"
      fi
    fi
  } > "$RUN_DIR/QUESTIONS.md"

  jq -c --arg s "$step" --arg t "$ts" '. + {status: "halted", halted_at_step: $s, halted_at: $t}' \
    "$RUN_DIR/run.json" > "$RUN_DIR/run.json.tmp"
  mv "$RUN_DIR/run.json.tmp" "$RUN_DIR/run.json"

  printf '\nHALT  %s after %s failed attempt(s) — see %s/QUESTIONS.md\n' "$step" "$n" "$RUN_DIR"
  # A halted bean is blocked until a person clears it (`factory clear <bean>`).
  [ "${FACTORY_STATE:-1}" = 1 ] && "$(factory_python)" "$PIPELINE_DIR/beanstate.py" block "$BEAN_ID" \
    --key "$(jq -r '.run_id // "run"' "$RUN_DIR/run.json"):halt:$step:$ts" \
    --why "halted at $step: see $RUN_DIR/QUESTIONS.md" >/dev/null 2>&1 || true
  exit "$HALT_RC"
}

# ------------------------------------------------------------- kill switch --
# §09's three verbs, read at every step boundary from the control file the
# `factory` CLI writes ($FACTORY_STATE_DIR/control). A boundary is the only place
# a run can stop and still be resumed from its own record, which is why pause and
# drain wait for one; stop-now does not wait, and is the CLI signalling the
# process group (see `factory stop-now`).
#
#   pause     hold here, lease kept, until `factory resume` clears the file
#   drain     stop here: run.json says drained and which step is next, the lease
#             is released, exit 75, and `--resume` carries on from this step
#   stop-now  if the signal has not already ended the run, stop as drain does
DRAIN_RC=75
control_verb() {
  local f="${FACTORY_STATE_DIR:-}/control"
  [ -n "${FACTORY_STATE_DIR:-}" ] && [ -f "$f" ] || { printf ''; return 0; }
  jq -r '.verb // ""' "$f" 2>/dev/null || printf ''
}
honour_control() { # <next step>
  local next="$1" v
  v="$(control_verb)"
  if [ "$v" = pause ]; then
    printf 'PAUSED before %s (factory pause). Waiting; factory resume to continue.\n' "$next"
    while [ "$(control_verb)" = pause ]; do sleep "${FACTORY_PAUSE_POLL:-5}"; done
    v="$(control_verb)"
    [ -z "$v" ] && printf 'RESUMED at %s\n' "$next"
  fi
  if [ "$v" = drain ] || [ "$v" = stop-now ]; then
    if [ -n "${RUN_DIR:-}" ] && [ -f "$RUN_DIR/run.json" ]; then
      jq -c --arg s "$next" --arg v "$v" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '. + {status:"drained", drained_by:$v, drained_before_step:$s, drained_at:$t}' \
        "$RUN_DIR/run.json" > "$RUN_DIR/run.json.tmp" && mv "$RUN_DIR/run.json.tmp" "$RUN_DIR/run.json"
    fi
    printf 'DRAINED before %s (factory %s). Resume with: factory run %s --resume %s\n' \
      "$next" "$v" "$BEAN_ID" "${RUN_DIR:-<no run dir yet>}"
    exit "$DRAIN_RC"
  fi
}

# ----------------------------------------------------------------- failures --
handle_other_failure() { # a non-audit step failed: no findings, no blind retry
  local step="$1" rc="${2:-1}"
  record_failure "$step" "$rc" "a non-audit step failure carries no findings a retry could address"
  halt "$step" "$rc"
}

# say_advisory_exists — printed whenever an audit halts a run in blocking mode.
#
# `FACTORY_ADVISORY_AUDITS` defaults to 0, and that is deliberate: a default that
# quietly weakens a gate is the fail-open shape this project keeps finding. But
# "the judge did not produce a judgement" is, on today's measurement, the normal
# outcome rather than an exception — twelve audits of a real run at the best known
# configuration produced zero stampable verdicts, measured again on 2026-09-17
# and still zero — so an operator who hits this halt is not looking at something
# unusual and should not have to read RESUME.md to find that out.
#
# The strict thing stays the default. What changes is that the halt says the
# choice exists and what it costs.
say_advisory_exists() {
  printf '\n  This may not be a defect in the artifact. Measured 2026-09-17: twelve audits\n'
  printf '  of a real run at the best known configuration produced zero verdicts the\n'
  printf '  controller would stamp. Five of the twelve quoted text that is on disk\n'
  printf '  nowhere; four backed a criterion with no quote long enough to check. See\n'
  printf '  the audit section of RESUME.md, and `factory reaudit <run-dir>` to measure\n'
  printf '  it here.\n'
  printf '  To record audits and keep going instead of halting:\n'
  printf '      FACTORY_ADVISORY_AUDITS=1  (or --advisory-audits)\n'
  printf '  They are recorded either way; advisory means they do not block.\n'
}

handle_audit_failure() { # audit FAIL: route back to the authoring step with findings
  local step="$1" n target vf authoring rc
  record_failure "$step" 1 "audit verdict FAIL for this attempt"
  n="$(failed_count "$step")"
  if [ "$n" -ge 2 ]; then
    halt "$step"
  fi
  target="${step#audit-}"
  vf="$(latest_verdict_file "$target")"
  authoring="$(authoring_for_audit "$step")"
  if [ -z "$vf" ] || [ -z "$authoring" ]; then
    printf 'HALT  %s failed with no usable verdict file (got: %s) — not retrying blind\n' \
      "$step" "${vf:-<none>}" >&2
    halt "$step"
  fi
  printf '\nRETRY  %s FAIL (attempt %s) → re-entering `%s` with findings, then re-auditing\n' \
    "$step" "$n" "$authoring"
  rc=0
  # The findings, not the verdict file. After audit-check the verdict carries
  # base_sha, model_digest, policy_version and the artifact hashes — provenance
  # the worker cannot act on and should not be reasoning about. audit-findings.sh
  # renders the part it can use.
  local wf
  wf="$("$PIPELINE_DIR/audit-findings.sh" "$vf" "$target" "$RUN_DIR/audit-findings-$target.md")" \
    || { printf 'HALT  %s: could not render findings from %s\n' "$step" "$vf" >&2; halt "$step"; }
  run_step "$authoring" -- "$wf" || rc=$?
  if [ "$rc" -ne 0 ]; then
    record_failure "$authoring" "$rc" "re-entered authoring step exited non-zero"
    halt "$authoring" "$rc"
  fi
  rc=0
  run_step "$step" || rc=$?
  if [ "$rc" -ne 0 ]; then
    record_failure "$step" 1 "re-audit after re-entry still failed"
    halt "$step" 1
  fi
  printf 'PASS   re-audit of %s passed after re-entry\n' "$step"
}

# apply_rewind — sync rebased the branch, so some steps that passed are about a
# commit that no longer exists. Go back to the step it names and run the ones it
# names again, skipping the rest: the spec audit judged the plan and the plan did
# not change, and the document describes the same implementation.
#
# Returns 1 if the rewind cannot be applied, which halts rather than continuing
# forward past results known to be stale.
declare -A FORCE_STEP=()
apply_rewind() { # sets REWIND_INDEX
  local rj="$RUN_DIR/rewind.json" to reason s idx=-1 n=0
  to="$(jq -r '.to' "$rj" 2>/dev/null || true)"
  reason="$(jq -r '.reason // "no reason recorded"' "$rj" 2>/dev/null || true)"
  for s in "${STEPS[@]}"; do
    [ "$s" = "$to" ] && { idx="$n"; break; }
    n=$((n + 1))
  done
  if [ "$idx" -lt 0 ]; then
    printf 'HALT   rewind names step %s, which is not in the %s tier: %s\n' \
      "${to:-<none>}" "$TIER" "${STEPS[*]}"
    return 1
  fi
  while IFS= read -r s; do
    [ -n "$s" ] && FORCE_STEP["$s"]=1
  done < <(jq -r '.force[]?' "$rj" 2>/dev/null || true)
  printf '\nREWIND to %s — %s\n' "$to" "$reason"
  printf '       running again: %s\n\n' "${!FORCE_STEP[*]}"
  rm -f "$rj"
  REWIND_INDEX="$idx"
  return 0
}

# ------------------------------------------------------------------- loop --
# An index, not a `for`, because sync can send the line backwards: a rebase makes
# a new candidate, and a gate result about the old one is not a gate result about
# this one.
STEP_I=0
while [ "$STEP_I" -lt "${#STEPS[@]}" ]; do
  if [ -n "$RUN_DIR" ] && [ -f "$RUN_DIR/rewind.json" ]; then
    REWIND_INDEX=""
    if apply_rewind; then
      STEP_I="$REWIND_INDEX"
      continue
    fi
    halt "${STEPS[$STEP_I]}" 1
  fi
  STEP="${STEPS[$STEP_I]}"
  honour_control "$STEP"
  # Preflight runs on main (it verifies that). Every step after it — including
  # audits and the run dir's gates — runs on the bean's branch, and the on-main
  # guard is the belt to ensure_run_branch's braces.
  if [ "$STEP" != "preflight" ]; then
    if [ "${PIPELINE_SKIP_BRANCH_CREATION:-0}" = "1" ]; then
      : # test seam only — exercises the on-main guard (see tests/test-orchestrator.sh)
    else
      ensure_run_branch
    fi
    case "$STEP" in
      spec|build|implement|doc|pr) assert_off_main "$STEP" ;;  # pr is controller work, but still never from main
    esac
  fi
  # The question this run halted on is answered by re-running the step it names.
  #
  # `pr` refuses while a QUESTIONS.md sits at the run root — "something asked for
  # a human and never got one" — and it is the second-to-last step, so a run that
  # halts anywhere and recovers could not open a pull request at all. bean-002
  # halted at `doc`, passed `doc` on the retry an hour later, and had its pull
  # request refused over that answered question.
  #
  # Clearing it AFTER the step passes does not work, and the deadlock says why:
  # when `pr` itself is what halted, the file blocking `pr` is the one `pr`
  # wrote, and `pr` can never pass to clear it. That version shipped and
  # bean-002 halted at `pr` twice under it.
  #
  # So it is archived when the run REACHES the step it is about. Resuming a run
  # at a step is the operator answering the question about that step: they read
  # the halt and chose to continue. A question about any OTHER step still blocks,
  # which is the property worth keeping — run.json records which step it names.
  if [ -n "$RUN_DIR" ] && [ -f "$RUN_DIR/QUESTIONS.md" ] \
     && [ "$(jq -r '.halted_at_step // ""' "$RUN_DIR/run.json" 2>/dev/null)" = "$STEP" ]; then
    mkdir -p "$RUN_DIR/resolved-questions"
    mv "$RUN_DIR/QUESTIONS.md" \
       "$RUN_DIR/resolved-questions/QUESTIONS.md.$(date -u +%Y%m%dT%H%M%SZ)"
    jq -c 'del(.halted_at_step, .halted_at, .halt_reason) | .status = "running"' \
      "$RUN_DIR/run.json" > "$RUN_DIR/run.json.tmp" && mv "$RUN_DIR/run.json.tmp" "$RUN_DIR/run.json"
    printf 'RESOLVED %-12s the run is back at the step its open question named\n' "$STEP"
  fi
  # sync is never skipped. It asks a question about the world outside the run —
  # has the base moved? — and the answer it gave an hour ago is not evidence
  # about now.
  if [ "$STEP" != sync ] && [ "$STEP" != ci ] && [ -z "${FORCE_STEP[$STEP]:-}" ] && step_is_pass "$STEP"; then
    printf 'SKIP   %-14s already PASS\n' "$STEP"
  else
    existing="$(failed_count "$STEP")"
    if [ "$existing" -ge 2 ]; then
      # Say what a person can do about it. The count is per RUN and nothing in
      # the line clears it, so a step whose failures were caused by a controller
      # bug stays unreachable on every resume after the bug is fixed — which is
      # where bean-002 sat, twice refused over a question the controller had
      # itself answered, and then unable to try again once that was fixed.
      #
      # The records are the evidence and are not deleted: `failed-attempts/
      # resolved/` already exists for exactly this, and the advisory records use
      # it. Moving one is a decision a person makes and leaves visible.
      printf 'HALT   %s already has %s failed attempts — not starting a third\n' "$STEP" "$existing"
      printf '       They are in %s/failed-attempts/. If a fix has made one of them\n' "$RUN_DIR"
      printf '       obsolete — a controller defect rather than the step failing at its job —\n'
      printf '       move it into failed-attempts/resolved/ and resume. Deleting it loses the\n'
      printf '       evidence; moving it says a person looked.\n'
      halt "$STEP"
    fi
    rc=0
    run_step "$STEP" || rc=$?
    if [ "$rc" -ne 0 ]; then
      if is_audit_step "$STEP"; then
        handle_audit_failure "$STEP"
      else
        handle_other_failure "$STEP" "$rc"
      fi
    fi
  fi
  unset "FORCE_STEP[$STEP]"
  if [ -n "$STOP_AFTER" ] && [ "$STEP" = "$STOP_AFTER" ]; then
    break
  fi
  STEP_I=$((STEP_I + 1))
done

# ------------------------------------------------------------------ finish --
finish() { # <stopped-after step or empty>
  local stopped="${1:-}" ts qname
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  # A successful finish clears the halt: QUESTIONS.md moves out of the way so
  # the history survives, and the run.json status stops saying 'halted'.
  #
  # Unless the step it was about was never reached. `--stop-after` ends a run
  # early and this would archive a question about a step further down the tier —
  # answering, on a technicality, a question nobody has looked at. The step-level
  # resolution in the loop above is the one that does the work; this is the case
  # where the tier ran out before the question's step came round.
  local hstep
  hstep="$(jq -r '.halted_at_step // ""' "$RUN_DIR/run.json" 2>/dev/null || true)"
  if [ -n "$hstep" ] && ! step_is_pass "$hstep"; then
    printf '\nNOTE   %s is still open — it asks about `%s`, which this run did not pass.\n' \
      "QUESTIONS.md" "$hstep"
  elif [ -f "$RUN_DIR/QUESTIONS.md" ]; then
    mkdir -p "$RUN_DIR/resolved-questions"
    qname="QUESTIONS.md.$(date -u +%Y%m%dT%H%M%SZ)"
    mv "$RUN_DIR/QUESTIONS.md" "$RUN_DIR/resolved-questions/$qname"
  fi
  if [ -n "$stopped" ]; then
    jq -c --arg s "$stopped" --arg t "$ts" \
      '. + {status: "completed", stopped_after: $s, finished_at: $t} | del(.halted_at_step, .halted_at, .halt_reason)' \
      "$RUN_DIR/run.json" > "$RUN_DIR/run.json.tmp"
  else
    # A resumed run drops a `stopped_after` stamped by an earlier stop.
    jq -c --arg t "$ts" \
      '. + {status: "completed", finished_at: $t} | del(.stopped_after, .halted_at_step, .halted_at, .halt_reason)' \
      "$RUN_DIR/run.json" > "$RUN_DIR/run.json.tmp"
  fi
  mv "$RUN_DIR/run.json.tmp" "$RUN_DIR/run.json"

  printf '\nRUN COMPLETE  %s (tier: %s%s)\n' "$RUN_DIR" "$TIER" \
    "${stopped:+, stopped after $stopped}"

  printf '\nStep verdicts:\n'
  local s v
  for s in "${STEPS[@]}"; do
    v="$(jq -rs --arg x "$s" '[.[] | select(.step == $x and .event == "end")] | last.verdict // "-"' \
      "$RUN_DIR/steps.jsonl" 2>/dev/null || echo '-')"
    printf '  %-14s %s\n' "$s" "$v"
  done

  printf '\nTelemetry:\n'
  if ! "$PIPELINE_DIR/telemetry-report.sh" "$RUN_DIR"; then
    printf 'warning: telemetry-report.sh failed for this run (run dir: %s)\n' "$RUN_DIR" >&2
  fi
}

if [ -n "$STOP_AFTER" ]; then
  finish "$STOP_AFTER"
else
  finish
fi
exit 0
