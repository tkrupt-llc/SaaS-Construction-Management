# Vendor bids and comparison (Task 8.6, simplified)

Option B, agreed with the user on 2026-11-25.

## In
- Through the link, a vendor prices each budget line of the package (names only, never amounts), says whether prices include tax, and may add a start date, exclusions, notes and up to 10 files. Lines may be left unpriced. A receipt is emailed, without prices.
- Until the deadline a vendor may submit again; each version is kept.
- Sealed: `bid_submissions`, `bid_line_items` and `bid_attachments` have no read policy. The team sees only that a bid arrived. After the deadline someone who runs bidding opens the bids (status `evaluating`, recorded); from then the deadline cannot move.
- Comparison, for those who run bidding: lines against budget, totals, unpriced lines, tax, start, exclusions, notes, files. The lowest is marked only between complete totals and prices that treat tax alike.
- Every submission and the opening are in the audit log, without prices.
- Follow-up, option A (2026-11-26): the team chooses per package whether vendors price each line or give one total for the whole package. With one total, vendors see the line names as the scope and enter a single price; the comparison checks it against the package budget. The choice is fixed once vendors are invited.

## Out
Quantities and unit prices (no BOQ yet), milestone pricing, alternates, adjusting bids, scoring, notifying the team of each bid. Choosing a winner is 8.9.
