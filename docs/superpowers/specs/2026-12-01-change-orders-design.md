# Change orders on contracts (Task 8.12)

Agreed 2026-12-01 (the user asked to build it straight away). Procore: a commitment change order changes a subcontract line by line; pending ones show separately and only approved ones are committed cost. MYOB keeps the original amount and records changes beside it. Northspyre's change order screens aren't public (not confirmed).

## In
- **New change order** on a **signed** contract: title, why, a + or − amount on any of the contract's budget lines, and days to add or take away. It must change something; no line may go below zero on the contract, nor the contract amount.
- It goes through the existing **Change order** approval (amount bands and chains as set in Approval rules). Approvers see the contract, vendor, before → after amount, each line's before → after against its budget, and the days.
- **Approved:** the contract amount, its lines (so committed cost on the Budget tab) and the end date change automatically. **Rejected or withdrawn:** nothing changes. Numbered per contract (CO-…).
- The contract shows the original amount, approved changes, any in approval, and the current amount, on a **Change orders** tab.
- A contract can't be voided while one of its change orders is in approval.

## Out
Changes to a draft (edit it directly), pending changes as their own Budget column, change orders not tied to a contract (owner/prime contract changes, change events), re-signing the changed contract with the vendor (later, with DocuSign), vendor-submitted change requests.

## Notes
- Reuses the original `change_orders` table (its guard keeps a change order unchanged once raised) with a new `change_order_lines`. The old direct `fn_create_change_order`/`fn_decide_change_order` are replaced by the approval.
- The approval engine calls a withdrawn request `cancelled`; 20261156 handles that.
