# Bid packages and invitations (Task 8.4, simplified)

## In
- A package on a project: name, scope, trade, deadline, files, lines of the approved budget. A line may be in several packages.
- Project editors, and Manage vendors on projects they see, run bidding. The team reads.
- Draft: everything can change. Inviting needs a scope, a line and a future deadline, and opens the package. After that: more invitations, resend, change deadline, cancel.
- Vendors are suggested by trade, with rating and expiry warnings. Only active vendors with a primary contact can be invited.
- The vendor's link needs no login and works until the deadline. Only its SHA-256 hash is stored; the token is after `#` in the link and in request bodies, so it stays out of server logs. Resending replaces it. A vendor never sees the budget or other vendors.
- Unsent emails hold the link, so `email_log.payload` is no longer readable by users.

## Out
Will bid/won't bid, reminders, templates, required attachments, over-budget blocking, home widget. Questions are 8.5; submitting and comparing bids 8.6. Files cannot change after inviting (addenda come later). `vendor_links.reuse` "single use" is not applied. Automatic bid deadline reminders were removed from `fn_enqueue_reminders`.
