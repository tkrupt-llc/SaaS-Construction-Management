# Phase 8 tests (Task 8.14)

`backend/tests/test_phase8.py`, beside the per-feature tests:
- **Award thresholds:** a company's amount bands send each award to the right approver. The plan's $50k/$250k/$1M bands are seeded in Phase 5 (Pre-Phase 3 decision 4); until then every process starts with Admin approval.
- **Budget check mode:** with budget control set to block, an approved award still becomes a contract even when a line is over its budget line.
- **Cross-tenant:** every Phase 8 route (bids, comparison, award, vendor bids, contracts, files, templates, filled templates, e-signature, change orders, signers, documents) called by another company with this company's ids answers 403 or 404. It found that a vendor's bid history answered an empty list for another company's vendor; it now answers 404.
- Sealed bids are covered by `test_bid_submissions.py`; scoring weights were left out with 8.7.
