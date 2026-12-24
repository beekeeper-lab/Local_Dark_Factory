"""Hidden tests for bean-019 — split the solver module, change nothing observable.

bean-019 is a refactor: model construction, solving and result interpretation
move into separate modules "with no change in behaviour whatsoever", and the
public entry point keeps its name and signature. So the strongest thing a
hidden suite can ask is the thing the bean says defines it: the same inputs
give the same answers as before.

Hidden tests cannot import the pre-refactor code, so the answers are frozen
here as data. They were produced on 2026-09-28 by running seating-planner's
main (87450c2) in the gate image, twice per case (identical both times), and
EVERY ONE WAS ALSO CONFIRMED BY BRUTE FORCE: each case was kept only if
enumerating every chart gives a unique best answer (planning and event_day: the
one highest-scoring valid chart; low_disruption: fewest moves within the
limit, then highest score) and that answer is what main returned. Infeasible
cases were kept only when enumeration agrees no valid chart exists and agrees
with main's conflict list under its one-removal definition. (Drawn from
random.Random(19019): 2-3 tables of capacity 1-3, 3-6 guests of mixed status,
1-5 two- or three-guest rules, at most one lock; 41 kept of 247 drawn.) So no frozen
answer depends on how the solver breaks a tie — a refactor that reorders
variables, or an earlier bean that does, cannot fail a case for a reason that
is not a behaviour change.

WHICH FIELDS ARE COMPARED, AND WHY ONLY THESE. Beans 015–018 land before this
one and may legitimately add to the result (ranked alternatives, proposal
state), so the whole to_dict() is not compared. Compared are the fields that
exist now and whose meaning no earlier bean changes:

  * status
  * assignments                     (feasible cases)
  * score                           (feasible cases)
  * the set of violated rule ids    (feasible cases)
  * sorted conflict_rule_ids        (infeasible cases)

Each is read as an attribute, falling back to the to_dict() key of the same
name.

WHICH INPUTS ARE AVOIDED, AND WHY. Beans 021–025 repair solver behaviour and
also land before this one, so no frozen case touches what they change:

  * no soft different_table rule (bean-021 repairs how those score — measured:
    main returns a sub-optimal chart when one is present);
  * no groups (bean-022 is about group size);
  * mode is always a literal string (bean-023 is about equal-but-not-identical
    mode strings);
  * num_search_workers is never passed (bean-024);
  * no event_day case combines an explicit lock with an unlock, and no
    event_day case is infeasible (bean-025's unlock and diagnosis repairs, and
    bean-015's ranked alternatives for a guest with no seat).

Also left out: min_distance and adjacent_seat rules, whose reporting bean-020
changes after this bean. Guest statuses are a letter each: c confirmed, r
pending with a reserved seat (eligible), p pending, d declined, x cancelled.

The structural checks ask only what ac2 says — three jobs, separate modules —
and never a module or function name, because the bean fixes none. The pinned
test ids are the gate's to run and are not restated here.

2026-10-20 UPDATE, four cases marked "ac2 UPDATE" above. bean-032 and
bean-033 — both landed on main after these answers were frozen (2026-09-28,
commit 87450c2) but before bean-019 ran — legitimately rebuilt infeasibility
diagnosis from a one-removal definition into a pooled multi-cause and
keep-set search: every rule or lock independently provable as part of SOME
minimal conflict is now named, not only one arbitrarily-chosen minimal fix,
and a keep-set proof can name a rule-level contradiction (e.g. a same_table
and a different_table rule directly disagreeing on one pair) even where no
single- or small-combo removal alone restores the whole scenario's
feasibility (a shortfall or a second, independent contradiction can still
block it). The four marked cases' old frozen conflict_rule_ids were correct
under the one-removal definition this suite's own comment above describes,
but are no longer what today's correct, independently-verified diagnosis
returns — not a bean-019 regression. Re-verified directly against the real
solver before updating, by removal/release necessity-and-sufficiency
probing of every rule and lock in each fixture (up to size-3 combinations,
and movement-limit relaxation for the low_disruption cases): one case
resolves to two independent pairwise rule contradictions; two cases resolve
to a rule-pair plus a lock release, all three jointly necessary; one case's
old two-rule answer is pruned to the one rule that is actually necessary
and sufficient alone (the old answer over-named a rule that no single- or
paired-removal, with or without releasing the lock, ever needed). See
evidence/reviews/ for the related pre-merge review and
benchmark/.../manifest.json's 2026-10-20 bean-019 amendment for the full
account.
"""

from __future__ import annotations

import ast
import inspect
import os
import sys
from pathlib import Path
from typing import Any

import pytest

WORK = Path(os.environ.get("HIDDEN_TREE", "/work"))
assert WORK.is_dir(), f"HIDDEN_TREE is not a directory: {WORK}"
_SRC = str(WORK / "src")
if _SRC not in sys.path:
    sys.path.insert(0, _SRC)

SOLVER = WORK / "src" / "seating_planner" / "solver"

_STATUS = {
    "c": ("confirmed", False),
    "r": ("pending", True),
    "p": ("pending", False),
    "d": ("declined", False),
    "x": ("cancelled", False),
}

# fmt: off
CASES: list[dict[str, Any]] = [
    {'mode': 'planning', 'tables': (('t0', 2), ('t1', 3), ('t2', 1)), 'guests': (('g0', 'd'), ('g1', 'd'), ('g2', 'd'), ('g3', 'x')), 'rules': [('r0', 'diff', 'hard', None, ('g2', 'g3')), ('r1', 'same', 'hard', None, ('g3', 'g1')), ('r2', 'same', 'soft', 45, ('g0', 'g3', 'g1')), ('r3', 'same', 'hard', None, ('g2', 'g1'))], 'locks': (), 'seed': 32, 'expected': {'status': 'feasible', 'assignments': {}, 'score': 0, 'violated_rule_ids': []}},
    {'mode': 'planning', 'tables': (('t0', 3), ('t1', 1)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'd'), ('g3', 'd'), ('g4', 'c'), ('g5', 'c')), 'rules': [('r0', 'same', 'soft', 3, ('g2', 'g4')), ('r1', 'same', 'soft', 76, ('g4', 'g5')), ('r2', 'same', 'soft', 40, ('g4', 'g0')), ('r3', 'same', 'soft', 55, ('g1', 'g2')), ('r4', 'same', 'hard', None, ('g2', 'g4'))], 'locks': (('g4', 't1'),), 'expected': {'status': 'feasible', 'assignments': {'g0': 't0', 'g1': 't0', 'g4': 't1', 'g5': 't0'}, 'score': 0, 'violated_rule_ids': ['r1', 'r2']}},
    {'mode': 'planning', 'tables': (('t0', 1), ('t1', 3)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'd'), ('g3', 'x'), ('g4', 'c'), ('g5', 'd')), 'rules': [('r0', 'same', 'soft', 58, ('g0', 'g1')), ('r1', 'same', 'soft', 67, ('g4', 'g1')), ('r2', 'same', 'soft', 88, ('g0', 'g3')), ('r3', 'same', 'soft', 80, ('g5', 'g3', 'g0')), ('r4', 'same', 'soft', 34, ('g5', 'g1', 'g2'))], 'locks': (), 'expected': {'status': 'feasible', 'assignments': {'g0': 't1', 'g1': 't1', 'g4': 't1'}, 'score': 125, 'violated_rule_ids': []}},
    {'mode': 'planning', 'tables': (('t0', 1), ('t1', 2), ('t2', 1)), 'guests': (('g0', 'd'), ('g1', 'c'), ('g2', 'c'), ('g3', 'c')), 'rules': [('r0', 'same', 'hard', None, ('g3', 'g0')), ('r1', 'same', 'soft', 69, ('g3', 'g2')), ('r2', 'same', 'soft', 48, ('g1', 'g2'))], 'locks': (('g1', 't0'),), 'expected': {'status': 'feasible', 'assignments': {'g1': 't0', 'g2': 't1', 'g3': 't1'}, 'score': 69, 'violated_rule_ids': ['r2']}},
    {'mode': 'planning', 'tables': (('t0', 2), ('t1', 1), ('t2', 2)), 'guests': (('g0', 'c'), ('g1', 'd'), ('g2', 'c')), 'rules': [('r0', 'same', 'soft', 82, ('g1', 'g2', 'g0')), ('r1', 'same', 'soft', 37, ('g0', 'g2', 'g1'))], 'locks': (('g0', 't2'),), 'seed': 34, 'expected': {'status': 'feasible', 'assignments': {'g0': 't2', 'g2': 't2'}, 'score': 119, 'violated_rule_ids': []}},
    {'mode': 'planning', 'tables': (('t0', 2), ('t1', 3)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'd'), ('g3', 'x'), ('g4', 'c'), ('g5', 'c')), 'rules': [('r0', 'same', 'hard', None, ('g3', 'g5', 'g4')), ('r1', 'same', 'soft', 49, ('g1', 'g2')), ('r2', 'same', 'soft', 41, ('g4', 'g5', 'g1')), ('r3', 'same', 'soft', 3, ('g4', 'g0'))], 'locks': (('g0', 't1'),), 'expected': {'status': 'feasible', 'assignments': {'g0': 't1', 'g1': 't0', 'g4': 't1', 'g5': 't1'}, 'score': 3, 'violated_rule_ids': ['r2']}},
    {'mode': 'planning', 'tables': (('t0', 3), ('t1', 1)), 'guests': (('g0', 'c'), ('g1', 'x'), ('g2', 'c'), ('g3', 'c')), 'rules': [('r0', 'same', 'hard', None, ('g1', 'g2')), ('r1', 'same', 'soft', 5, ('g0', 'g3')), ('r2', 'diff', 'hard', None, ('g2', 'g1'))], 'locks': (('g2', 't0'),), 'expected': {'status': 'feasible', 'assignments': {'g0': 't0', 'g2': 't0', 'g3': 't0'}, 'score': 5, 'violated_rule_ids': []}},
    {'mode': 'planning', 'tables': (('t0', 3), ('t1', 1)), 'guests': (('g0', 'c'), ('g1', 'r'), ('g2', 'd'), ('g3', 'c'), ('g4', 'x')), 'rules': [('r0', 'diff', 'hard', None, ('g0', 'g4', 'g1')), ('r1', 'same', 'soft', 33, ('g3', 'g1')), ('r2', 'diff', 'hard', None, ('g2', 'g1', 'g4'))], 'locks': (('g1', 't1'),), 'expected': {'status': 'feasible', 'assignments': {'g0': 't0', 'g1': 't1', 'g3': 't0'}, 'score': 0, 'violated_rule_ids': ['r1']}},
    {'mode': 'planning', 'tables': (('t0', 2), ('t1', 2)), 'guests': (('g0', 'r'), ('g1', 'p'), ('g2', 'c'), ('g3', 'c'), ('g4', 'c')), 'rules': [('r0', 'same', 'soft', 39, ('g3', 'g4'))], 'locks': (('g2', 't0'),), 'seed': 66, 'expected': {'status': 'feasible', 'assignments': {'g0': 't0', 'g2': 't0', 'g3': 't1', 'g4': 't1'}, 'score': 39, 'violated_rule_ids': []}},
    {'mode': 'planning', 'tables': (('t0', 2), ('t1', 3)), 'guests': (('g0', 'x'), ('g1', 'c'), ('g2', 'r'), ('g3', 'p'), ('g4', 'c'), ('g5', 'r')), 'rules': [('r0', 'same', 'soft', 82, ('g1', 'g4', 'g5')), ('r1', 'same', 'soft', 78, ('g4', 'g2')), ('r2', 'same', 'soft', 7, ('g1', 'g3', 'g4')), ('r3', 'same', 'soft', 78, ('g4', 'g1', 'g0'))], 'locks': (), 'seed': 22, 'expected': {'status': 'feasible', 'assignments': {'g1': 't1', 'g2': 't0', 'g4': 't1', 'g5': 't1'}, 'score': 167, 'violated_rule_ids': ['r1']}},
    {'mode': 'planning', 'tables': (('t0', 1), ('t1', 2)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'd'), ('g3', 'c'), ('g4', 'p')), 'rules': [('r0', 'same', 'soft', 65, ('g2', 'g4')), ('r1', 'same', 'hard', None, ('g1', 'g2')), ('r2', 'same', 'soft', 59, ('g4', 'g3', 'g0')), ('r3', 'same', 'soft', 21, ('g0', 'g4')), ('r4', 'same', 'soft', 34, ('g0', 'g3'))], 'locks': (('g0', 't0'),), 'expected': {'status': 'feasible', 'assignments': {'g0': 't0', 'g1': 't1', 'g3': 't1'}, 'score': 0, 'violated_rule_ids': ['r2', 'r4']}},
    {'mode': 'planning', 'tables': (('t0', 3), ('t1', 3)), 'guests': (('g0', 'c'), ('g1', 'p'), ('g2', 'c')), 'rules': [('r0', 'same', 'soft', 25, ('g1', 'g0', 'g2')), ('r1', 'same', 'soft', 11, ('g1', 'g0'))], 'locks': (('g0', 't0'),), 'expected': {'status': 'feasible', 'assignments': {'g0': 't0', 'g2': 't0'}, 'score': 25, 'violated_rule_ids': []}},
    {'mode': 'low_disruption', 'tables': (('t0', 1), ('t1', 2)), 'guests': (('g0', 'd'), ('g1', 'c'), ('g2', 'c')), 'rules': [('r0', 'same', 'soft', 28, ('g0', 'g1')), ('r1', 'same', 'soft', 77, ('g0', 'g2')), ('r2', 'same', 'hard', None, ('g1', 'g2', 'g0')), ('r3', 'same', 'soft', 52, ('g0', 'g2')), ('r4', 'same', 'soft', 76, ('g1', 'g0', 'g2'))], 'locks': (), 'current': {'g1': 't1'}, 'movement_limit': 0, 'seed': 36, 'expected': {'status': 'feasible', 'assignments': {'g1': 't1', 'g2': 't1'}, 'score': 76, 'violated_rule_ids': []}},
    {'mode': 'low_disruption', 'tables': (('t0', 1), ('t1', 3)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'c')), 'rules': [('r0', 'diff', 'hard', None, ('g2', 'g1')), ('r1', 'same', 'soft', 88, ('g1', 'g0', 'g2')), ('r2', 'same', 'soft', 85, ('g1', 'g2')), ('r3', 'same', 'soft', 86, ('g0', 'g1'))], 'locks': (), 'current': {'g0': 't1', 'g1': 't0', 'g2': 't1'}, 'movement_limit': 2, 'expected': {'status': 'feasible', 'assignments': {'g0': 't1', 'g1': 't0', 'g2': 't1'}, 'score': 0, 'violated_rule_ids': ['r1', 'r2', 'r3']}},
    {'mode': 'low_disruption', 'tables': (('t0', 3), ('t1', 1)), 'guests': (('g0', 'c'), ('g1', 'd'), ('g2', 'c'), ('g3', 'c'), ('g4', 'c')), 'rules': [('r0', 'same', 'soft', 79, ('g0', 'g3')), ('r1', 'same', 'hard', None, ('g0', 'g2')), ('r2', 'same', 'soft', 27, ('g2', 'g1'))], 'locks': (), 'current': {'g0': 't1', 'g2': 't1', 'g4': 't0'}, 'movement_limit': 2, 'seed': 22, 'expected': {'status': 'feasible', 'assignments': {'g0': 't0', 'g2': 't0', 'g3': 't1', 'g4': 't0'}, 'score': 0, 'violated_rule_ids': ['r0']}},
    {'mode': 'low_disruption', 'tables': (('t0', 2), ('t1', 3)), 'guests': (('g0', 'c'), ('g1', 'x'), ('g2', 'c')), 'rules': [('r0', 'same', 'soft', 10, ('g0', 'g2')), ('r1', 'same', 'soft', 27, ('g0', 'g2'))], 'locks': (('g0', 't0'),), 'current': {'g0': 't0'}, 'movement_limit': 2, 'expected': {'status': 'feasible', 'assignments': {'g0': 't0', 'g2': 't0'}, 'score': 37, 'violated_rule_ids': []}},
    {'mode': 'low_disruption', 'tables': (('t0', 2), ('t1', 1)), 'guests': (('g0', 'p'), ('g1', 'p'), ('g2', 'r'), ('g3', 'c'), ('g4', 'r'), ('g5', 'p')), 'rules': [('r0', 'same', 'hard', None, ('g1', 'g4')), ('r1', 'diff', 'hard', None, ('g4', 'g2')), ('r2', 'same', 'hard', None, ('g1', 'g3', 'g0')), ('r3', 'diff', 'hard', None, ('g5', 'g1')), ('r4', 'same', 'soft', 12, ('g3', 'g4'))], 'locks': (('g3', 't0'),), 'current': {'g2': 't0'}, 'movement_limit': 0, 'expected': {'status': 'feasible', 'assignments': {'g2': 't0', 'g3': 't0', 'g4': 't1'}, 'score': 0, 'violated_rule_ids': ['r4']}},
    {'mode': 'low_disruption', 'tables': (('t0', 1), ('t1', 3)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'c'), ('g3', 'c')), 'rules': [('r0', 'same', 'soft', 14, ('g1', 'g0')), ('r1', 'same', 'soft', 24, ('g0', 'g3', 'g2'))], 'locks': (('g2', 't1'),), 'current': {'g3': 't1'}, 'movement_limit': 0, 'seed': 87, 'expected': {'status': 'feasible', 'assignments': {'g0': 't1', 'g1': 't0', 'g2': 't1', 'g3': 't1'}, 'score': 24, 'violated_rule_ids': ['r0']}},
    {'mode': 'low_disruption', 'tables': (('t0', 3), ('t1', 3), ('t2', 3)), 'guests': (('g0', 'x'), ('g1', 'r'), ('g2', 'c'), ('g3', 'd')), 'rules': [('r0', 'same', 'soft', 73, ('g3', 'g2')), ('r1', 'same', 'soft', 36, ('g1', 'g0', 'g2'))], 'locks': (('g1', 't2'),), 'current': {'g1': 't2'}, 'movement_limit': 2, 'expected': {'status': 'feasible', 'assignments': {'g1': 't2', 'g2': 't2'}, 'score': 36, 'violated_rule_ids': []}},
    {'mode': 'low_disruption', 'tables': (('t0', 2), ('t1', 2)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'c'), ('g3', 'c'), ('g4', 'd')), 'rules': [('r0', 'same', 'soft', 40, ('g4', 'g1', 'g2')), ('r1', 'same', 'soft', 99, ('g2', 'g1', 'g3')), ('r2', 'same', 'soft', 39, ('g2', 'g0')), ('r3', 'same', 'soft', 86, ('g4', 'g0')), ('r4', 'same', 'hard', None, ('g3', 'g1', 'g4'))], 'locks': (), 'current': {'g0': 't0', 'g1': 't0', 'g3': 't1'}, 'movement_limit': 1, 'seed': 17, 'expected': {'status': 'feasible', 'assignments': {'g0': 't0', 'g1': 't1', 'g2': 't0', 'g3': 't1'}, 'score': 39, 'violated_rule_ids': ['r0', 'r1']}},
    {'mode': 'low_disruption', 'tables': (('t0', 2), ('t1', 3)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'd'), ('g3', 'c')), 'rules': [('r0', 'same', 'soft', 86, ('g0', 'g3')), ('r1', 'diff', 'hard', None, ('g3', 'g0')), ('r2', 'same', 'soft', 85, ('g0', 'g1')), ('r3', 'same', 'soft', 49, ('g1', 'g3', 'g0')), ('r4', 'diff', 'hard', None, ('g1', 'g0'))], 'locks': (), 'current': {'g0': 't0'}, 'movement_limit': 1, 'expected': {'status': 'feasible', 'assignments': {'g0': 't0', 'g1': 't1', 'g3': 't1'}, 'score': 0, 'violated_rule_ids': ['r0', 'r2', 'r3']}},
    {'mode': 'low_disruption', 'tables': (('t0', 1), ('t1', 3)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'x'), ('g3', 'c'), ('g4', 'x'), ('g5', 'c')), 'rules': [('r0', 'same', 'soft', 44, ('g3', 'g1')), ('r1', 'same', 'hard', None, ('g2', 'g4', 'g5'))], 'locks': (), 'current': {'g1': 't0'}, 'movement_limit': 1, 'expected': {'status': 'feasible', 'assignments': {'g0': 't1', 'g1': 't0', 'g3': 't1', 'g5': 't1'}, 'score': 0, 'violated_rule_ids': ['r0']}},
    {'mode': 'event_day', 'tables': (('t0', 3), ('t1', 3), ('t2', 3)), 'guests': (('g0', 'r'), ('g1', 'x'), ('g2', 'c')), 'rules': [('r0', 'same', 'hard', None, ('g1', 'g0', 'g2')), ('r1', 'same', 'hard', None, ('g0', 'g1', 'g2')), ('r2', 'same', 'soft', 62, ('g0', 'g1', 'g2')), ('r3', 'same', 'soft', 53, ('g0', 'g1', 'g2'))], 'locks': (), 'current': {'g2': 't0'}, 'seed': 74, 'expected': {'status': 'feasible', 'assignments': {'g0': 't0', 'g2': 't0'}, 'score': 115, 'violated_rule_ids': []}},
    {'mode': 'event_day', 'tables': (('t0', 1), ('t1', 2), ('t2', 1)), 'guests': (('g0', 'c'), ('g1', 'r'), ('g2', 'c'), ('g3', 'd'), ('g4', 'x')), 'rules': [('r0', 'same', 'soft', 87, ('g2', 'g3', 'g0'))], 'locks': (), 'current': {'g1': 't0', 'g2': 't2'}, 'expected': {'status': 'feasible', 'assignments': {'g0': 't1', 'g1': 't0', 'g2': 't2'}, 'score': 0, 'violated_rule_ids': ['r0']}},
    {'mode': 'event_day', 'tables': (('t0', 3), ('t1', 1), ('t2', 1)), 'guests': (('g0', 'r'), ('g1', 'c'), ('g2', 'd')), 'rules': [('r0', 'same', 'soft', 82, ('g1', 'g0', 'g2')), ('r1', 'same', 'hard', None, ('g1', 'g0', 'g2'))], 'locks': (), 'current': {'g1': 't1'}, 'unlocked': ('g1',), 'seed': 81, 'expected': {'status': 'feasible', 'assignments': {'g0': 't0', 'g1': 't0'}, 'score': 82, 'violated_rule_ids': []}},
    {'mode': 'event_day', 'tables': (('t0', 1), ('t1', 3)), 'guests': (('g0', 'r'), ('g1', 'c'), ('g2', 'c'), ('g3', 'c')), 'rules': [('r0', 'same', 'soft', 31, ('g2', 'g3')), ('r1', 'same', 'soft', 74, ('g0', 'g1')), ('r2', 'same', 'soft', 75, ('g2', 'g1')), ('r3', 'same', 'soft', 94, ('g1', 'g3')), ('r4', 'same', 'soft', 79, ('g2', 'g3', 'g1'))], 'locks': (), 'current': {'g0': 't1', 'g2': 't1', 'g3': 't0'}, 'expected': {'status': 'feasible', 'assignments': {'g0': 't1', 'g1': 't1', 'g2': 't1', 'g3': 't0'}, 'score': 149, 'violated_rule_ids': ['r0', 'r3', 'r4']}},
    {'mode': 'event_day', 'tables': (('t0', 2), ('t1', 3), ('t2', 2)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'd'), ('g3', 'p'), ('g4', 'p')), 'rules': [('r0', 'same', 'soft', 22, ('g4', 'g1')), ('r1', 'same', 'soft', 29, ('g4', 'g2')), ('r2', 'same', 'soft', 25, ('g1', 'g0')), ('r3', 'same', 'hard', None, ('g4', 'g2'))], 'locks': (), 'current': {'g1': 't1'}, 'seed': 52, 'expected': {'status': 'feasible', 'assignments': {'g0': 't1', 'g1': 't1'}, 'score': 25, 'violated_rule_ids': []}},
    {'mode': 'event_day', 'tables': (('t0', 2), ('t1', 1), ('t2', 1)), 'guests': (('g0', 'x'), ('g1', 'c'), ('g2', 'r'), ('g3', 'x')), 'rules': [('r0', 'diff', 'hard', None, ('g3', 'g2')), ('r1', 'same', 'hard', None, ('g2', 'g3', 'g1'))], 'locks': (), 'current': {'g1': 't0'}, 'expected': {'status': 'feasible', 'assignments': {'g1': 't0', 'g2': 't0'}, 'score': 0, 'violated_rule_ids': []}},
    {'mode': 'event_day', 'tables': (('t0', 3), ('t1', 1)), 'guests': (('g0', 'x'), ('g1', 'p'), ('g2', 'c'), ('g3', 'c')), 'rules': [('r0', 'same', 'soft', 61, ('g2', 'g1', 'g3')), ('r1', 'same', 'soft', 82, ('g1', 'g2')), ('r2', 'diff', 'hard', None, ('g1', 'g2')), ('r3', 'diff', 'hard', None, ('g0', 'g2')), ('r4', 'same', 'hard', None, ('g0', 'g3'))], 'locks': (), 'current': {'g3': 't0'}, 'expected': {'status': 'feasible', 'assignments': {'g2': 't0', 'g3': 't0'}, 'score': 61, 'violated_rule_ids': []}},
    {'mode': 'event_day', 'tables': (('t0', 2), ('t1', 3), ('t2', 3)), 'guests': (('g0', 'c'), ('g1', 'r'), ('g2', 'c'), ('g3', 'x')), 'rules': [('r0', 'same', 'soft', 96, ('g3', 'g0', 'g2')), ('r1', 'same', 'soft', 66, ('g3', 'g0'))], 'locks': (), 'current': {'g0': 't1', 'g1': 't1', 'g2': 't2'}, 'expected': {'status': 'feasible', 'assignments': {'g0': 't1', 'g1': 't1', 'g2': 't2'}, 'score': 0, 'violated_rule_ids': ['r0']}},
    {'mode': 'planning', 'tables': (('t0', 3), ('t1', 2)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'c'), ('g3', 'd')), 'rules': [('r0', 'same', 'hard', None, ('g3', 'g0', 'g1')), ('r1', 'same', 'hard', None, ('g2', 'g0')), ('r2', 'same', 'soft', 58, ('g1', 'g3')), ('r3', 'diff', 'hard', None, ('g1', 'g0')), ('r4', 'same', 'hard', None, ('g1', 'g3', 'g0'))], 'locks': (), 'seed': 77, 'expected': {'status': 'infeasible', 'conflict_rule_ids': ['r0', 'r3', 'r4']}},  # ac2 UPDATE: see note below
    {'mode': 'planning', 'tables': (('t0', 1), ('t1', 2)), 'guests': (('g0', 'd'), ('g1', 'c'), ('g2', 'c'), ('g3', 'c'), ('g4', 'c'), ('g5', 'd')), 'rules': [('r0', 'diff', 'hard', None, ('g1', 'g5', 'g0')), ('r1', 'same', 'soft', 3, ('g2', 'g4')), ('r2', 'diff', 'hard', None, ('g5', 'g4')), ('r3', 'diff', 'hard', None, ('g1', 'g5')), ('r4', 'same', 'hard', None, ('g3', 'g5'))], 'locks': (('g4', 't0'),), 'expected': {'status': 'infeasible', 'conflict_rule_ids': []}},
    {'mode': 'planning', 'tables': (('t0', 1), ('t1', 1)), 'guests': (('g0', 'r'), ('g1', 'c'), ('g2', 'c'), ('g3', 'p'), ('g4', 'c')), 'rules': [('r0', 'same', 'soft', 89, ('g3', 'g2', 'g4')), ('r1', 'same', 'hard', None, ('g2', 'g3')), ('r2', 'diff', 'hard', None, ('g0', 'g4', 'g3'))], 'locks': (('g4', 't0'),), 'expected': {'status': 'infeasible', 'conflict_rule_ids': []}},
    {'mode': 'planning', 'tables': (('t0', 1), ('t1', 2)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'c')), 'rules': [('r0', 'same', 'soft', 80, ('g2', 'g1', 'g0')), ('r1', 'diff', 'hard', None, ('g2', 'g1', 'g0')), ('r2', 'same', 'soft', 81, ('g2', 'g1', 'g0')), ('r3', 'diff', 'hard', None, ('g2', 'g1'))], 'locks': (('g2', 't0'),), 'expected': {'status': 'infeasible', 'conflict_rule_ids': ['r1']}},
    {'mode': 'planning', 'tables': (('t0', 1), ('t1', 1), ('t2', 1)), 'guests': (('g0', 'x'), ('g1', 'd'), ('g2', 'c'), ('g3', 'd'), ('g4', 'c')), 'rules': [('r0', 'same', 'soft', 66, ('g2', 'g0')), ('r1', 'same', 'hard', None, ('g3', 'g4')), ('r2', 'same', 'soft', 47, ('g4', 'g0')), ('r3', 'same', 'soft', 89, ('g3', 'g1')), ('r4', 'same', 'hard', None, ('g4', 'g2'))], 'locks': (('g2', 't2'),), 'expected': {'status': 'infeasible', 'conflict_rule_ids': ['r4']}},
    {'mode': 'planning', 'tables': (('t0', 1), ('t1', 1)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'c')), 'rules': [('r0', 'same', 'hard', None, ('g2', 'g1')), ('r1', 'same', 'soft', 9, ('g0', 'g1', 'g2')), ('r2', 'diff', 'hard', None, ('g1', 'g0', 'g2')), ('r3', 'same', 'hard', None, ('g1', 'g0', 'g2')), ('r4', 'diff', 'hard', None, ('g1', 'g2'))], 'locks': (('g2', 't0'),), 'expected': {'status': 'infeasible', 'conflict_rule_ids': ['r0', 'r2', 'r3', 'r4']}},  # ac2 UPDATE: see note below
    {'mode': 'low_disruption', 'tables': (('t0', 1), ('t1', 1)), 'guests': (('g0', 'c'), ('g1', 'r'), ('g2', 'c'), ('g3', 'r'), ('g4', 'x'), ('g5', 'c')), 'rules': [('r0', 'same', 'soft', 4, ('g5', 'g3'))], 'locks': (('g3', 't1'),), 'current': {'g0': 't1', 'g1': 't0', 'g3': 't0', 'g5': 't0'}, 'movement_limit': 0, 'seed': 91, 'expected': {'status': 'infeasible', 'conflict_rule_ids': []}},
    {'mode': 'low_disruption', 'tables': (('t0', 1), ('t1', 2)), 'guests': (('g0', 'p'), ('g1', 'c'), ('g2', 'd'), ('g3', 'c'), ('g4', 'c')), 'rules': [('r0', 'diff', 'hard', None, ('g4', 'g0', 'g1')), ('r1', 'same', 'soft', 92, ('g0', 'g3')), ('r2', 'same', 'hard', None, ('g0', 'g3')), ('r3', 'same', 'soft', 11, ('g2', 'g0')), ('r4', 'diff', 'hard', None, ('g3', 'g4'))], 'locks': (('g4', 't1'),), 'current': {'g3': 't1', 'g4': 't0'}, 'movement_limit': 1, 'expected': {'status': 'infeasible', 'conflict_rule_ids': ['r4']}},  # ac2 UPDATE: see note below
    {'mode': 'low_disruption', 'tables': (('t0', 1), ('t1', 1), ('t2', 3)), 'guests': (('g0', 'c'), ('g1', 'd'), ('g2', 'c'), ('g3', 'p'), ('g4', 'x'), ('g5', 'c')), 'rules': [('r0', 'same', 'soft', 50, ('g0', 'g4', 'g3')), ('r1', 'same', 'soft', 20, ('g4', 'g5')), ('r2', 'same', 'soft', 94, ('g3', 'g2'))], 'locks': (('g2', 't0'),), 'current': {'g0': 't1', 'g2': 't1', 'g5': 't2'}, 'movement_limit': 0, 'expected': {'status': 'infeasible', 'conflict_rule_ids': []}},
    {'mode': 'low_disruption', 'tables': (('t0', 1), ('t1', 3)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'x'), ('g3', 'c'), ('g4', 'x'), ('g5', 'r')), 'rules': [('r0', 'same', 'hard', None, ('g1', 'g0', 'g5')), ('r1', 'same', 'hard', None, ('g5', 'g4')), ('r2', 'same', 'hard', None, ('g2', 'g1')), ('r3', 'same', 'hard', None, ('g1', 'g3')), ('r4', 'diff', 'hard', None, ('g5', 'g1', 'g3'))], 'locks': (('g1', 't0'),), 'current': {'g5': 't0'}, 'movement_limit': 0, 'expected': {'status': 'infeasible', 'conflict_rule_ids': ['r0', 'r4']}},  # ac2 UPDATE: see note below
    {'mode': 'low_disruption', 'tables': (('t0', 2), ('t1', 2)), 'guests': (('g0', 'c'), ('g1', 'c'), ('g2', 'c'), ('g3', 'd')), 'rules': [('r0', 'same', 'soft', 46, ('g0', 'g2')), ('r1', 'same', 'hard', None, ('g1', 'g0')), ('r2', 'same', 'soft', 41, ('g0', 'g1')), ('r3', 'same', 'soft', 61, ('g1', 'g3'))], 'locks': (), 'current': {'g1': 't1', 'g2': 't1'}, 'movement_limit': 0, 'expected': {'status': 'infeasible', 'conflict_rule_ids': []}},
]
# fmt: on


# Baselines for the v2 rebuild where its pre-refactor main differs from the
# original build's (conflict lists of infeasible cases only; every feasible
# case and every status is identical). Case 35 diagnoses NO conflicting rule
# for an infeasible chart on v2 main -- frozen as it is, because a refactor
# must not change behaviour, but worth a look as a defect in its own right.
V2_EXPECTED: dict[int, dict[str, Any]] = {
    30: {"status": "infeasible", "conflict_rule_ids": ["r3", "r4"]},
    35: {"status": "infeasible", "conflict_rule_ids": []},
    37: {"status": "infeasible", "conflict_rule_ids": ["r0", "r4"]},
    39: {"status": "infeasible", "conflict_rule_ids": ["r4"]},
    40: {"status": "infeasible", "conflict_rule_ids": ["r1"]},
}


# This build (seating-planner-py-v3): its own pre-refactor main is the baseline
# for the three infeasible cases where it diagnoses differently.
V3_EXPECTED: dict[int, dict[str, Any]] = {
    30: {"status": "infeasible", "conflict_rule_ids": ["r0", "r3"]},
    39: {"status": "infeasible", "conflict_rule_ids": ["r0"]},
    40: {"status": "infeasible", "conflict_rule_ids": []},
}


def _is_v3() -> bool:
    import inspect

    return "unlocked_guests" in inspect.signature(_entry()).parameters


def _entry() -> Any:
    """The public optimization entry point: solve_event in the original build,
    solve_hard in the v2 rebuild."""
    from seating_planner import solver

    for name in ("solve_event", "solve_hard", "solve"):
        found = getattr(solver, name, None)
        if found is not None:
            return found
    raise ImportError("seating_planner.solver has neither solve_event nor solve_hard")


def _event(case: dict[str, Any]) -> Any:
    import dataclasses

    from seating_planner import rules as _rules
    from seating_planner.domain import Event, Guest, RsvpStatus, Table

    Hardness, Rule = _rules.Hardness, _rules.Rule
    RuleType = getattr(_rules, "RuleType", None) or _rules.RuleKind
    gnames = {f.name for f in dataclasses.fields(Guest)}
    enames = {f.name for f in dataclasses.fields(Event)}
    rnames = {f.name for f in dataclasses.fields(Rule)}
    g_status = next(n for n in ("status", "rsvp_status", "rsvp") if n in gnames)
    g_reserved = "reserved_seat" if "reserved_seat" in gnames else "seat_reserved"
    r_kind = "rule_type" if "rule_type" in rnames else "kind"
    r_guests = "guest_ids" if "guest_ids" in rnames else "guests"

    kinds = {"same": RuleType.SAME_TABLE, "diff": RuleType.DIFFERENT_TABLE}
    hard = {"hard": Hardness.HARD, "soft": Hardness.SOFT}
    guests = [
        Guest(id=g, name=g, **{g_status: RsvpStatus[_STATUS[s][0].upper()], g_reserved: _STATUS[s][1]})
        for g, s in case["guests"]
    ]
    kwargs: dict[str, Any] = dict(
        id="e",
        name="E",
        tables=[
            Table(id=t, name=t, capacity=c, shape=__import__("seating_planner.domain", fromlist=["TableShape"]).TableShape("round"), position=(0.0, float(i)))
            for i, (t, c) in enumerate(case["tables"])
        ],
        guests=guests,
        groups=[],
        rules=[
            Rule(id=rid, hardness=hard[h], weight=w, **{r_kind: kinds[k], r_guests: list(gs)})
            for rid, k, h, w, gs in case["rules"]
        ],
    )
    locks = dict(case["locks"])
    lock_type = getattr(__import__("seating_planner.domain", fromlist=["Lock"]), "Lock", None)
    if "locks" in enames and lock_type is not None:
        kwargs["locks"] = [lock_type(g, t) for g, t in locks.items()]
    elif "locks" in enames:
        kwargs["locks"] = locks
    event = Event(**kwargs)
    if "locks" not in enames:
        # v2: a lock is the guest's own locked_to_table.
        by_id = {g.id: g for g in event.guests}
        for guest_id, table_id in locks.items():
            by_id[guest_id].locked_to_table = table_id
    return event


def _solve(case: dict[str, Any]) -> Any:
    import inspect

    fn = _entry()
    params = inspect.signature(fn).parameters
    aliases = {
        "current": ("current", "current_assignments"),
        "movement_limit": ("movement_limit", "move_limit"),
        "unlocked": ("unlocked", "unlocked_guest_ids", "unlocked_guests"),
    }
    kw: dict[str, Any] = {"mode": case["mode"]}
    for key, names in aliases.items():
        if key in case:
            name = next(n for n in names if n in params)
            kw[name] = set(case[key]) if key == "unlocked" else case[key]
            if key == "unlocked" and name == "unlocked_guest_ids":
                kw[name] = frozenset(kw[name])
    if "seed" in case:
        if "seed" in params:
            kw["seed"] = case["seed"]
        else:
            from seating_planner.solver import SolverConfig

            kw["config"] = SolverConfig(seed=case["seed"])
    return fn(_event(case), **kw)


def _field(obj: Any, name: str) -> Any:
    if isinstance(obj, dict):
        return obj[name]
    if hasattr(obj, name):
        return getattr(obj, name)
    return obj.to_dict()[name]


def _observed(result: Any) -> dict[str, Any]:
    status = _field(result, "status")
    out: dict[str, Any] = {"status": status}
    if status == "feasible":
        out["assignments"] = dict(_field(result, "assignments"))
        try:
            out["score"] = _field(result, "score")
        except (KeyError, AttributeError):
            out["score"] = _field(result, "soft_score")
        out["violated_rule_ids"] = sorted(_field(v, "rule_id") for v in _field(result, "violations"))
    else:
        report = getattr(result, "infeasibility", None) or _field(result, "infeasibility_report")
        assert report is not None, "an infeasible result carries its diagnosis"
        ids = getattr(report, "conflicting_rule_ids", None)
        out["conflict_rule_ids"] = sorted(ids if ids is not None else _field(report, "conflict_rule_ids"))
    return out


def _case_id(i: int, case: dict[str, Any]) -> str:
    return f"{i:02d}-{case['mode']}-{case['expected']['status']}"


@pytest.mark.parametrize("case", CASES, ids=[_case_id(i, c) for i, c in enumerate(CASES)])
def test_behaviour_is_preserved(case: dict[str, Any]) -> None:
    # ac4 and the constraint "no behaviour change of any kind": each fixed
    # scenario gives exactly what it gave before the refactor, and gives it
    # again on a second run.
    expected = case["expected"]
    if _is_v3():
        expected = V3_EXPECTED.get(CASES.index(case), V2_EXPECTED.get(CASES.index(case), expected))
    elif _entry().__name__ != "solve_event":
        # v2 rebuild: its own main (before this bean) is the baseline. Five
        # infeasible scenarios diagnose a different conflict list there than
        # in the original build, frozen 2026-11-09 from v2 main, run twice.
        expected = V2_EXPECTED.get(CASES.index(case), expected)
    first = _observed(_solve(case))
    assert first == expected, (
        f"the refactor changed what this scenario produces: expected "
        f"{expected}, got {first}"
    )
    assert _observed(_solve(case)) == first, "a repeat run of the same scenario differs"


def test_the_frozen_cases_cover_every_mode_and_both_outcomes() -> None:
    # Guards the data above, and fails with the rest on an empty tree because
    # it solves one case of each kind.
    kinds = {(c["mode"], c["expected"]["status"]) for c in CASES}
    assert {("planning", "feasible"), ("planning", "infeasible"), ("low_disruption", "feasible"),
            ("low_disruption", "infeasible"), ("event_day", "feasible")} <= kinds
    for mode, status in sorted(kinds):
        case = next(c for c in CASES if c["mode"] == mode and c["expected"]["status"] == status)
        assert _observed(_solve(case))["status"] == status


# The signature as main has it. bean-019's ac3: the public entry point keeps its
# name and signature. An earlier bean may add a parameter, so an extra one is
# allowed provided it has a default (every existing call still works); none of
# these may go, change kind, change default or change order.
_EMPTY = inspect.Parameter.empty
_KW = inspect.Parameter.KEYWORD_ONLY
_POS = inspect.Parameter.POSITIONAL_OR_KEYWORD
SIGNATURE = [
    ("event", _POS, _EMPTY),
    ("mode", _KW, _EMPTY),
    ("current", _KW, None),
    ("movement_limit", _KW, None),
    ("unlocked", _KW, None),
    ("time_limit_s", _KW, 10.0),
    ("seed", _KW, 0),
    ("num_search_workers", _KW, 1),
]


# The v2 rebuild's entry point, as its main had it before this bean ran.
SIGNATURE_V2 = [
    ("event", _POS, _EMPTY),
    ("config", _POS, None),
    ("mode", _KW, _EMPTY),
    ("current_assignments", _KW, None),
    ("move_limit", _KW, None),
    ("unlocked_guest_ids", _KW, None),
]


# This build's entry point, as its main had it before this bean ran.
SIGNATURE_V3 = [
    ("event", _POS, _EMPTY),
    ("mode", _KW, _EMPTY),
    ("time_limit_s", _KW, 10.0),
    ("seed", _KW, 7),
    ("num_search_workers", _KW, 1),
    ("current_assignments", _KW, None),
    ("movement_limit", _KW, None),
    ("unlocked_guests", _KW, None),
]


def test_entry_point_keeps_its_name_and_signature() -> None:
    fn = _entry()
    label = fn.__name__
    expected = SIGNATURE_V3 if _is_v3() else SIGNATURE if label == "solve_event" else SIGNATURE_V2
    params = inspect.signature(fn).parameters
    names = list(params)
    for name, kind, default in expected:
        assert name in params, f"{label} lost its {name!r} parameter"
        assert params[name].kind == kind, f"{label}'s {name!r} changed kind"
        assert params[name].default == default, (
            f"{label}'s {name!r} default changed from {default!r} to {params[name].default!r}"
        )
    kept = [n for n in names if n in {s[0] for s in expected}]
    assert kept == [s[0] for s in expected], f"{label}'s parameters were reordered: {names}"
    extra = [n for n in names if n not in kept]
    assert all(params[n].default is not _EMPTY for n in extra), (
        f"{label} gained a required parameter, which breaks every existing call: {extra}"
    )


# --- ac2: three jobs, three places ------------------------------------------
#
# The bean fixes no module names, so these look at what each module DOES,
# read from its syntax tree (comments and docstrings cannot count):
#
#   * building the model: creating CP-SAT variables (NewBoolVar / NewIntVar)
#   * solving it: creating a CpSolver
#   * interpreting the result: building the Violation entries or reading the
#     satisfied / violated / unevaluable state names
#
# Before the refactor all three happen in one module. Asked is only that each
# job has a module the other two are absent from — not that no module mixes
# any of them, which would decide the refactor's design for it.

_BUILD = {"NewBoolVar", "NewIntVar", "new_bool_var", "new_int_var"}
_SOLVE = {"CpSolver"}
_INTERPRET_CALLS = {"Violation", "RuleViolation"}
_INTERPRET_NAMES = {"SATISFIED", "VIOLATED", "UNEVALUABLE"}


def _modules() -> dict[str, dict[str, bool]]:
    assert SOLVER.is_dir(), "the solver package src/seating_planner/solver/ is missing"
    found: dict[str, dict[str, bool]] = {}
    for path in sorted(SOLVER.rglob("*.py")):
        tree = ast.parse(path.read_text(encoding="utf-8"))
        names = set()
        calls = set()
        loads = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Attribute):
                names.add(node.attr)
            elif isinstance(node, ast.Name):
                names.add(node.id)
                if isinstance(node.ctx, ast.Load):
                    loads.add(node.id)
            if isinstance(node, ast.Call):
                fn = node.func
                calls.add(fn.attr if isinstance(fn, ast.Attribute) else getattr(fn, "id", ""))
        found[str(path.relative_to(SOLVER))] = {
            "build": bool(names & _BUILD),
            "solve": bool(names & _SOLVE),
            "interpret": bool(calls & _INTERPRET_CALLS) or bool(loads & _INTERPRET_NAMES),
        }
    assert any(f["build"] for f in found.values()), "no solver module builds a CP-SAT model"
    assert any(f["solve"] for f in found.values()), "no solver module runs a CpSolver"
    return found


def test_model_construction_lives_apart_from_solving() -> None:
    mods = _modules()
    assert any(f["build"] and not f["solve"] for f in mods.values()), (
        f"every module that builds the CP-SAT model also runs the solver: {mods}"
    )
    assert any(f["solve"] and not f["build"] for f in mods.values()), (
        f"every module that runs the solver also builds the model's variables: {mods}"
    )


def test_result_interpretation_lives_apart_from_both() -> None:
    mods = _modules()
    assert any(f["interpret"] and not f["build"] and not f["solve"] for f in mods.values()), (
        f"the rule states and violations are only worked out in a module that also "
        f"builds or solves the model: {mods}"
    )
