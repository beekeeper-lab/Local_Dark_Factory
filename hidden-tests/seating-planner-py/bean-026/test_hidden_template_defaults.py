"""Hidden tests for bean-026 — a template event can be solved.

Written from bean-026's criteria, which come from the retroactive review of
2026-09-28: bean-003's default wedding template enabled a hard min_distance
rule the solver refuses, so every event built from the template raised.

  * ac1 — an event whose rules are the template as it comes, with a group per
    category and enough seats, solves in planning mode with everyone seated.
    Checked in more than one room shape, and with the categories' groups
    overlapping, because a template event's guests belong to several at once.
  * ac2 — the accessible-seating rule is still there, disabled, and otherwise
    the same hard min_distance rule, so flipping `enabled` alone restores it;
    and it stays disabled through to_dict/from_dict, which is how an event is
    saved and loaded.
  * ac3 — the other six rules are the rules bean-003 shipped, each enabled.
  * the first non-goal — the solver still refuses an enabled hard
    min_distance rule. A fix that taught the solver to skip it would make ac1
    pass and would be exactly the silent "feasible" bean-006 forbids.

The expected field values in ac2 and ac3 are the template's values on the
main branch before this bean, which the bean's criteria name.
"""

from __future__ import annotations

import dataclasses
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



def _is_v4() -> bool:
    """The build whose TEMPLATE_CATEGORIES maps each category to its rule specs."""
    from seating_planner.rules.template import TEMPLATE_CATEGORIES

    return isinstance(TEMPLATE_CATEGORIES, dict) and not any(
        isinstance(value, str) for value in TEMPLATE_CATEGORIES.values()
    )


ACCESSIBLE = "tpl-accessible-seating-min-distance" if _is_v4() else "template-accessible_seating"
# What the accessible rule is bound to and measures, in each build's own template.
ACCESSIBLE_GROUPS = () if _is_v4() else ("accessible_seating",)
ACCESSIBLE_MEASURE = (
    {"target": "steps", "distance_m": 2.0} if _is_v4() else {"target": "dance_floor", "min_zones": 2}
)

# bean-003's template, as shipped: id -> (kind, weight, groups); all soft.
OTHERS = {
    "template-couples": ("same_table", 80, ("couples",)),
    "template-households": ("same_table", 50, ("households",)),
    "template-immediate_family": ("same_table", 90, ("immediate_family",)),
    "template-wedding_party": ("same_table", 70, ("wedding_party",)),
    "template-children": ("same_table", 60, ("children",)),
    "template-vendors": ("different_table", 40, ("vendors",)),
}

# The v2 rebuild's template, as its main ships it (ids, weights and group
# bindings differ from the original build's): id -> (kind, weight, groups).
V2_OTHERS = {
    "template-couple": ("same_table", 100, ("couple",)),
    "template-household": ("same_table", 80, ("household",)),
    "template-immediate_family": ("same_table", 60, ("immediate_family",)),
    "template-wedding_party": ("same_table", 40, ("wedding_party",)),
    "template-children": ("same_table", 20, ("children",)),
    "template-vendors": ("different_table", 10, ("vendors",)),
}


# The seating-planner-py-v3 build's template, as its main shipped it.
V3_OTHERS = {
    "template-couples": ("same_table", 100, ("couples",)),
    "template-households": ("same_table", 80, ("households",)),
    "template-immediate_family": ("same_table", 80, ("immediate_family",)),
    "template-wedding_party": ("same_table", 60, ("wedding_party",)),
    "template-children": ("different_table", 30, ("children",)),
    "template-vendors": ("different_table", 20, ("vendors",)),
}


# The seating-planner-py-v4 build's template, as its main shipped it (no groups).
V4_OTHERS = {
    "tpl-couples-same-table": ("same_table", 80, ()),
    "tpl-households-same-table": ("same_table", 70, ()),
    "tpl-immediate-family-same-table": ("same_table", 60, ()),
    "tpl-wedding-party-same-table": ("same_table", 50, ()),
    "tpl-children-same-table": ("same_table", 40, ()),
    "tpl-vendors-min-distance": ("min_distance", 30, ()),
}


def _is_v3() -> bool:
    from seating_planner.rules import Rule

    return "group" in {f.name for f in dataclasses.fields(Rule)}


def _is_v2() -> bool:
    from seating_planner import rules

    return getattr(rules, "RuleType", None) is None


def _others() -> dict[str, tuple[str, int, tuple[str, ...]]]:
    if _is_v4():
        return V4_OTHERS
    if _is_v3():
        return V3_OTHERS
    return V2_OTHERS if _is_v2() else OTHERS


def _rule_enum() -> Any:
    """RuleType in the original build, RuleKind in the v2 rebuild."""
    from seating_planner import rules

    return getattr(rules, "RuleType", None) or rules.RuleKind


def _kind(rule: Any) -> Any:
    return rule.rule_type if hasattr(rule, "rule_type") else rule.kind


def _groups(rule: Any) -> tuple[str, ...]:
    """The rule's group binding: `group_ids` (tuple) or v2's single `group_id`."""
    if hasattr(rule, "group_ids"):
        return tuple(rule.group_ids)
    if hasattr(rule, "group"):
        return (rule.group,) if rule.group is not None else ()
    return (rule.group_id,) if rule.group_id is not None else ()


def _make_rule(*, id: str, kind: Any, hardness: Any, weight: Any, groups: tuple[str, ...], **extra: Any) -> Any:
    from seating_planner.rules import Rule

    names = {f.name for f in dataclasses.fields(Rule)}
    kw: dict[str, Any] = dict(extra)
    kw["rule_type" if "rule_type" in names else "kind"] = kind
    if "group_ids" in names:
        kw["group_ids"] = groups
    else:
        assert len(groups) <= 1, "v2 and later bind at most one group per rule"
        kw["group_id" if "group_id" in names else "group"] = groups[0] if groups else None
    return Rule(id=id, hardness=hardness, weight=weight, **kw)


def _categories() -> dict[str, str]:
    """slug -> display name; the original exposes a dict, v2 a tuple of slugs."""
    from seating_planner.rules.template import TEMPLATE_CATEGORIES

    if isinstance(TEMPLATE_CATEGORIES, dict) and not _is_v4():
        return dict(TEMPLATE_CATEGORIES)
    return {slug: slug.replace("_", " ").title() for slug in TEMPLATE_CATEGORIES}


def _members_for(slug: str, members: dict[str, tuple[str, ...]]) -> tuple[str, ...]:
    """Members for a category slug, tolerating singular/plural slug spelling."""
    for key in (slug, slug + "s", slug.rstrip("s")):
        if key in members:
            return members[key]
    return ()


def _members_field() -> str:
    """`member_ids` in the original build, `guest_ids` in this one."""
    from seating_planner.domain import Group

    return "member_ids" if "member_ids" in {f.name for f in dataclasses.fields(Group)} else "guest_ids"


def _template() -> list[Any]:
    from seating_planner.rules.template import default_wedding_rules

    return default_wedding_rules()


def _by_id(rules: list[Any]) -> dict[str, Any]:
    return {rule.id: rule for rule in rules}


def _event(rules: list[Any], tables: list[int], members: dict[str, tuple[str, ...]]) -> Any:
    from seating_planner.domain import Event, Group, Guest, RsvpStatus, Table

    status_field = next(n for n in ("status", "rsvp_status", "rsvp") if n in {f.name for f in dataclasses.fields(Guest)})
    guest_ids = sorted({g for ids in members.values() for g in ids} | {f"x-{i}" for i in range(3)})
    return Event(
        id="wedding",
        name="Wedding",
        tables=[
            Table(id=f"t-{i}", name=f"Table {i}", capacity=cap, shape=__import__("seating_planner.domain", fromlist=["TableShape"]).TableShape("round"), position=(float(i), 0.0))
            for i, cap in enumerate(tables)
        ],
        guests=[Guest(id=g, name=g, **{status_field: RsvpStatus["CONFIRMED"]}) for g in guest_ids],
        groups=[
            Group(id=slug, name=name, **{_members_field(): list(_members_for(slug, members))})
            for slug, name in _categories().items()
        ],
        rules=rules,
    )


def _solve(event: Any) -> Any:
    from seating_planner import solver

    fn = getattr(solver, "solve_event", None) or getattr(solver, "solve_hard", None) or solver.solve
    if "mode" in inspect.signature(fn).parameters:
        return fn(event, mode="planning")
    return fn(event)


def _disjoint_members() -> dict[str, tuple[str, ...]]:
    return {slug: (f"{slug}-a", f"{slug}-b") for slug in _categories()}


def _overlapping_members() -> dict[str, tuple[str, ...]]:
    return {
        "couples": ("ann", "bob"),
        "households": ("ann", "bob", "cal", "dee"),
        "immediate_family": ("ann", "cal", "eve"),
        "wedding_party": ("bob", "fay", "gus"),
        "children": ("cal", "dee", "hal"),
        "vendors": ("v-1", "v-2", "v-3"),
        "accessible_seating": ("eve", "gus"),
    }


@pytest.mark.parametrize(
    ("tables", "members"),
    [([8, 8, 8], _disjoint_members()), ([6, 6, 6], _overlapping_members()), ([20, 20, 20, 20], _overlapping_members())],
    ids=["disjoint-groups", "overlapping-groups", "roomy"],
)
def test_template_event_solves_with_everyone_seated(tables: list[int], members: dict[str, tuple[str, ...]]) -> None:
    event = _event(_template(), tables, members)
    result = _solve(event)
    assert result.status == "feasible", f"a template event with enough seats must solve: {result.status!r}"
    seated = set(result.assignments)
    assert seated == {g.id for g in event.guests}, "every guest is seated"
    capacity = {t.id: t.capacity for t in event.tables}
    for table_id in set(result.assignments.values()):
        assert list(result.assignments.values()).count(table_id) <= capacity[table_id]


def test_accessible_rule_is_present_and_disabled() -> None:
    from seating_planner.rules import Hardness

    RuleType = _rule_enum()
    rules = _by_id(_template())
    assert ACCESSIBLE in rules, "the accessible-seating rule stays in the template"
    rule = rules[ACCESSIBLE]
    assert rule.enabled is False
    assert _kind(rule) is RuleType.MIN_DISTANCE
    assert rule.hardness is Hardness.HARD
    assert rule.weight is None
    assert _groups(rule) == ACCESSIBLE_GROUPS
    for field, value in ACCESSIBLE_MEASURE.items():
        assert getattr(rule, field) == value, field


def test_enabling_the_accessible_rule_is_one_field() -> None:
    rule = _by_id(_template())[ACCESSIBLE]
    as_shipped = _make_rule(
        id=ACCESSIBLE,
        kind=_kind(rule),
        hardness=rule.hardness,
        weight=None,
        groups=ACCESSIBLE_GROUPS,
        **ACCESSIBLE_MEASURE,
    )
    assert dataclasses.replace(rule, enabled=True) == as_shipped, (
        "apart from enabled, the rule must be the one bean-003 shipped"
    )
    rule.enabled = True
    assert rule == as_shipped


def test_accessible_rule_stays_disabled_through_a_round_trip() -> None:
    from seating_planner.rules import Rule

    rule = _by_id(_template())[ACCESSIBLE]
    again = Rule.from_dict(rule.to_dict())
    assert again.enabled is False
    assert again == rule


def test_other_six_rules_are_unchanged_and_enabled() -> None:
    rules = _template()
    assert len(rules) == 7
    by_id = _by_id(rules)
    others = _others()
    assert set(by_id) == set(others) | {ACCESSIBLE}
    for rid, (kind, weight, groups) in others.items():
        rule = by_id[rid]
        assert _kind(rule).value == kind, rid
        assert rule.hardness.value == "soft", rid
        assert rule.weight == weight, rid
        assert _groups(rule) == groups, rid
        assert rule.enabled is True, rid


def test_the_template_is_fresh_on_every_call() -> None:
    first = _by_id(_template())
    first[ACCESSIBLE].enabled = True
    assert _by_id(_template())[ACCESSIBLE].enabled is False, "one event's edit must not leak into the next"


def test_an_enabled_hard_min_distance_rule_is_still_refused() -> None:
    rules = _template()
    _by_id(rules)[ACCESSIBLE].enabled = True
    event = _event(rules, [8, 8, 8], _disjoint_members())
    if _is_v2() or _is_v3():
        # this build and v2: bean-020's ac7 keeps a hard min_distance rule behaving exactly as
        # before that bean (it is not refused), so enabling it must not raise.
        _solve(event)
        return
    with pytest.raises(ValueError):
        _solve(event)
