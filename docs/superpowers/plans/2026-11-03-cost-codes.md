# Cost Codes and Work Breakdown (Task 7.2) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A company-wide cost code tree and cost type list, a work breakdown (WBS) per project, per-project hidden codes, and Excel/CSV import and export of cost codes.

**Architecture:**
- Postgres holds the rules, as in Tasks 7.1 and earlier: tables, triggers and `fn_*` functions, called by FastAPI through the service-role client, with RLS for direct reads.
- Import validation lives in one database function with a dry-run mode, so the preview and the import can never disagree.
- Two new routers serve the company lists and the project views. React adds a Settings → Cost codes page and a Cost codes tab on the project page.

**Tech Stack:** Supabase Postgres (plpgsql), FastAPI + supabase-py, openpyxl, pytest against the test project, React + TanStack Query + Vite.

**Spec:** `docs/superpowers/specs/2026-11-03-cost-codes-design.md`

## Global Constraints

- **Migrations:**
  - `scripts/migrate.py` checksums applied files, so never edit an applied migration; fixes go in a new file.
  - Apply to test with `python scripts/migrate.py --env-file backend/.env.test`.
  - **Never** apply to dev or commit without asking the user first (standing rule).
- **Re-creating functions:** copy the newest definition and edit it:
  - `fn_cost_code_rules`: from `supabase/schema_v4_6.sql`;
  - `fn_seed_default_roles`: from `20261115_project_setup.sql`.
- **New functions:** `SET search_path = public, pg_temp`, plus `REVOKE ... FROM PUBLIC, anon, authenticated` and `GRANT EXECUTE ... TO service_role`.
- **Errors:** PT403 not allowed, PT404 not found, PT409 wrong state or in use, PT422 invalid.
- **Permission:** `cost_codes.manage`, module `Finance`, label `Manage cost codes`, description `Edit the company's cost codes and cost types, and import them.`; default role: admin.
- **Starter cost types** (code: name, in this order): `L` Labor, `M` Materials, `E` Equipment, `S` Subcontract, `PS` Professional services, `O` Other.
- **Starter cost codes:** the existing ten from `fn_seed_cost_codes` (unchanged).
- **Limits:** cost codes 6 levels (existing); WBS 4 levels; import 2,000 rows and 2 MB.
- **Import columns:** `Code` (required), `Name` (required), `Parent code` (optional), `Active` (optional: yes/no, true/false, 1/0; default yes). Headers matched case-insensitively after trimming; extra columns ignored.
- **Codes are compared trimmed and case-insensitively** everywhere (uniqueness, import matching, parent lookup).
- **New backend dependencies** (exact pins in `backend/requirements.txt`): `openpyxl==3.1.5`, `python-multipart==0.0.20` (FastAPI needs it for file uploads).
- **Commit messages** end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Commits happen only after the user says yes; collect them and ask once at the end.
- **Backend tests:** from `backend/`, run `../.venv/Scripts/python -m pytest -q -p no:warnings <file>`. **Frontend:** `npm run build` in `frontend/`.

## Review Focus

1. **Import rows in any order:** a child row above its parent row must still import. Covered by Task 4's `test_parent_defined_later_in_the_file`.
2. **Spaces and letter case in codes:** " 05 " and "05", "a1" and "A1" are the same code; a file listing both is a duplicate. Covered by Task 4's `test_codes_are_trimmed_and_case_insensitive`.
3. **Excel turns codes into numbers:** a Code cell typed as 5 or 5.0 must import as "5", not "5.0"; the template formats the Code and Parent code columns as text so leading zeros survive. Covered by Task 4's `test_numeric_cells_read_as_text` and `test_template_columns_are_text`.
4. **CSV saved by Excel ("CSV UTF-8") starts with a byte-order mark:** the first header must still read as `Code`. Covered by Task 4's `test_csv_with_bom`.
5. **Deleting a company code that some project hides:** the hidden-code rows must not block the delete, and must go with it. Covered by Task 2's `test_delete_removes_project_hidden_rows`.

---

### Task 1: Cost code tables, rules, seeds and permission

**Files:**
- Create: `supabase/migrations/20261122_cost_codes.sql`
- Test: `backend/tests/test_cost_codes_db.py`

**Interfaces:**
- Produces:
  - tables `cost_types (id, organization_id, code VARCHAR(10), name VARCHAR(100), sort_order INT, is_active BOOL, created_at, updated_at)`; `project_wbs_items (id, organization_id, project_id, parent_id, code VARCHAR(30) NULL, name VARCHAR(200), position INT, level SMALLINT, is_active BOOL, created_at, updated_at, deleted_at)`; `project_hidden_cost_codes (organization_id, project_id, cost_code_id, PRIMARY KEY (project_id, cost_code_id))`;
  - `fn_cost_code_in_use(p_cost_code_id UUID) RETURNS BOOLEAN` (budget lines today), `fn_cost_type_in_use(p_cost_type_id UUID) RETURNS BOOLEAN` and `fn_wbs_item_in_use(p_item_id UUID) RETURNS BOOLEAN` (both `FALSE` until Task 7.5 adds references). Later tasks extend these three, never the triggers;
  - `fn_seed_cost_types(p_organization_id UUID)` plus an `AFTER INSERT` trigger on `organizations` and a backfill;
  - permission `cost_codes.manage` on Admin (in `fn_seed_default_roles` and for existing organizations).

- [ ] **Step 1: Write the failing tests** in `test_cost_codes_db.py` (module tenant via `_make_tenant`; direct service-role inserts):
  - `test_new_org_gets_cost_types_and_permission`: six types in order `L, M, E, S, PS, O` with the Global Constraints names; Admin role holds `cost_codes.manage`.
  - `test_cost_type_code_and_name_unique`: inserting `l` / `labor` again in the same org raises (unique, case-insensitive); another org may reuse them.
  - `test_code_in_use_cannot_change_number_but_can_be_renamed`: a code referenced by a budget line: update `code` raises PT409 `This cost code is in use: its number cannot change`; update `name` succeeds.
  - `test_code_with_active_children_cannot_be_turned_off`: raises PT409 `Turn off its sub-codes first`; after the child is off, the parent can be turned off.
  - `test_wbs_levels_loops_and_same_project`: 4 levels allowed, a 5th raises PT422 `The work breakdown can be at most 4 levels deep`; parent from another project raises PT422 `The parent must be in the same project`; a loop raises PT422; deleting (setting `deleted_at`) an item with live children raises PT409.
  - `test_wbs_sibling_names_and_codes_unique`: two siblings named `Tower A` (any case) raise; the same name under different parents is fine; a WBS code is unique per project.
  - `test_hidden_code_must_be_a_company_code_of_same_org`: hiding another org's code raises (`fn_enforce_same_org`).
  - `test_rls_reads`: a team member's client reads the project's WBS and hidden rows; an org member not on the team reads none; every member reads `cost_types`.

- [ ] **Step 2: Run to verify they fail**
  Run: `../.venv/Scripts/python -m pytest -q -p no:warnings tests/test_cost_codes_db.py`
  Expected: FAIL (relation `cost_types` does not exist).

- [ ] **Step 3: Write `20261122_cost_codes.sql`**
  - Tables above with `UNIQUE (organization_id, lower(btrim(code)))` and `(organization_id, lower(btrim(name)))` on `cost_types`; on `project_wbs_items`, unique `(project_id, COALESCE(parent_id, '00000000-0000-0000-0000-000000000000'), lower(btrim(name))) WHERE deleted_at IS NULL` and `(project_id, lower(btrim(code))) WHERE code IS NOT NULL AND deleted_at IS NULL`.
  - Re-create `fn_cost_code_rules` adding: number change while `fn_cost_code_in_use(OLD.id)` → PT409 (message above); `is_active` true→false while an active, non-deleted child exists → PT409 `Turn off its sub-codes first`; on soft delete, also `DELETE FROM project_hidden_cost_codes WHERE cost_code_id = NEW.id`, and use `fn_cost_code_in_use` in place of the inline budget-line check.
  - `fn_wbs_item_rules` (BEFORE INSERT OR UPDATE): level from parent (max 4), parent same project and not deleted, no loops, no soft delete with live children, no turning off with active children (PT409 `Turn off its sub-items first`).
  - Standard triggers on new tables: `fn_freeze_organization_id`, `fn_enforce_same_org` for `project_id`, `parent_id`, `cost_code_id`; `fn_set_updated_at`; `fn_block_hard_delete` on `project_wbs_items`.
  - RLS: `cost_types` org read (same as `cost_codes`); `project_wbs_items`, `project_hidden_cost_codes` read with `fn_user_can_see_project(organization_id, project_id, auth.uid())`. Grants: SELECT to authenticated, writes to service_role.
  - Permission row, `fn_seed_default_roles` re-created with `cost_codes.manage` on admin, backfill `role_permissions` for every existing admin role; `fn_seed_cost_types` + trigger + backfill.

- [ ] **Step 4: Apply to test and run the tests**
  Run: `python scripts/migrate.py --env-file backend/.env.test` then the Step 2 command.
  Expected: PASS (8 tests).

### Task 2: Cost code, cost type, WBS and hidden-code functions

**Files:**
- Create: `supabase/migrations/20261123_cost_code_functions.sql`
- Test: `backend/tests/test_cost_codes_functions.py`
- Modify: `backend/tests/test_permission_matrix.py` (FUNCTION_CALLS)

**Interfaces:**
- Consumes: Task 1 tables and `fn_*_in_use`; `fn_require_permission(org, actor, key)`; `fn_require_project_edit(org, project, actor)`.
- Produces (all return the saved row, or nothing for deletes):
  - `fn_save_cost_code(p_organization_id, p_cost_code_id UUID NULL, p_code TEXT, p_name TEXT, p_parent_id UUID NULL, p_is_active BOOLEAN, p_actor UUID) RETURNS SETOF cost_codes` (NULL id inserts);
  - `fn_delete_cost_code(p_organization_id, p_cost_code_id, p_actor) RETURNS VOID` (soft delete; PT409 `This cost code is in use: turn it off instead` / `Delete its sub-codes first`);
  - `fn_save_cost_type(p_organization_id, p_cost_type_id UUID NULL, p_code TEXT, p_name TEXT, p_is_active BOOLEAN, p_actor) RETURNS SETOF cost_types` (new types go last);
  - `fn_delete_cost_type(p_organization_id, p_cost_type_id, p_actor) RETURNS VOID` (PT409 when in use);
  - `fn_reorder_cost_types(p_organization_id, p_ids UUID[], p_actor) RETURNS VOID` (PT422 unless the ids are exactly the company's types);
  - all five require `cost_codes.manage`;
  - `fn_set_project_hidden_cost_codes(p_organization_id, p_project_id, p_cost_code_ids UUID[], p_actor) RETURNS VOID` (replaces the set);
  - `fn_save_wbs_item(p_organization_id, p_project_id, p_item_id UUID NULL, p_code TEXT NULL, p_name TEXT, p_parent_id UUID NULL, p_is_active BOOLEAN, p_actor) RETURNS SETOF project_wbs_items` (new items go last among siblings);
  - `fn_delete_wbs_item(p_organization_id, p_project_id, p_item_id, p_actor) RETURNS VOID`;
  - `fn_reorder_wbs(p_organization_id, p_project_id, p_parent_id UUID NULL, p_ids UUID[], p_actor) RETURNS VOID` (PT422 unless exactly that parent's live children);
  - the last four call `fn_require_project_edit`.
  - Duplicate codes or names raise PT409 `A cost code with this number already exists` / `A cost type with this code or name already exists` / `An item with this name or code already exists here` (map unique violations inside the functions).

- [ ] **Step 1: Write the failing tests** in `test_cost_codes_functions.py`:
  - `test_save_and_delete_cost_code`: add top-level and child; rename; duplicate code (different case, extra spaces) → PT409; delete a used code → PT409; delete a leaf → gone from `GET`-style select of live rows.
  - `test_delete_removes_project_hidden_rows` (Review Focus 5): hide a leaf company code on a project, delete the code, the hidden row is gone and no error.
  - `test_cost_types_save_reorder_delete`: add `R` Rental (goes last), reorder with a missing id → PT422, full reorder persists `sort_order`, delete works (not in use).
  - `test_hidden_codes_replace_the_set`: set `[a, b]`, then `[b]` → only `b` hidden; another org's code id → PT404/PT422 (refused).
  - `test_wbs_save_reorder_delete`: add `Tower A`, `Tower B`, child `Level 1`; reorder siblings; reorder with a non-sibling id → PT422; delete a parent with children → PT409.
  - `test_project_functions_need_project_edit`: a team member without a managing role gets PT403; an outsider gets PT404 (from `fn_require_project_edit`).
- [ ] **Step 2: Add FUNCTION_CALLS cases** for `fn_save_cost_code`, `fn_delete_cost_code`, `fn_save_cost_type`, `fn_delete_cost_type`, `fn_reorder_cost_types` in `test_permission_matrix.py`, in the style of the `fn_save_project_type` entry.
- [ ] **Step 3: Run to verify they fail** (`tests/test_cost_codes_functions.py tests/test_permission_matrix.py`). Expected: FAIL (functions missing).
- [ ] **Step 4: Write `20261123_cost_code_functions.sql`** with the signatures above.
- [ ] **Step 5: Apply to test and run.** Expected: PASS.

### Task 3: Company cost codes and cost types API

**Files:**
- Create: `backend/app/routers/cost_codes.py`, `backend/app/schemas/cost_codes.py`
- Modify: `backend/app/main.py` (register router), `backend/tests/test_api.py` (route classification)
- Test: `backend/tests/test_cost_codes_api.py`

**Interfaces:**
- Consumes: Task 2 functions.
- Produces routes (router prefix none; paths as below):
  - `GET /cost-codes` (any member) → `list[CostCodeRow]`, `CostCodeRow = {id, code, name, parent_id, level, is_active, in_use}`, live rows ordered by tree (parent then `lower(code)`), so a client can render it in one pass;
  - `POST /cost-codes` (201), `PATCH /cost-codes/{cost_code_id}`, `DELETE /cost-codes/{cost_code_id}` (204), all `cost_codes.manage`; body `CostCodeIn {code: str 1..30, name: str 1..200, parent_id: UUID|None, is_active: bool = True}`; PATCH accepts any subset (`CostCodeUpdate`), merged with the current row before calling `fn_save_cost_code`;
  - `GET /cost-types` (any member) → `list[CostTypeRow]`, `{id, code, name, sort_order, is_active, in_use}`;
  - `POST /cost-types` (201), `PATCH /cost-types/{cost_type_id}`, `DELETE /cost-types/{cost_type_id}` (204), `PUT /cost-types/order` (body `{ids: list[UUID]}`), all `cost_codes.manage`; `CostTypeIn {code: str 1..10, name: str 1..100, is_active: bool = True}`.
  - `in_use` comes from `fn_cost_code_in_use` / `fn_cost_type_in_use` (one RPC per list via a set-returning helper or a view; do not call per row).

- [ ] **Step 1: Write the failing tests** in `test_cost_codes_api.py`: member can `GET` both lists (10 codes, 6 types); member without the permission gets 403 on every write; admin adds, renames, re-parents, turns off and deletes a code; deleting a used code → 409 with the message; `in_use` true for a code on a budget line; types add/edit/reorder/delete.
- [ ] **Step 2: Classify the routes** in `test_api.py`: the two `GET`s under `any_member`; every write under `cost_codes.manage`.
- [ ] **Step 3: Run to verify failure.** Expected: 404s / classification failure.
- [ ] **Step 4: Implement** the schemas and router (`_rpc` helper as in `routers/projects.py`); register in `main.py`.
- [ ] **Step 5: Run** `tests/test_cost_codes_api.py tests/test_api.py tests/test_permission_matrix.py`. Expected: PASS.

### Task 4: Import and export

**Files:**
- Create: `supabase/migrations/20261124_cost_code_import.sql`, `backend/app/cost_code_files.py`
- Modify: `backend/app/routers/cost_codes.py`, `backend/requirements.txt`, `backend/tests/test_api.py`, `backend/tests/test_permission_matrix.py`
- Test: `backend/tests/test_cost_codes_import.py`

**Interfaces:**
- Consumes: Task 1 rules (the import must obey them), Task 3 router.
- Produces:
  - `fn_import_cost_codes(p_organization_id UUID, p_rows JSONB, p_dry_run BOOLEAN, p_actor UUID) RETURNS TABLE (row_number INT, code TEXT, name TEXT, action TEXT, error TEXT)`; requires `cost_codes.manage`; `p_rows` is `[{row_number, code, name, parent_code, is_active}]`; `action` is `add`, `update` or `error`. Validation runs on the whole set first; when `p_dry_run` is false and no row has an error, it applies all rows in dependency order (parents first); when any row has an error, it applies nothing and returns the results. Per-row errors (exact text): `Code is required`, `Name is required`, `This code appears more than once in the file`, `Parent code not found`, `This would create a loop`, `Deeper than 6 levels`, `Has sub-codes: its parent cannot change`, `Has active sub-codes: it cannot be turned off`.
  - `cost_code_files.read_rows(filename: str, data: bytes) -> list[dict]` (raises `ValueError` with a user-readable message for wrong type, missing required columns, over 2,000 rows); `cost_code_files.build_workbook(rows: list[dict]) -> bytes` (sheet `Cost codes`, columns in the Global Constraints order, Code and Parent code formatted as text `@`).
  - Routes (all `cost_codes.manage`): `GET /cost-codes/export` and `GET /cost-codes/import/template` (both `.xlsx`, `Content-Disposition: attachment; filename="cost-codes.xlsx"` / `"cost-codes-template.xlsx"`; the template is the current codes); `POST /cost-codes/import/preview` and `POST /cost-codes/import` (multipart field `file`) → `{rows: [...], added: int, updated: int, errors: int}`; import with errors → 422 with the same body under `detail`; files over 2 MB, wrong type or bad columns → 422 `{detail: message}`.

- [ ] **Step 1: Add the dependencies** to `requirements.txt` and install: `../.venv/Scripts/pip install -r requirements.txt`.
- [ ] **Step 2: Write the failing tests** in `test_cost_codes_import.py` (build files in memory with openpyxl and `csv`):
  - `test_preview_changes_nothing` and `test_import_adds_and_updates_by_code`;
  - `test_parent_defined_later_in_the_file` (Review Focus 1);
  - `test_codes_are_trimmed_and_case_insensitive` (Review Focus 2): `" 05 "` updates `05`; `a1` and `A1` in one file → both rows `This code appears more than once in the file`;
  - `test_errors_apply_nothing`: one bad row → 422, no row saved;
  - `test_numeric_cells_read_as_text` (Review Focus 3): cells `5` and `5.0` → code `"5"`;
  - `test_csv_with_bom` (Review Focus 4);
  - `test_limits_and_columns`: 2,001 rows → 422; missing `Name` column → 422; a `.pdf` → 422; over 2 MB → 422;
  - `test_export_and_template_round_trip` and `test_template_columns_are_text` (Review Focus 3): export → import preview shows only `update` rows with no changes counted as errors; Code and Parent code cells have number format `@`;
  - `test_import_needs_permission`: member → 403.
- [ ] **Step 3: Classify the four routes** in `test_api.py` and add a FUNCTION_CALLS case for `fn_import_cost_codes`.
- [ ] **Step 4: Run to verify failure.** Expected: FAIL.
- [ ] **Step 5: Implement** the migration, `cost_code_files.py` (CSV decoded with `utf-8-sig`; integer-valued floats become integer strings; booleans for Active from yes/no, true/false, 1/0, blank = yes) and the routes.
- [ ] **Step 6: Apply to test and run** `tests/test_cost_codes_import.py tests/test_api.py tests/test_permission_matrix.py`. Expected: PASS.

### Task 5: Project cost codes and WBS API

**Files:**
- Create: `backend/app/routers/project_cost_codes.py`, `backend/app/schemas/project_cost_codes.py`
- Modify: `backend/app/main.py`, `backend/tests/test_api.py`
- Test: `backend/tests/test_project_cost_codes_api.py`

**Interfaces:**
- Consumes: Task 2 project functions; `require_visible_project(ctx, project_id)` from `app/permissions.py`.
- Produces routes (all `require_member`; visibility and edit rights checked by `require_visible_project` for reads and by the database for writes):
  - `GET /projects/{project_id}/cost-codes` → `list[ProjectCostCodeRow]` = `CostCodeRow` + `hidden: bool` (it or an ancestor is hidden) + `hidden_directly: bool`;
  - `PUT /projects/{project_id}/cost-codes/hidden` body `{cost_code_ids: list[UUID]}` → the same list;
  - `GET /projects/{project_id}/wbs` → `list[WbsItemRow]`, `{id, code, name, parent_id, level, position, is_active, in_use}`, tree order (parent, then position);
  - `POST /projects/{project_id}/wbs` (201), `PATCH /projects/{project_id}/wbs/{item_id}`, `DELETE /projects/{project_id}/wbs/{item_id}` (204), `PUT /projects/{project_id}/wbs/order` body `{parent_id: UUID|None, ids: list[UUID]}`; `WbsItemIn {code: str|None ≤30, name: str 1..200, parent_id: UUID|None, is_active: bool = True}`.

- [ ] **Step 1: Write the failing tests** in `test_project_cost_codes_api.py`: PM hides a parent and its child shows `hidden: true, hidden_directly: false`; a non-editor team member reads both lists but gets 403 on writes; an outsider gets 404 on reads and writes; WBS add/rename/re-parent/reorder/delete through the API.
- [ ] **Step 2: Classify the routes** in `test_api.py` with the other `/projects/{project_id}/...` member routes.
- [ ] **Step 3: Run to verify failure**, then **Step 4: implement**, then **Step 5: run** `tests/test_project_cost_codes_api.py tests/test_api.py`. Expected: PASS.

### Task 6: Frontend: Settings → Cost codes

**Files:**
- Create: `frontend/src/pages/CostCodesPage.tsx`
- Modify: `frontend/src/lib/api.ts` (types `CostCodeRow`, `CostTypeRow`, `ImportResult`), `frontend/src/lib/queries.ts` (`useCostCodes(token, org)`, `useCostTypes(token, org)`), `frontend/src/pages/Workspace.tsx` (section `cost_codes`, Settings group, after `project_setup`, permission `cost_codes.manage`; command-bar entry), `frontend/src/styles.css`

**Interfaces:**
- Consumes: Task 3 and Task 4 routes.
- Produces: `CostCodeTree({codes, onSelect?, renderBadges?})` exported from `CostCodesPage.tsx` (an indented, collapsible tree from the flat ordered list), reused by Task 7.

- [ ] **Step 1: Build the page** as the spec's Screens section describes: Cost codes card (tree, Off and In use badges, search, Add code, Import, Export, Download template), code side panel (code, name, parent select excluding the code and its descendants, Active, Add sub-code, Delete disabled with title `In use: turn it off instead` or `Delete its sub-codes first`), Import panel (file input accepting `.xlsx,.csv`, preview table, `Import N codes` disabled while errors exist), Cost types card (as Project setup's roles card, with ↑ ↓).
- [ ] **Step 2: Run** `npm run build`. Expected: built with no type errors.

### Task 7: Frontend: project Cost codes tab

**Files:**
- Create: `frontend/src/pages/ProjectCostCodesTab.tsx`
- Modify: `frontend/src/pages/ProjectPage.tsx` (tab `cost_codes` labelled `Cost codes`, after Phases), `frontend/src/lib/api.ts` (`ProjectCostCodeRow`, `WbsItemRow`), `frontend/src/lib/queries.ts` (`useProjectCostCodes`, `useProjectWbs`)

**Interfaces:**
- Consumes: Task 5 routes; `CostCodeTree` from Task 6; `project.can_edit`.

- [ ] **Step 1: Build the tab** per the spec: Work breakdown card (read-only tree for everyone; editors get Add item, side panel per item with code, name, parent, Active, Add sub-item, Delete, and ↑ ↓ among siblings; the exact empty-state copy from the spec); Cost codes card (codes not hidden; editors get Choose codes: a checklist tree where unticking a parent unticks its children, saved on Save).
- [ ] **Step 2: Run** `npm run build`. Expected: built.

### Task 8: Docs, full suite, browser check, dev migrations

**Files:**
- Modify: `README.md` (a "Cost codes" section under Database: company codes and cost types, project WBS and hidden codes, import/export, `fn_*_in_use` as the extension point for later records)

- [ ] **Step 1: Write the README section.**
- [ ] **Step 2: Run the full backend suite** (`../.venv/Scripts/python -m pytest -q -p no:warnings`, output to a file) and `npm run build`. Expected: all pass.
- [ ] **Step 3: Browser check** against the test project (API on 8010, Vite on 5180, Playwright from the scratchpad, as in Task 7.1): an admin imports a file with a parent and child code and adds a cost type; a PM builds a WBS (Tower A → Level 1) and hides two codes; a team member sees both read-only; an outsider cannot open the project. No console errors.
- [ ] **Step 4: Ask the user** before applying migrations 20261122–20261124 to dev and before committing.
