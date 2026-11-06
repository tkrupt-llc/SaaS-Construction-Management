# Budget forecasts (Task 7.6)

Phase 7, sixth task. Option A, agreed on 2026-11-06: forecast editing and formula
tests, with no separate cost ledger table. This differs from Plan v1.8; record it in
v1.9.

## Goal

- a project editor enters the expected remaining cost on an approved budget line;
- Forecast, Variance and the Over budget flag follow that figure;
- clearing the entry returns the line to the automatic figure;
- the approved budget itself does not change.

## Sources and market check

- **Plan v1.8, Task 7.6:** a ledger that posts every project event, core formulas, and
  who, when and source event on each entry.
- **Phase Decisions:** two forecast methods; committed cost plus a manual estimate to
  complete is the default, and trend-based is the second.
- **SaaS Conversion doc:** budget, committed, approved and paid stay separate; core
  formulas are the same for every company.
- **Financial Arm doc:** forecast cost to complete; never mentions a ledger.
- **Procore:** forecast = projected costs + forecast to complete, automatic or manual
  per line. **Autodesk:** projected costs + forecast adjustments. **Buildertrend:** the
  highest of budget, committed or actual per cost code. **Northspyre and JobTread:**
  formulas are not public.

## Decisions

- **No ledger table.** Figures keep coming from the source records through
  `v_budget_line_status`, so they cannot drift. Awards, invoices and payments keep
  their own records when they are built.
- **Expected remaining cost** is `budget_lines.forecast_uncommitted`: the cost of work
  not yet contracted. Empty means automatic: revised budget minus committed and
  reserved, never below zero. Zero is a real entry.
- **Who:** whoever can edit the project, on an approved budget only. A draft has no
  forecast to manage. The team reads the figure, note, name and date.
- **No approval step,** because the approved budget does not change.
- **History:** each change adds a row to `audit_log` with the old and new amounts and
  the note. The line shows only the latest entry.

## Data

Migration `20261130_budget_forecast.sql`.

| Change | Detail |
|---|---|
| `budget_lines` (added) | `forecast_note`, `forecast_updated_by`, `forecast_updated_at` |
| `fn_set_budget_forecast` | Sets or clears the entry and writes the audit row |
| `fn_budget_detail` | Adds the forecast entry, note, name and date to each line |

## API

`PUT /projects/{id}/budget/lines/{line_id}/forecast` with `{amount, note}`. A null
amount clears the entry. 404 when the project or line is not visible, 403 when the
caller may not edit the project, 409 when the budget is not approved.

## Screens

The line side panel on an approved budget. Editors get Expected remaining cost, Note,
Save forecast and Use automatic. Everyone else who can see the budget sees the note,
name and date when a manual entry exists.

## Later

- Trend-based forecasting (Task 10.1).
- A manual entry stays in place when a contract is later signed for that work, so it
  can count the same cost twice until someone updates it. Revisit in Task 8.11.
- Committed and paid formula tests need the award chain, so they arrive with Task 8.11
  and Phase 9.
- Showing forecast history on screen, if a pilot asks.

## Tests

Automatic and manual figures, zero as an entry, clearing, totals and the health flag;
revised budget through a budget adjustment; refused on a draft; line from another
budget; access for editor, team member and outsider; audit row; route classification.
Then the full suite, frontend build and a browser check.
