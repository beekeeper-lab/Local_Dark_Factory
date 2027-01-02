"""Hidden tests for bean-031: an infeasible event-day report always says what to do.

Written from bean-031's criteria, which come from bean-025 run 2's pre-merge review:
with no enabled hard rule, no seat shortfall and no single lock whose removal is enough,
the report carried no recommendation at all.
"""

from __future__ import annotations

import os
import sys
from pathlib import Path
from typing import Any

WORK = Path(os.environ.get("HIDDEN_TREE", "/work"))
assert WORK.is_dir(), f"HIDDEN_TREE is not a directory: {WORK}"
_SRC = str(WORK / "src")
if _SRC not in sys.path:
    sys.path.insert(0, _SRC)


def _event(caps: dict[str, int], guests: list[str], locks: dict[str, str] | None = None) -> Any:
    import dataclasses

    from seating_planner.domain import Event, Guest, RsvpStatus, Table

    g_status = next(n for n in ("status", "rsvp_status", "rsvp") if n in {f.name for f in dataclasses.fields(Guest)})
    confirmed = RsvpStatus["CONFIRMED"]
    ev = Event(
        id="e", name="E",
        tables=[Table(id=t, name=t, capacity=c, shape=__import__("seating_planner.domain", fromlist=["TableShape"]).TableShape("round"), position=(0.0, float(i))) for i, (t, c) in enumerate(caps.items())],
        guests=[Guest(id=g, name=g, **{g_status: confirmed}) for g in guests],
        groups=[],
        rules=[],
    )
    for g, t in (locks or {}).items():
        if hasattr(ev, "lock_guest"):
            ev.lock_guest(g, t)
        else:
            ev.locks.append(__import__("seating_planner.domain", fromlist=["Lock"]).Lock(g, t))  # v3
    return ev


def _kind(name: str, fallback: str) -> str:
    """A recommendation-kind constant from solver.report, or its plain string value."""
    try:
        from seating_planner.solver import report as _rep
    except ImportError:  # v3
        try:
            from seating_planner.solver import infeasibility as _rep
        except ImportError:  # no such module: the plain kind names apply
            return fallback
        name = name.replace("KIND_", "RECOMMEND_")

    return getattr(_rep, name, fallback)


def _msg(rec: Any) -> str:
    """A recommendation's prose: `message` in the original build, `detail` in v2."""
    for name in ("message", "detail"):
        if hasattr(rec, name):
            return str(getattr(rec, name))
    return str(rec)


def _solve(ev: Any, current: dict[str, str], **kw: Any) -> Any:
    import inspect

    from seating_planner import solver

    fn = getattr(solver, "solve_event", None) or getattr(solver, "solve_hard", None) or solver.solve
    params = inspect.signature(fn).parameters
    aliases = {"current": "current_assignments", "movement_limit": "move_limit", "unlocked": "unlocked_guest_ids" if "unlocked_guest_ids" in params else "unlocked_guests"}  # v3
    args: dict[str, Any] = {"mode": "event_day", "current": current, **kw}
    out: dict[str, Any] = {}
    for k, v in args.items():
        name = k if k in params else aliases.get(k, k)
        if name in ("unlocked_guest_ids", "unlocked_guests") and v is not None:
            v = frozenset(v)
        if name == "seed" and name not in params and "config" in params:
            out["config"] = solver.SolverConfig(seed=v)
            continue
        out[name] = v
    return fn(ev, **out)


def _why(result: Any) -> Any:
    return result.infeasibility_report if hasattr(result, "infeasibility_report") else result.infeasibility  # v3


def _report(ev: Any, current: dict[str, str]) -> Any:
    result = _solve(ev, current)
    report = result.infeasibility_report if hasattr(result, "infeasibility_report") else result.infeasibility
    assert report is not None, "this event cannot be seated as pinned"
    return report


def _kinds(report: Any) -> set[str]:
    return {r.kind for r in report.recommendations}


def _three_locked_to_one_free_seat() -> tuple[Any, dict[str, str]]:
    # t-1 holds 2 and the chart puts g-0 there; g-1, g-2 and g-3 are new and all locked
    # to t-1. Any one unlock still leaves two guests for one seat.
    ev = _event({"t-1": 2, "t-2": 4}, ["g-0", "g-1", "g-2", "g-3"],
                locks={"g-1": "t-1", "g-2": "t-1", "g-3": "t-1"})
    return ev, {"g-0": "t-1"}


def _chart_overfills_a_table() -> tuple[Any, dict[str, str]]:
    # The chart seats three guests at a two-seat table; there are seats elsewhere.
    ev = _event({"t-1": 2, "t-2": 4}, ["g-0", "g-1", "g-2"])
    return ev, {"g-0": "t-1", "g-1": "t-1", "g-2": "t-1"}


def test_infeasible_event_day_always_advises() -> None:
    for ev, current in (_three_locked_to_one_free_seat(), _chart_overfills_a_table()):
        report = _report(ev, current)
        assert report.recommendations, "an infeasible report must say what to do"


def test_locks_that_overfill_a_table_are_named() -> None:
    KIND_CHANGE_HARD_RULE = _kind("KIND_CHANGE_HARD_RULE", "change_hard_rule")
    KIND_UNLOCK = _kind("KIND_UNLOCK", "unlock")

    report = _report(*_three_locked_to_one_free_seat())
    unlocks = [r for r in report.recommendations if r.kind == KIND_UNLOCK]
    assert unlocks, f"unlocking is the remedy: {report.recommendations}"
    text = " ".join(_msg(r) for r in unlocks)
    for guest in ("g-1", "g-2", "g-3"):
        assert guest in text, f"{guest} is one of the locks filling t-1: {text}"
    assert KIND_CHANGE_HARD_RULE not in _kinds(report), "the event has no hard rule"


def test_a_chart_that_overfills_a_table_asks_for_capacity() -> None:
    KIND_ADD_CAPACITY = _kind("KIND_ADD_CAPACITY", "add_capacity")
    KIND_ADD_TABLE = _kind("KIND_ADD_TABLE", "add_table")
    KIND_CHANGE_HARD_RULE = _kind("KIND_CHANGE_HARD_RULE", "change_hard_rule")

    report = _report(*_chart_overfills_a_table())
    kinds = _kinds(report)
    assert kinds & {KIND_ADD_CAPACITY, KIND_ADD_TABLE}, f"the table needs room: {report.recommendations}"
    capacity = [r for r in report.recommendations if r.kind in (KIND_ADD_CAPACITY, KIND_ADD_TABLE)]
    assert any("t-1" in _msg(r) for r in capacity), f"name the overfilled table: {capacity}"
    assert KIND_CHANGE_HARD_RULE not in kinds, "the event has no hard rule"


# ac5 (added 2026-10-06, from run 1's pre-merge review): fallback advice is checked
# before it is given. Run 1 advised unlocking a guest when the chart itself overfilled
# the table, capacity at a table no extra seat could help, and capacity where the
# unlocks alone were enough. Each case below is solved again with the advice applied.

import re  # noqa: E402

_CASES: dict[str, tuple[dict[str, int], int, dict[str, str], dict[str, str], set[str]]] = {
    # chart puts 3 at a 2-seat t-1 and a new guest is locked there too
    "chart-overfill-plus-lock": ({"t-1": 2, "t-2": 4}, 4, {"g-3": "t-1"},
                                 {"g-0": "t-1", "g-1": "t-1", "g-2": "t-1"}, set()),
    # two chart guests at t-1 are locked to an empty one-seat t-2
    "locks-contradict-chart": ({"t-1": 2, "t-2": 1, "t-3": 2}, 2, {"g-0": "t-2", "g-1": "t-2"},
                               {"g-0": "t-1", "g-1": "t-1"}, set()),
    # t-1 is overfilled only if g-2 is counted, and g-2 is unlocked; two contradictions elsewhere
    "unlocked-guest-is-free": ({"t-1": 2, "t-2": 4, "t-3": 4}, 5, {"g-3": "t-3", "g-4": "t-3"},
                               {"g-0": "t-1", "g-1": "t-1", "g-2": "t-1", "g-3": "t-2", "g-4": "t-2"},
                               {"g-2"}),
    # locks overfill two tables at once
    "locks-overfill-two-tables": ({"t-1": 1, "t-2": 1, "t-3": 6}, 6,
                                  {"g-2": "t-1", "g-3": "t-1", "g-4": "t-2", "g-5": "t-2"},
                                  {"g-0": "t-1", "g-1": "t-2"}, set()),
}


def _build(caps: dict[str, int], n: int, locks: dict[str, str]) -> Any:
    return _event(caps, [f"g-{i}" for i in range(n)], locks)


def _solve_case(caps: dict[str, int], n: int, locks: dict[str, str], current: dict[str, str],
                unlocked: set[str]) -> Any:
    return _solve(_build(caps, n, locks), current, unlocked=unlocked)


def _named(pattern: str, recs: list[Any]) -> set[str]:
    return {m for r in recs for m in re.findall(pattern, _msg(r))}


def test_every_fallback_recommendation_restores_feasibility() -> None:
    KIND_ADD_CAPACITY = _kind("KIND_ADD_CAPACITY", "add_capacity")
    KIND_ADD_TABLE = _kind("KIND_ADD_TABLE", "add_table")
    KIND_UNLOCK = _kind("KIND_UNLOCK", "unlock")

    for name, (caps, n, locks, current, unlocked) in _CASES.items():
        report = _why(_solve_case(caps, n, locks, current, unlocked))
        assert report is not None, f"{name}: the case must be infeasible as given"
        assert report.recommendations, f"{name}: an infeasible report must say what to do"
        unlocks = [r for r in report.recommendations if r.kind == KIND_UNLOCK]
        if unlocks:
            guests = _named(r"\bg-\d+\b", unlocks)
            freed = {g: t for g, t in locks.items() if g not in guests}
            after = _solve_case(caps, n, freed, current, unlocked)
            assert _why(after) is None, (
                f"{name}: unlocking {sorted(guests)} as advised leaves it infeasible: {unlocks}")
        capacity = [r for r in report.recommendations if r.kind in (KIND_ADD_CAPACITY, KIND_ADD_TABLE)]
        tables = _named(r"\bt-\d+\b", capacity)
        if tables:
            roomier = {t: c + 10 if t in tables else c for t, c in caps.items()}
            after = _solve_case(roomier, n, locks, current, unlocked)
            assert _why(after) is None, (
                f"{name}: more seats at {sorted(tables)} as advised leaves it infeasible: {capacity}")


def test_a_chart_overfill_with_a_lock_still_asks_for_capacity() -> None:
    KIND_ADD_CAPACITY = _kind("KIND_ADD_CAPACITY", "add_capacity")
    KIND_ADD_TABLE = _kind("KIND_ADD_TABLE", "add_table")

    report = _why(_solve_case(*_CASES["chart-overfill-plus-lock"]))
    capacity = [r for r in report.recommendations if r.kind in (KIND_ADD_CAPACITY, KIND_ADD_TABLE)]
    assert "t-1" in _named(r"\bt-\d+\b", capacity), f"the chart overfills t-1: {report.recommendations}"


def test_capacity_is_not_advised_when_the_unlocks_alone_suffice() -> None:
    KIND_ADD_CAPACITY = _kind("KIND_ADD_CAPACITY", "add_capacity")
    KIND_ADD_TABLE = _kind("KIND_ADD_TABLE", "add_table")

    for name in ("locks-contradict-chart", "unlocked-guest-is-free"):
        report = _why(_solve_case(*_CASES[name]))
        # v3 adds a table-less "add a table" line to reports from before this bean,
        # which the bean leaves unchanged: capacity advice is what names a table.
        capacity = [r for r in report.recommendations
                    if r.kind in (KIND_ADD_CAPACITY, KIND_ADD_TABLE) and re.search(r"\bt-\d+\b", _msg(r))]
        assert not capacity, (
            f"{name}: unlocking alone restores it, so capacity is not the remedy: {report.recommendations}")
