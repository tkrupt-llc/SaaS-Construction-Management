# Vendor registry (Task 8.2)

Smaller scope agreed with the user on 2026-11-24. Record the differences in v1.9.

## Fields

Company name, address; trades; contacts (name, email, phone, one primary);
rating (past performance, quality, payment terms, 1 to 5 each, and a note); license
number and expiry; insurance expiry; active or off. All but the name are optional.

## Sources

- **Features & Flow:** profiles, categories (trades) and a rating of past performance,
  quality and payment terms.
- **Plan v1.8:** adds contacts, license and insurance, used by 8.3, 8.4 and 8.8.
- **Procore:** trades filter bidders; insurance with expiry alerts; license number.
  **JobTread:** insurance and license, with a warning within 30 days. **Buildertrend:**
  certifications with expiry. **Northspyre:** contacts, notes and files.

## Decisions

- **Every member reads vendors; Manage vendors edits them.**
- **Expiry marks:** yellow within 30 days, red once past. A missing insurance date shows
  "Not given"; a missing license date shows nothing. Warnings only; 8.8 may block.
- **Active or off** instead of deleting, so bids and contracts keep their vendor. A trade
  that is turned off stays on vendors that have it but cannot be newly chosen.
- **Simple form:** address, city and state, and a phone only on contacts. The API still
  accepts a company phone and ZIP code, which the form does not show.
- **A company name cannot repeat**, ignoring case.
- **Dropped:** prequalification (8.3, 8.7 and 8.8 no longer count on it), Excel import,
  bonding and workload, website, safety history, certifications, separate notes.
- **Moved:** the vendor update link to 8.4; bank details to Phase 9, with a phone check
  and a second approver; certificates and W-9 to 8.3.

## Data and API

Migration `20261141_vendors.sql`: new columns on `vendors`, `fn_vendor_rows` and
`fn_save_vendor`, which saves the vendor with its trades and contacts together.
`GET` and `POST /vendors`, `PATCH /vendors/{id}`.

## Documents (Task 8.3, simplified)

PDF, PNG or JPEG up to 10 MB on a vendor, typed W-9, insurance certificate, license or
other. Only Manage vendors lists, opens or removes them, because a W-9 can hold a Social
Security number. Files are in the private `vendor-documents` bucket with no client access;
the API gives a download link that lasts a minute. No expiry date here: the license and
insurance dates are on the profile. Not built: required documents, expiry rules, workload,
location and capacity filters, vendor labels. Migration `20261142_vendor_documents.sql`.
