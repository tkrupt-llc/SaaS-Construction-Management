# Bid awards (Task 8.9 with a small 8.10)

Option B, agreed with the user on 2026-11-27.

## In
- In Compare bids, someone who runs bidding clicks **Recommend award** on a bid. A reason is needed when it is not the lowest total.
- The award goes through the approval engine (process `award`). The approver sees the package, vendor, amount against budget, line prices, the other bids, tax, exclusions, start date, notes and the reason.
- One award at a time per package. While one waits, the package cannot be cancelled.
- Approved: the package is **Awarded** and the vendor is emailed the award with the amount. If chosen (on by default), the other bidders are told they were not selected, without names or prices.
- Rejected or withdrawn: the package stays in Evaluating and another award can be requested.
- The request and the award are in the audit log.
- The unused `awards` table from the original schema, tied to tasks, now points at the bid package. It has no read policy and is read through the API.

## Out
Contracts and POs (8.11), committed cost, vendor acceptance of the award, negotiation, splitting a package between vendors, awarding without opening the bids.
