"""Fill in arguments this suite leaves out and the build under test requires.

The suites build guests from an id, a name and an RSVP, and solve without a time
limit. Some builds give the other arguments defaults; others, as their beans
allow, require them. This supplies a default only where the build has none. An
argument a test does pass is untouched, and no assertion depends on this.
"""

import dataclasses
import inspect
import os
import sys
from pathlib import Path

_SRC = str(Path(os.environ.get("HIDDEN_TREE", "/work")) / "src")
if _SRC not in sys.path:
    sys.path.insert(0, _SRC)

from seating_planner import domain, solver  # noqa: E402

_GUEST = {"household": "", "reserved_seat": False}

_names = [f.name for f in dataclasses.fields(domain.Guest) if f.init]
_init = domain.Guest.__init__
_given = len(_init.__defaults__ or ())
_required = _names[: len(_names) - _given]
_fill: list[object] = []
while _required and _required[-1] in _GUEST:
    _fill.insert(0, _GUEST[_required.pop()])
if _fill:
    _init.__defaults__ = (*_fill, *(_init.__defaults__ or ()))

_solve = getattr(solver, "solve", None)
if inspect.isfunction(_solve):
    _limit = inspect.signature(_solve).parameters.get("time_limit_s")
    if _limit is not None and _limit.default is inspect.Parameter.empty:
        _solve.__kwdefaults__ = {**(_solve.__kwdefaults__ or {}), "time_limit_s": 10.0}
