# Contracts from awards (8.10 small + 8.11)

Option A, agreed with the user on 2026-11-30. Procore converts an awarded bid into a subcontract or PO; JobTread turns an accepted bid into a PO whose lines sit on budget items. A Draft doesn't count on the budget (Procore); a signed contract is committed cost.

## In
- **Create contract** on an awarded package: Subcontract or Purchase order. One live contract per award; a voided one can be made again.
- **Copied:** vendor, amount (the award), title and scope from the package, and the winning bid's price on each budget line. A package priced as one total is split across its lines by revised budget (the last line takes the rounding); the split can be edited.
- **Terms:** retention % and payment terms (days) from **company defaults** (Settings → Organization → Contract defaults), editable on the contract while it's a Draft. Start and end dates.
- **Statuses:** Draft → Signed (needs the lines to add up to the amount, at least one file — the signed copy — and the date signed) → Void (with a reason). Terms are frozen once signed; the amount of a signed contract changes only through change orders (8.12).
- **Budget:** a Signed contract's lines are committed cost on their budget lines (Budget tab: Committed, Remaining, Forecast). Drafts and voided contracts don't count.
- **Screens:** a Contracts tab on the project (list), a contract page with tabs Details / Lines / Files, and on the package page "Create contract" or "Open contract".
- Who: those who run bidding on the project create and change contracts; everyone who sees the project reads them.

## Out
A second approval, a generated contract PDF and templates, amendments (8.12), payment schedule by milestone (Phase 9), e-signature, contracts without a bid, ledger entries for contracts (the ledger tracks the budget amount, which a contract doesn't change).

## Notes
- Reuses the original `contracts` and `contract_budget_allocations` tables: adds project, package link, type, title, scope; the task link becomes optional. `v_contract_financials` and allocation rules now read the contract's project. Older views that still join tasks (milestones, closeout, benchmarks) are rebuilt with Phases 9–10.
- The company's "block" budget control no longer stops contract lines: the award was approved with the budget in view; an over-budget line shows in red.

## Contract templates (8.10, option A, agreed 2026-11-30)
- A **Templates** page in the main menu (for those with the new **Manage templates** permission: Admin and Procurement Manager), with a Contracts tab. Upload the company's own subcontract and purchase order documents (Word .docx or PDF, up to 25 MB), each with a name; names are unique per type.
- On a contract's Files tab, everyone who sees the project can download the templates of its type, fill one in and sign it outside the app, then add the signed copy.
- Out: filling the template in automatically (option B), e-signature (option C), versions of a template.

## Filled-in Word templates (agreed 2026-11-30)
- A Word (.docx) template can hold placeholders such as {{vendor_name}}, {{amount}}, {{scope}}, {{retention_rate}}; the Templates page lists them. On a contract, "Download filled in" returns the template with the contract's details in their place; {{lines}} on a line of its own becomes a table of budget lines and amounts. Unknown placeholders stay as written; a paragraph with a placeholder keeps its first run's formatting. PDF templates download as they are.
- Next, as decided in the Phase Decisions doc: e-signature through one platform DocuSign account, with uploading the signed copy as the fallback.
- Starter templates (as Autodesk offers a sample per document type): a plain subcontract and purchase order with the blanks in place, built by `scripts/make_starter_templates.py` into `backend/app/starter_templates/`. On the Templates page they can be downloaded or added to the company's templates in one click; nothing is loaded automatically. Each says to have a lawyer review it first. The plan asks for legal review of contract templates before launch.

## E-signature (agreed 2026-12-01; Phase Decisions: one platform DocuSign account at launch)
- **Contract signers** (Settings → Organization): who signs for the company; the original app's roster.
- **Send for signature** on a draft contract whose lines add up: a Word template filled in, or a PDF/Word file already on the contract. The vendor's primary contact signs first, then the chosen company signer. Signatures go at `/vendor_sig/` and `/owner_sig/` (the original app's anchors, now in the starters); without them each signer places their own.
- While it is out the contract is locked (no edits, files, manual signing or void). Cancel signing (with a reason) or a vendor decline makes it an editable draft again.
- When both have signed: the signed PDF is added to Files as "Signed contract.pdf", the contract becomes Signed and its lines committed — automatically.
- Followed by polling (every 2 minutes, and a "Check now" button), so no public webhook is needed yet.
- Until DocuSign keys exist, `ESIGN_PROVIDER=console` is a stand-in with test buttons ("vendor signs", "your signer signs", "vendor declines"). Uploading a signed copy and "Mark as signed" stays as the fallback.
- Out: DocuSign Connect webhooks, per-company DocuSign accounts (post-launch per the plan), signing inside the app (embedded), reminders, more than two signers.
- Reminders (added 2026-12-01): Contract defaults set "remind every N days" (3; 0 = none) and "expires after N days" (120). Each envelope carries them as DocuSign's own reminder and expiry settings, and the signing card shows them.

## Warranty and delay penalty (plan 8.10, added 2026-12-02)
- Contract defaults add warranty (months, 12) and delay penalty per day (liquidated damages, 0 = none). A new contract takes them, a draft may change them, a signed one keeps its own. Templates fill `{{warranty_months}}` and `{{delay_penalty}}`; the starter subcontract has a Warranty and a Delay clause. Saving defaults without a field keeps its current value.
- Left out of plan 8.10–8.12 on purpose (agreed 2026-12-02): clause library (the company's own template covers it), contract versions (change orders instead), a vendor review step (DocuSign lets the vendor decline). A legal review step waits for a pilot. Milestones on contract lines and a vendor view of the revised contract come with Phase 9.
