# Approval request details and the budget ledger

Agreed with the user on 2026-11-25 (approval details option B, ledger option A).

## Approval details
- A request's panel shows what it is about: budget change (project, reason, source, lines, before and after, total, schedule effect), budget (total and lines), schedule baseline (dates and tasks).
- Visible to whoever may open the request, even outside the project team: approvers need it to decide.
- Before and after amounts and the schedule's tasks show only while the request is open. A budget's lines show while open and, once approved, as approved.
- `fn_approval_subject`, returned as `subject` on `GET /approvals/requests/{id}`. New processes add a branch.

## Ledger
- A read-only list on an approved budget: original lines, lines added later, and every approved change, with who asked, who approved and the total after. Line filter and CSV export.
- `fn_budget_ledger`, `GET /projects/{id}/budget/ledger`, for anyone who sees the project. Rejected requests and forecasts are not in it.

## Sources
Features & Flow asks for a complete history and audit trail of budget revisions and who approved what and when. Procore has a Change History tab; Procore and Autodesk record from, to, amount and note. Northspyre's screens are not public.

## Out
Attachments on requests; details in approval emails; contracts, invoices and payments in the ledger (after 8.11 and Phase 9); double-entry accounting.
