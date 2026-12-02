# Project Documents (option B)

Agreed with the user on 2026-12-02 (asked for on 2026-11-02, held for a later phase). Procore's Documents tool has folders and subfolders, permissions per user, private folders and file versions; Buildertrend has folders per job with viewing permissions; Northspyre and JobTread not confirmed.

## In
- A **Documents** tab on each project: folders one level deep, starting with Drawings, Permits, Reports, Contracts, Photos, Other (added the first time the tab opens; rename, add, delete when empty).
- Upload PDF, PNG, JPEG, Word (.docx), Excel (.xlsx) or AutoCAD (.dwg), up to 50 MB; the content decides the type. Name defaults to the file name; an optional note ("Issued for construction").
- **Versions:** "New version" on a document; the list shows the newest, the history keeps every version with who uploaded it, when and its note, each downloadable.
- Rename, move to another folder, delete (with every version), search across all folders.
- Everyone who sees the project reads and downloads; project editors change. Adding, new versions and deleting are in the audit log.

## Out
Private folders and subfolders (option C, when a pilot asks), sharing with vendors or clients, markups on drawings, virus scanning (with deployment, Phase 5), linking the record-bound files (bids, contracts, vendor documents) into this tab.

## Notes
- Tables are `project_folders`, `project_files` and `project_file_versions`: the original schema already has an unused `project_documents` table that older bid tables point at, so it is left alone.
