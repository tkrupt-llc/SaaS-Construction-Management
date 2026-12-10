# Funding plan

System Flow doc step 3: where a project's money comes from, when it arrives, and whether there is enough each month. It is a Funding tab on the project.

## Decisions

- **Sources** are the doc's eight types, each with an amount, an optional interest rate (for reference) and a status: proposed, committed or closed.
- **Payments in** are planned by month against a source, optionally for a project phase, and marked received. They cannot add up to more than the source.
- **Other money** is sales, rental and other income, loan repayments, and costs paid outside contracts (land, for example). Each is planned, then marked as received or paid.
- **The gap** is the project's forecast cost less every source. Before a budget is approved, the draft budget is used.
- **The monthly forecast** is opening cash + funding + income − costs − repayments = closing cash.
  - Past costs are payments made. Future costs are approved invoices by due date, unfinished milestones by due date, and planned outside costs.
  - The rest of the forecast cost is spread evenly to the project's planned end date. Without an end date it is left out, and the tab says so.
  - Planned money whose month has passed counts in this month until it is marked done, and is listed as late.
- **The tab points out** the funding gap, the first month cash runs out and the lowest point, late money, loan money due in the next three months, and the month with the highest costs.
- **Who sees it:** people who can see the project and either edit it, see all projects or manage payments. Project editors and payment managers change it. A closed project is read-only.
- **From feasibility:** a converted project with no sources offers its estimated equity and debt as the first two.
- Records are never erased: sources are archived, payments in are cancelled and other money is voided.

## Approaches considered

- **Full step 3 on the project.** Chosen.
- **Sources and payments in only.** Rejected: without income and repayments, a developer selling during construction would look short of cash.
- **Sources assigned to budget lines (Northspyre).** Left out: lenders' line-by-line rules matter only on complex deals.
