# v4 against v3, beans 001-010 (finished 2027-01-01)

Same developer model and engine (Qwen 3.8 27B Q8 on Magnitude), no judge. v4 added a last
"try to break it" task, exact public names in the beans, pytest in the worker, and made the
"plans another bean's work" check a warning.

| | v3 | v4 |
|---|---|---|
| Model minutes | 972 | 1032 |
| of which spec / build / doc | 545 / 237 / 190 | 358 / 477 / 198 |
| Blocked at first review | 8 of 10 | 9 of 10 |
| Beans with an operator fix before review | 6 | 3 |
| Stops over names | not counted per bean | 1 (bean-001) |

Targets were 4 or fewer blocked and no stops over names. Both missed.

| bean | v3 min | v4 min | break-it min | defects it fixed | v4 first review |
|---|---|---|---|---|---|
| 001 | 34.3 | 36.5 | 5 | 0 | merge |
| 002 | 85.2 | 84.5 | 17 | 0 | blocked |
| 003 | 104.2 | 100.2 | 10 | 1 | blocked |
| 004 | 95.0 | 146.8 | 24 | 1 | blocked |
| 005 | 143.8 | 69.9 | 12 | 1 | blocked |
| 006 | 123.6 | 178.0 | 93 | 4 | blocked |
| 007 | 68.8 | 82.5 | 24 | 0 | blocked |
| 008 | 101.2 | 103.8 | 14 | 1 | blocked |
| 009 | 88.1 | 95.9 | 43 | 0 (found one, dismissed it) | blocked |
| 010 | 127.5 | 133.8 | 52 | 1 | blocked |

Break-it total: 294 minutes, 9 real defects fixed. 70 of bean-006's 93 minutes are a second
attempt caused by the worker image not matching the gate (since fixed).

## Reading it

- The break-it task finds real but mostly small defects. The reviewer then found a more
  serious one in nine of ten beans. The same model that wrote the code tends to excuse
  what it finds: as the spec's choice (008), as the library's fault (009).
- Its instructions were changed after eight of the beans, so this is not a clean experiment.
- Spec time fell by a third. The fixed names are the likely cause; one run does not prove it.
- v4's reviews were not blind to everything: bean-010 needed three rounds, and the second
  blocked a defect in the operator's own fix. No other operator fix went back to a reviewer.

## Final code (main 2eccce2)

166 tests and 66 invariants pass. Hidden suites for 001-005 and 007 (the others have none):
46 pass and 4 fail, all four being checks that later beans' work has not started. GitHub's
checks have never run on v4: it cannot pull the gate image.
