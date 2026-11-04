# Cost codes and work breakdown (Task 7.2)

Phase 7, second task. Built before Phase 6 under the order agreed on 2026-11-03
(rest of Phase 7, then Phase 6), so the budget (7.5) and Phase 6's conversion
(6.5) fill structures that already exist.

## Goal

Give every cost a consistent place to be recorded. A company keeps one list of
cost codes and cost types; each project adds its own work breakdown (WBS) and
hides the codes it does not use. Budgets (7.5), the cost ledger (7.6), tasks
(7.9), contracts and invoices attach to these later.

Success:

- a company can build its cost code tree by hand or by importing a spreadsheet;
- each project has a WBS (for example Tower A, Level 1; Site works) and its own
  view of the company codes;
- cost types (Labor, Materials, ...) exist for later records to use;
- reports across projects stay comparable, because cost codes are the same
  everywhere.

## Sources and market check

- **Financial Arm Complete Features & Flow:** "Define WBS and cost code hierarchy
  (e.g., CSI codes)"; "budget entities for WBS, cost codes, budget lines and
  budget versions"; flow "map estimate items to WBS / cost codes, create budget
  by cost code and package"; KPI "cost overrun by category (materials, labour,
  change orders)", which needs cost types.
- **Plan v1.8:** Task 7.2 (CSI or custom format, WBS and cost code hierarchy per
  project, starter codes); Task 7.9 (breakdown: project, phase, WBS, bid package,
  milestone, task); starter "budget categories" 01 to 10.
- **Competitors** (researched 2026-11-03):
  - Procore: a budget code is a sub job (project only), a cost code and a cost
    type; new projects get the company cost codes; the company list is edited in
    the company Admin tool.
  - Autodesk Construction Cloud: budget code segments (work classification, sub
    job, cost type), set per project.
  - Sage 300 CRE and Viewpoint Vista: cost code (or phase) plus cost type
    (Materials, Labor, Equipment, Subcontract, Other).
  - Developer tools (Rabbet): category groupings (Land, Hard, Soft, Fees),
    which our top-level codes provide.

## Decisions

Agreed in conversation on 2026-11-03.

- **Three separate structures**, as in the Financial Arm document and in Procore
  and ACC:
  - **cost codes** say what kind of cost (Concrete, Land). One company-wide tree;
  - **the WBS** says which part of the project (Tower A, Site works). One tree
    per project;
  - **cost types** say how the money is spent (Labor, Materials). One company
    list, optional on each later record.

  Project phases (Task 7.1) stay above the WBS. A budget line in 7.5 will be:
  phase, optional WBS item, cost code, optional cost type.
- **Starter codes:** the existing ten developer-style codes (01 Land acquisition
  to 10 Closeout) stay. The contractor set (CSI-style divisions) arrives with
  the Block C task that adapts the app to developers and contractors.
- **New projects use every active company code automatically**, as in Procore. A
  project can hide codes it does not use; hiding a code hides its children.
  Codes chosen by project template come with Task 7.9.
- **Company changes reach every project at once**: projects read the company
  list, they do not copy it (avoiding Procore's sync gap).
- **Who edits:**
  - the company cost codes and cost types: the new permission
    `cost_codes.manage` (Manage cost codes), given to Admin by default;
  - a project's WBS and hidden codes: whoever can edit the project
    (`fn_user_can_edit_project`: a managing project role or Manage all projects);
  - reading: any member reads the company lists; a project's WBS and hidden codes
    follow the project's visibility (`fn_user_can_see_project`).
- **Codes in use:** cannot be deleted (only turned off), and their number cannot
  change; their name can. "In use" means referenced by a budget line today;
  each later record type adds itself to the check.
- **Import:** Excel (.xlsx) or CSV, from a downloadable template, with a preview
  before anything changes; matched by code (add or update); never deletes; all
  or nothing.
- **Export:** the company cost codes download as an Excel file in the template's
  layout, so a company can edit them in Excel and import them back.

## Data

Migrations `20261122` to `20261127`: tables and rules, functions, lists, import, the
WBS list, and the final review fixes.

The existing `cost_codes` table (schema v4.6) stays: company-wide, up to six
levels, no loops, no deleting a code with children or one used by a budget line.
Added rules:

- the code number cannot change while the code is in use;
- a code cannot be turned off while it has active children (turn the children
  off first), and an active code cannot be added under, moved under or turned on
  under an inactive parent, so the tree never shows an active code under an
  inactive one. WBS items follow the same rule.

New tables:

| Table | Purpose | Key columns |
|---|---|---|
| `cost_types` | A company's cost types | `id`, `organization_id`, `code` (short, e.g. `L`), `name`, `sort_order`, `is_active` |
| `project_wbs_items` | A project's work breakdown | `id`, `organization_id`, `project_id`, `parent_id` (same project), `code` (optional), `name`, `position`, `level` (1 to 4, set by trigger), `is_active`, `deleted_at` |
| `project_hidden_cost_codes` | Company codes a project hides | `organization_id`, `project_id`, `cost_code_id` (primary key project + code) |

Rules:

- `cost_types`: code and name unique per company (case-insensitive); seeded for
  every company with L Labor, M Materials, E Equipment, S Subcontract,
  PS Professional services, O Other. "In use" for cost types starts empty (no
  record carries one until 7.5), so the delete check is in place but always
  passes for now.
- `project_wbs_items`: name unique among siblings; code, when given, unique per
  project; at most four levels; no loops; no deleting an item with children;
  same in-use rules as cost codes once later records reference it.
- `project_hidden_cost_codes`: only company codes of the same organization; a
  project shows a code only when neither it nor any ancestor is hidden.
- Same-organization triggers on every reference, as elsewhere.
- RLS: members read `cost_types` and `cost_codes` (as today);
  `project_wbs_items` and `project_hidden_cost_codes` are read when
  `fn_user_can_see_project` allows. Writes go through the backend only.

## Permissions

`cost_codes.manage` (module Finance, label "Manage cost codes", "Edit the
company's cost codes and cost types, and import them"). Added to Admin by
default, in `fn_seed_default_roles` and for existing organizations. Every new
database function that checks it gets a permission-matrix case.

## API

All writes call `fn_*` functions through the service-role client, which check
permissions and raise the usual `PTnnn` codes.

| Route | Who | What |
|---|---|---|
| `GET /cost-codes` | any member | The company tree as a flat list: id, code, name, parent_id, level, is_active, in_use |
| `POST /cost-codes` | cost_codes.manage | Add a code |
| `PATCH /cost-codes/{id}` | cost_codes.manage | Change code, name, parent or active |
| `DELETE /cost-codes/{id}` | cost_codes.manage | Delete (soft); 409 when in use or it has children |
| `GET /cost-codes/export` | cost_codes.manage | The company codes as .xlsx in the template layout |
| `GET /cost-codes/import/template` | cost_codes.manage | Template .xlsx: Code, Name, Parent code, Active, filled with the current codes |
| `POST /cost-codes/import/preview` | cost_codes.manage | Upload .xlsx or .csv; returns each row as add, update or error with a reason; changes nothing |
| `POST /cost-codes/import` | cost_codes.manage | Upload the same file; applies all rows, or none if any row has an error |
| `GET /cost-types` | any member | The company's cost types in order |
| `POST /cost-types`, `PATCH /cost-types/{id}`, `DELETE /cost-types/{id}` | cost_codes.manage | Add, edit, delete (409 when in use) |
| `PUT /cost-types/order` | cost_codes.manage | Save the order |
| `GET /projects/{id}/cost-codes` | can see the project | The company tree with `hidden` for this project |
| `PUT /projects/{id}/cost-codes/hidden` | can edit the project | Replace the project's hidden code list (body: `cost_code_ids`) |
| `GET /projects/{id}/wbs` | can see the project | The project's WBS as a flat list |
| `POST /projects/{id}/wbs`, `PATCH /projects/{id}/wbs/{item_id}`, `DELETE /projects/{id}/wbs/{item_id}` | can edit the project | Add, edit, delete |
| `PUT /projects/{id}/wbs/order` | can edit the project | Save sibling order |

Import details:

- Columns: **Code** (required), **Name** (required), **Parent code** (blank for a
  top-level code; may name another row in the file), **Active** (optional; yes or
  no, default yes). Header names are matched case-insensitively; extra columns
  are ignored; a missing required column refuses the file (422). When the file
  has no Parent code or Active column at all, existing codes keep that value; a
  blank cell in a column that is present means top level, or active.
- Each row is matched to an existing code by code (case-insensitive): a match
  updates the name, parent and active flag; no match adds a code.
- Errors per row: blank code or name, duplicate code within the file, unknown
  parent, a loop, deeper than six levels, changing the parent of a code that has
  children, turning off a code that keeps active children (children turned off
  in the same file count as off), an active row under a turned-off parent, a
  code over 30 characters, a name over 200 characters, an Active value that is
  not yes or no.
- Lists and import results are returned as one JSON value, because PostgREST caps
  ordinary result sets at 1,000 rows and a company can hold more codes than that.
- Limits: 2,000 rows and 2 MB; other file types refused (422).
- Reading Excel needs a new backend dependency, `openpyxl` (reused by Task 6.3).

Error mapping (existing scheme): 404 when the project is not visible, 403 when
the caller may not change it, 409 for duplicates, codes in use and codes with
children, 422 for bad files and trees deeper than allowed.

## Screens

- **Settings, Cost codes** (shown with cost_codes.manage; also in the command
  bar):
  - Cost codes card: the tree indented by level, code and name, Off and In use
    badges, expand and collapse, search. Header actions: Add code, Import,
    Export, Download template. A code opens a side panel: code, name, parent,
    Active, Add sub-code, and Delete (disabled with a reason when in use or when
    it has children).
  - Import panel: choose a file, see the preview table (row, code, name, action,
    reason), then "Import N codes", disabled while any row has an error.
  - Cost types card: short code, name, Off badge, up and down to reorder, side
    panel to add or edit, as for project roles.
- **Project page, Cost codes tab** (after Phases; the whole team):
  - Work breakdown card: the WBS tree, read-only for everyone; editors get Add
    item, a side panel per item (code, name, parent, Active, Add sub-item,
    Delete) and up and down among siblings. Empty state: "No work breakdown yet.
    Add areas such as buildings or zones to track costs by part of the project."
  - Cost codes card: the codes this project uses (hidden ones left out). Editors
    get Choose codes: a checklist of the company tree, where unticking a parent
    unticks its children; saving applies at once. A note points to Settings,
    Cost codes for those who manage the company list.

## Out of scope

- Cost types and WBS items on budget lines, costs, contracts and tasks (Task 7.5
  onward).
- Mapping estimate items to cost codes (Task 6.5).
- Codes chosen by project template (Task 7.9).
- The contractor starter set of CSI-style divisions (Block C task); the full
  MasterFormat list is licensed by CSI, to be checked before shipping one.
- Accounting exports to Sage, Vista and others (Task 9.10).
- Custom segments beyond WBS, cost code and cost type.

## Tests (backend, pytest against the test project)

- Database rules: unique codes; six levels; no loops; a code in use cannot be
  deleted or renumbered but can be renamed; a code with children cannot be
  deleted; no turning off a code with active children; WBS rules within one
  project and four levels; hiding a parent hides its children; cost type seeds
  and rules; cross-organization references refused.
- API access for every route: Manage cost codes against an ordinary member; a
  project editor against a team member who is not an editor and an outsider;
  permission-matrix cases for each new function.
- Import: add; update by code; parent within the same file; per-row errors and
  all-or-nothing; Excel and CSV; limits and missing columns; the exported file
  and the template import back unchanged.
- Seeds: new organizations get ten codes and six cost types; existing
  organizations get the cost types and the permission on Admin.
- Full suite and frontend build; browser check: an admin imports codes and adds
  a cost type, a PM builds a WBS and hides two codes, a team member sees them
  read-only, an outsider cannot open them.

Estimate: about 12 to 14 hours (plan: 10), for the WBS tree and the Excel import.
