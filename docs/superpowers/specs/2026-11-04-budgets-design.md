# Project budgets (Task 7.5)

Phase 7, fifth task (7.3 built, 7.4 needed no code). The first feature that uses
cost codes, the work breakdown and cost types together. Design agreed on
2026-11-04.

## Goal

- a project editor builds a budget from cost codes, adding detail only where needed;
- the budget goes through the approval engine; approval freezes the original amounts
  and shows the budget to the project team;
- each line shows budget, committed, paid, forecast, remaining and variance, so later
  phases fill figures that already have a place;
- the home page shows budget health across the projects a person can see.

## Sources and market check

- **Plan v1.8, Task 7.5:** start empty and link to an estimate later; baseline by
  cost category, cost code, phase and bid package; publish to the team; each line
  holds original, approved and revised budget, committed, approved, paid and forecast
  cost, remaining budget and variance; a budget health widget for the home page.
- **Financial Arm doc:** "create budget by cost code and package"; "freeze Approved
  Budget baseline"; "publish budget to project team".
- **Approval processes agreed 2026-10-30:** budget approval moves onto the engine and
  starts retiring `approval_tiers`.
- **Northspyre:** budget line items with drill-down and contingency tracking; line
  structure and approval are not public.
- **Procore:** budget code (sub job, cost code, cost type); lock the budget when the
  original is final; later changes are recorded separately.
- **Autodesk:** code segments per project; a locked original budget; a budget import
  template.
- **User reviews** (mostly older, seen as search summaries): Procore's budget is too
  rigid for some and not simple enough for others, and budget imports are a learning
  curve; Northspyre's budget tracking is praised, and one 2021 review wanted more
  detail than high-level lines.

## Decisions

- **A budget line** needs a cost code. Phase, work breakdown item, cost type and
  description are optional. The same combination cannot repeat on a budget, so one
  code can have several lines with different detail. This differs from Plan v1.8,
  which names phase without saying optional; record it in v1.9.
- **Cost category** is the top-level cost code, used for grouping.
- **One budget per project**, created when the editor starts it. It may start empty.
- **Editing:** whoever can edit the project creates, edits and submits a draft.
- **Reading:** project editors see a draft; the whole project team sees an approved
  budget. A budget under review counts as a draft.
- **Approval:** a new process, `budget`, with an amount (the budget total) and one
  Admin step by default, changed under Approval rules like the others. Approved: the
  budget is approved and frozen. Rejected or withdrawn: it stays a draft and can be
  resubmitted. It cannot be edited while under review.
- **Hours:** 14, against the planned 12, for the engine link and optional detail.

## Data

Migration `20261129_budgets.sql`. `budgets`, `budget_lines` and `budget_adjustments`
exist (schema v4.6) with no screens or API yet.

| Change | Detail |
|---|---|
| `budget_lines` (added) | `phase_id`, `wbs_item_id`, `cost_type_id`, all optional |
| `budget_lines` (replaced) | `uq_budget_lines_code` becomes a unique index on budget, code, phase, work breakdown item and cost type, with blanks treated as equal |
| `budget_lines` (rules) | Phase and work breakdown item must belong to the budget's project; every reference must be in the same organization; a turned-off item or type cannot be used on a new line |
| `approval_processes` | New `budget` process, with `on_finish` set to a function that approves the budget |
| `fn_approve_budget` | No longer reachable from the backend; the finish hook approves instead |
| `fn_cost_type_in_use`, `fn_wbs_item_in_use` | Now answer from budget lines |

`v_budget_line_status` stays as it is; the budget read joins it to the lines for the
new detail. Existing rules stay: a line's original amount freezes on approval, and lines of an
approved budget cannot be deleted.

## API

All routes are under `/projects/{id}`. 404 when the project is not visible, 403 when
the caller may not change it, 409 when the budget's state refuses the change.

| Route | Who | What |
|---|---|---|
| `GET /budget` | can see the project | The budget, its lines and totals. A draft returns only to editors; others get `budget: null` |
| `POST /budget` | can edit the project | Start the budget |
| `POST /budget/lines` | can edit the project | Add one or more lines |
| `PATCH /budget/lines/{id}`, `DELETE /budget/lines/{id}` | can edit the project | Change or remove a draft line |
| `POST /budget/submit` | can edit the project | Submit for approval; needs at least one line and a total above zero |

Decisions and withdrawing use the existing approval routes. The home widget reads
`GET /budget-health`: any member, for the projects they can see.

## Screens

- **Project page, Budget tab** (after Phases): an empty state with Start budget;
  then lines grouped by top-level cost code with subtotals and a project total.
  Columns: Budget, Committed, Paid, Forecast, Remaining, Variance. A line opens a side
  panel with its detail and the plan's other figures (original, approved, revised).
  Editors get Add lines (pick one or more codes, then amounts) and Submit for
  approval. A status chip shows Draft, In review or Approved.
- **Home page, Budget health card:** per project, total budget, percent committed and
  an Over budget badge. Hidden when no visible project has an approved budget.

## Later

- Moving money and changing an approved budget (Tasks 7.7, 7.8).
- Editing forecasts (Task 7.6); until then Forecast follows the budget.
- Bid packages on lines (Phase 8). Starting from an estimate (Phase 6).
- Tax on budget lines (when a pilot asks). Excel import (when a pilot asks; about
  3 hours, reusing the cost code import approach).

## Tests

Line rules (repeat refused, other project's phase refused, same code with different
detail allowed); frozen after approval; in-use protection; submit, approve, reject
and resubmit through the engine; editing refused under review; draft hidden from the
team and approved budget shown; every route's access, with permission-matrix and route
classification cases; figures against `v_budget_line_status`; health widget limited
to visible projects. Then the full suite, frontend build and a browser check.
