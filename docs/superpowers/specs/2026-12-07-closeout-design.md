# Closeout (Task 10.3) — design

Agreed 2026-12-07. Follows the Financial Arm document (module 7 and flow step 8): close each contract,
lock the project's final account, compare final cost with the budget. Plus the lien-waiver payment gate
from the system analysis. Punch lists, closeout document lists and owner acceptance from the old schema
are left out until pilots ask. Comparing with the original estimate and saving costs to a cost library
need Phase 6 and move to Task 10.4.

## Contract closeout

- **Final lien waiver.** On a signed contract, the team uploads the vendor's final lien waiver (PDF or image).
  It is stored on the contract's closeout record. A retention release cannot be paid until it is on file.
- **Close contract** (same people who edit contracts). Allowed when:
  - the contract is signed;
  - no invoice is in review, on hold or sent back;
  - every approved invoice is paid in full;
  - all retention held has been released and paid;
  - no change order is waiting for a decision;
  - the final lien waiver is on file.
- Closing records who and when, the final amount (billed), and the defect-liability end date
  (close date + the contract's warranty months). The contract's status becomes `completed` ("Closed").
- A closed contract takes no new invoices, milestones or change orders (those already need a signed
  contract). It still counts on the budget, and the vendor's link still opens it, read-only.

## Project closeout

- **Close project** (project managers). Allowed when:
  - every contract is closed or void (none signed-and-open, none in draft);
  - no approval request on the project is still in progress;
  - no bid package is open for bids.
- The team enters the substantial completion date. The project becomes `completed` and read-only:
  budgets, budget changes, bid packages, contracts, phases, work breakdown, schedule tasks and project
  documents can no longer change.
- **Final account**, locked at close and stored with the project:
  - by cost code: original budget, final budget, committed, final cost, paid, over/under final budget;
  - by vendor and contract: original contract, final contract, final cost, on budget or over;
  - totals.

## Screens

- Contract page: a Closeout card on Details (lien waiver upload and link, the checks with ticks,
  Close contract). The "Next:" banner points to it once everything is paid. Status chip "Closed".
- Payments: "Record payment" on a retention release says the lien waiver is missing, with the reason.
- Project page: a Closeout tab with the checks and Close project; once closed, the final account tables.
