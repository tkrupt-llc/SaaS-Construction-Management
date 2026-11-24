# Budget line history and new lines after approval (Task 7.8)

Option A plus one fix, agreed with the user on 2026-11-23.

## Goal

- each budget line shows its history: original amount, approved changes and forecast
  entries, with who, when and why;
- an approved budget can take new lines, which start at zero and are funded by a change
  request.

## Sources and market check

- **Plan v1.8, Task 7.8:** version and lock rules, reopen permission, full revision
  history and audit trail. **SaaS Conversion doc, #27:** lock rules per company.
- **Features & Flow:** complete version history and audit trail for budget revisions;
  approved change orders update the budget; who approved what and when.
- **Procore:** locks the original; Admins can unlock; snapshots; change history by cost
  code; $0 lines after locking. **Autodesk:** locks the original for good; up to five
  snapshots a day. **Buildertrend:** original and revised budget. **Northspyre:** not public.

## Decisions

- **History** comes from what is already recorded: the approval, `budget_adjustments`
  (with the approver of the change request) and forecast entries in `audit_log`.
- **New lines on an approved budget** start at zero, not while the budget is in review.
- **Snapshots** (added on the user's request the same day): a named, read-only copy of an
  approved budget's lines and totals, compared line by line with the budget now.
- **Not built:** reopening an approved budget, company lock rules. Add if
  pilots ask (developers reporting to lenders are the likeliest). Record in v1.9.

## Data and API

Migration `20261137_budget_history.sql`: `fn_add_budget_lines` accepts zero-amount lines
on an approved budget; `fn_budget_line_history`.
`GET /projects/{id}/budget/lines/{line_id}/history`, readable like the budget.

## Screens

Add lines stays on an approved budget for project editors, with tick boxes instead of
amounts. The line panel ends with a History list.
