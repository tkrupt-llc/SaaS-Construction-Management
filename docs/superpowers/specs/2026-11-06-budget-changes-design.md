# Budget change requests (Task 7.10, first part)

Option D, agreed on 2026-11-06: one change request for every change to an approved
budget. Direct transfers (part of Task 7.7) are not built; budget control modes move
to Phase 8, when contracts exist for them to act on. Record both in v1.9.

## Goal

- a project editor requests a change to an approved budget and says where the money
  comes from;
- the request goes through the approval engine;
- approval updates the budget through `budget_adjustments`, and the history stays.

## Sources and market check

- **Features & Flow:** create change requests (client instructions, variations);
  approve them and update the budget automatically; log who approved what and when.
- **Plan v1.8, Task 7.10:** sources of change; approval chain; a funding choice of
  transfer, contingency, additional funding, scope reduction or executive approval.
- **Buildertrend, RedTeam Go, Projectmates:** change orders move money, including out
  of contingency. **Procore, Autodesk, Ingenious:** also have a direct move.
  **Northspyre:** says it reallocates funds; steps are not public.

## Decisions

- **One request changes one line.** It adds an amount to a line, funded from another
  line, a contingency line or additional funding. The first two keep the project total
  flat; additional funding raises it.
- **Contingency** is a mark on a budget line, set by a project editor at any time.
- **Who:** whoever can edit the project requests it; the whole project team reads it.
- **Approval:** a new process, `budget_change`, with one Admin step by default.
  Approved applies the change. Rejected or withdrawn changes nothing.
- **A funding line** must hold the amount when requested. The adjustment rules check
  it again on approval, because another request may have used it.
- **Schedule impact** is recorded in days and changes nothing yet.

## Data

Migration `20261131_budget_changes.sql`: `budget_changes`, `budget_lines.is_contingency`,
`fn_request_budget_change`, `fn_budget_changes`, `fn_set_budget_line_contingency`, the
finish hook, and contingency left in `fn_budget_detail`.

## API

`GET` and `POST /projects/{id}/budget/changes`;
`PUT /projects/{id}/budget/lines/{line_id}/contingency`. Decisions and withdrawing use
the approval routes.

## Screens

The Budget tab: a Budget changes card with Request a change, a side panel for the form,
and a list with number, title, from, to, amount and status. A contingency mark in the
line panel, and Contingency left above the table.

## Later

- Applying a change to a contract, vendor-submitted cost (Task 8.12).
- Scope reduction, several lines on one request, a shortcut for small moves.
- Budget control modes and transfer rules (Phase 8).
