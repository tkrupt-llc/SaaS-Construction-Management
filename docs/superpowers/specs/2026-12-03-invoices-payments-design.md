# Phase 9, option B: milestones, invoices and payments

Agreed with the user on 2026-12-03 after researching Northspyre, Procore, Autodesk and Buildertrend. It is the lean Procore-style flow plus milestones, about 80 hours instead of the plan's 153. The original schema's empty `milestones`, `invoices` and `payments` tables are reused.

## The flow
Signed contract → (milestones done) → vendor invoices against the contract's lines → approval → ready to pay → paid → retention released at the end.

## In
1. **Vendor link** (≈6h). When a contract is signed, the vendor's primary contact is emailed a personal link (no account), like the bid link. It shows the contract (amount, lines, change orders, files, retention, payment terms), their invoices and payments, and is where they submit invoices. The team can resend it. It works until the contract is void or closed.
2. **Milestones on contract lines** (≈10h). Optional. On a signed contract, the team splits a line into milestones, each a name, a due date and an amount (together at most the line). The PM marks a milestone **Done**, which makes its amount billable. A line with milestones can be billed only up to its done milestones; a line without them, up to its amount.
3. **Invoices** (≈16h). The vendor enters, per contract line, the amount for this invoice (or % complete to date, which converts). Approved change order amounts are billable on their lines. The form shows billed to date and balance to finish per line. The app works out retention (the contract's rate), and payable = billed − retention + tax. The vendor adds invoice number, date, optional tax, the invoice PDF and notes. The team can enter an invoice for the vendor too.
   Checks: invoice number unique per vendor; at least one line; no line billed past what is billable; one invoice under review per contract at a time; PDF attached; contract signed.
   Due date = invoice date + the contract's payment terms.
4. **Review** (≈8h). Invoices run through the approval engine (process `invoice`, amount bands, default chain Admin approval; a company can configure PM → cost control → finance as steps). The approver sees the contract, lines, billed to date, budget and milestones. Approve, or reject with a reason; the vendor is emailed and can submit a corrected invoice. No partial approval.
5. **Payments** (≈10h). A **Payments** list shows approved invoices to pay, with vendor, amount, due date and overdue. Someone with the new permission `payments.manage` marks a payment: date, amount (partial allowed), method, reference, optional proof file. Statuses: Approved → Partially paid → Paid. The vendor is emailed a payment notice. **A vendor with expired insurance cannot be paid** until it is updated.
6. **Retention release** (≈5h). When the work is finished, the team requests release of the retention held on a contract (all of it). It goes through the approval engine (process `retention_release`), then appears to pay like an invoice.
7. **Budget** (≈6h). Approved invoices count as **approved cost** and payments as **paid cost** on the budget lines (the view's existing columns), on the Budget tab and the By bid package card. A contract shows billed, retained, paid and remaining.
8. **Export** (≈4h). Approved invoices and payments download as CSV for QuickBooks or other accounting.
9. **Home widgets and emails** (≈5h). Invoices waiting for your approval, and payments due this week. Emails: invoice received, approved, rejected, paid.
10. **Phase tests** (≈10h). Money rules (retention, milestone limits, partial payments, release), the full contract-to-payment flow, permissions and cross-tenant.

## Out (wait for pilots)
Daily progress reports, inspections and defects, a milestone certification chain, advances and recoveries, lien waivers (Phase 13), billing periods, partial approval, stored materials, bank account checks, live QuickBooks or Xero sync, paying inside the app.
