# Approval Deadlines, Reminders, Delegation and Reassignment Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Approval steps get time limits with daily in-app reminders once late; approvers can delegate while away; admins can reassign stuck requests.

**Architecture:** Postgres does the work, as in Phase 3:
- migrations add columns and re-create the engine functions (`fn_start_approval`, `fn_decide_approval`, `fn_approval_inbox` and others);
- FastAPI routers call them through the service-role client;
- React pages read the new fields;
- reminders go into the existing `reminders` queue (filled by `fn_enqueue_reminders`, which pg_cron runs every 15 minutes) and into `notifications` for the in-app bell.

**Tech Stack:** Supabase Postgres (plpgsql), FastAPI + supabase-py, pytest against the test project, React + TanStack Query + Vite.

**Spec:** `docs/superpowers/specs/2026-10-29-approval-deadlines-delegation-design.md`

## Global Constraints

- **Migrations:**
  - `scripts/migrate.py` checksums applied files, so never edit a migration after it is applied. Each task below has its own migration file. This deviates from the spec's single file for that reason only.
  - Apply to test with `python scripts/migrate.py --env-file backend/.env.test`, and to dev with `python scripts/migrate.py`.
- **Re-creating functions:** to re-create a function, copy its latest definition into the new migration and edit it:
  - `fn_decide_approval` and `fn_approval_inbox`: from `20261104_approval_review_rules.sql`;
  - `fn_save_approval_chain` and `fn_start_approval`: from `20261102_approval_amount_bands.sql`;
  - `fn_enqueue_reminders`: from `20261103_remove_legacy_invoice_chain.sql`;
  - `fn_answer_approval_clarification` and `fn_is_step_approver`: from `20261101_approval_engine.sql`.
- **Function security:** every new function gets `SET search_path = public, pg_temp`, plus `REVOKE EXECUTE ... FROM PUBLIC, anon, authenticated` and `GRANT EXECUTE ... TO service_role`, like its Phase 3 neighbours.
- **Errors:** raise them as Phase 3 does, so the router's `db_error` maps them:
  - `PT403` for "not allowed";
  - `PT404` for "not found";
  - `PT409` for "wrong state";
  - `PT422` for "invalid input".
- **"Today"** is `fn_org_today(organization_id)`. Business days use `fn_add_business_days(org, date, n)` and `fn_is_business_day(org, date)`.
- **Time limits:** `due_days` runs 1 to 365. `due_day_type` is `'business'` or `'calendar'`, and is set exactly when `due_days` is. The UI default unit is business days.
- **Approval reminders** are not gated by `reminders_enabled` or the `automated_reminders` plan feature, like `trial_ending`, because the step's time limit is the opt-in. Their channel is `'both'`.
- **Copy:**
  - due chip: "Due 12 Nov"; overdue chip: "Overdue N days" (or "Overdue 1 day");
  - paused chip: "Paused";
  - history: "<name>, on behalf of <name>" and "Reassigned to <name>";
  - step card: "within N business days" or "within N calendar days".
- **Commits:** end every commit message with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Never commit `skills-lock.json` or `.gitignore`.
- **Backend tests:** run from `backend/` with `../.venv/Scripts/python -m pytest -q -p no:warnings <file>`. The frontend check is `npm run build` in `frontend/`.

## Review Focus

1. **A step that becomes current while the request is already on hold.** For example, a hold placed at step 1, then a release. The next step's clock must start on the day it becomes current and must not inherit `paused_on`. Covered in Task 2's `test_next_step_after_a_hold_starts_a_fresh_clock`.
2. **A delegate who is also a direct approver of the same step.** They must decide as themselves, with `on_behalf_of` NULL, and must not be recorded as acting for the away person. Covered in Task 3's `test_a_direct_approver_never_acts_on_behalf`.
3. **A request finishing, being cancelled or being reassigned.** Reminders for it must stop. Reminders are only enqueued for current steps of open runs, and pending ones are set to `cancelled` when the run finishes. Covered in Task 5's `test_finished_requests_get_no_more_reminders`.
4. **Changing a chain's time limit while requests are under way.** Runs keep the limit they copied at start. Covered in Task 1's `test_changing_a_limit_leaves_running_requests_alone`.
5. **A role step whose approvers include the delegate's own away person and others.** Reminders go to every eligible person exactly once per day, even when one person qualifies twice (directly and as a delegate). Covered in Task 5's `test_each_person_is_reminded_once_a_day`.

---

### Task 1: Step time limits and due dates

**Files:**
- Create: `supabase/migrations/20261105_approval_deadlines.sql`
- Modify: `backend/app/schemas/approvals.py`, `backend/app/routers/approvals.py` (`STEP_FIELDS`, `save_rules`, `_summaries`, `_request`)
- Test: `backend/tests/test_approval_deadlines.py` (new; reuse the helpers `rules`, `save`, `start`, `decide` and `inbox_ids` by importing them from `test_approval_engine`)

**Interfaces:**
- Produces:
  - SQL `fn_approval_due_on(p_organization_id UUID, p_from DATE, p_days SMALLINT, p_type TEXT) RETURNS DATE`. It returns NULL when `p_days` is NULL; for calendar days, `p_from + p_days`; for business days, `fn_add_business_days(...)`.
  - Columns `approval_steps.due_days`, `approval_steps.due_day_type`, `approval_run_steps.due_days`, `approval_run_steps.due_day_type`, `approval_run_steps.due_on DATE` and `approval_run_steps.paused_on DATE` (paused_on is used by Task 2).
  - The API fields `due_days` and `due_day_type` on step rules. Requests and inbox rows get `due_on` (an ISO date or null) and `overdue_days` (int, 0 when not overdue).

- [ ] **Step 1: Write the failing tests**

```python
def test_steps_save_a_time_limit(org):
    assert save(org.client, "award", [{"name": "Admin", "approver_role": "admin",
                                       "due_days": 3, "due_day_type": "business"}]).status_code == 200
    step = rules(org.client)["award"]["steps"][0]
    assert (step["due_days"], step["due_day_type"]) == (3, "business")

def test_time_limit_is_validated(org):
    for bad in [{"due_days": 0, "due_day_type": "business"}, {"due_days": 366, "due_day_type": "calendar"},
                {"due_days": 3}, {"due_day_type": "calendar"}, {"due_days": 3, "due_day_type": "weekly"}]:
        assert save(org.client, "award", [{"name": "A", "approver_role": "admin", **bad}]).status_code == 422

def test_calendar_due_date_is_set_when_a_step_becomes_current(service, org, pm, requester):
    # chain: PM (2 calendar days) then admin (5 business days)
    # start -> step 1 due_on == today + 2; inbox row for pm has due_on and overdue_days == 0
    # pm approves -> step 2 due_on == fn_add_business_days(org, today, 5)

def test_business_days_skip_weekends_and_holidays(service, org, pm, requester):
    # insert a holiday on the next business day after today; 1-business-day step
    # expected = the business day after that holiday (computed in Python, skipping Sat/Sun and the holiday)

def test_no_limit_means_no_due_date(service, org, pm, requester):
    # step without due_days -> due_on is None, overdue_days == 0

def test_overdue_days_count_from_the_due_date(service, org, pm, requester):
    # set approval_run_steps.due_on = today - 2 via service client -> GET request: overdue_days == 2

def test_changing_a_limit_leaves_running_requests_alone(service, org, pm, requester):
    # start with a 2-day limit, then save the chain with 10 days -> the running request's due_on is unchanged
```

- [ ] **Step 2: Run them and confirm they fail.** `pytest tests/test_approval_deadlines.py`. The expected failures are 422 or KeyError on `due_days`.
- [ ] **Step 3: Write the migration.**
  - Add the columns with checks: `due_days BETWEEN 1 AND 365`, `due_day_type IN ('business','calendar')`, and `(due_days IS NULL) = (due_day_type IS NULL)`.
  - Add `fn_approval_due_on`.
  - Re-create `fn_save_approval_chain` (it reads `due_days` and `due_day_type` from each step's JSON) and `fn_start_approval` (it copies both, and sets `due_on` on the first current step).
  - Re-create `fn_decide_approval`, which sets `due_on` on the step that becomes current when it advances.
  - Apply it to test.
- [ ] **Step 4: Update the API.**
  - Schema: add `due_days: int | None = Field(None, ge=1, le=365)` and `due_day_type: Literal["business","calendar"] | None`, with a validator that requires both or neither.
  - Router: add both to `STEP_FIELDS` and `save_rules`. `_summaries` and `_request` add `due_on` and `overdue_days`, computed with `max(0, (org_today - due_on).days)`. Get `org_today` from `fn_org_today` through one RPC per call.
- [ ] **Step 5: Run the file, `test_approval_engine.py` and `test_api.py`.** Expected: all pass.
- [ ] **Step 6: Commit** with the message "Approvals: per-step time limits and due dates".

### Task 2: Pause the clock on hold and clarification

**Files:**
- Create: `supabase/migrations/20261106_approval_pause_clock.sql`
- Modify: `backend/app/routers/approvals.py` (`_request` and `_summaries` add `paused`)
- Test: `backend/tests/test_approval_deadlines.py`

**Interfaces:**
- Consumes: `approval_run_steps.due_on`, `paused_on` and `fn_approval_due_on` from Task 1.
- Produces:
  - SQL `fn_approval_resume_clock(p_run_id UUID) RETURNS VOID`. For the current step with `paused_on` set, it moves `due_on` out by the paused days and clears `paused_on`.
    - Calendar steps: `due_on += today - paused_on`.
    - Business steps: `due_on = fn_add_business_days(org, due_on, fn_business_days_between(org, paused_on, today))`.
  - The API field `paused` (bool), which is true when the current step's `paused_on` is set.

- [ ] **Step 1: Write the failing tests**

```python
def test_hold_pauses_and_release_moves_the_due_date(service, org, pm, requester):
    # 10-calendar-day step; pm puts on hold -> GET: paused is True
    # set paused_on = today - 3 via service; pm releases hold -> due_on == original due_on + 3, paused False

def test_clarification_pauses_until_answered(service, org, pm, requester):
    # pm requests clarification -> paused; set paused_on = today - 2; requester answers -> due_on moved by 2 (business days for a business step)

def test_next_step_after_a_hold_starts_a_fresh_clock(service, org, pm, requester):
    # step 1 hold -> release -> approve; step 2 due_on computed from today, paused_on is None
```

- [ ] **Step 2: Run them and confirm they fail.**
- [ ] **Step 3: Write the migration.** Add `fn_approval_resume_clock`, then re-create:
  - `fn_decide_approval`: `on_hold` and `clarification_requested` set `paused_on = fn_org_today(org)` when it is NULL, and `hold_released` calls resume;
  - `fn_answer_approval_clarification`: it calls resume unless the run is still `on_hold`.

  Apply it to test.
- [ ] **Step 4: Add `paused` to `_request` and `_summaries`.**
- [ ] **Step 5: Run the deadlines and engine tests.** Expected: they pass.
- [ ] **Step 6: Commit** with the message "Approvals: pause the clock on hold and clarification".

### Task 3: Delegation

**Files:**
- Create: `supabase/migrations/20261107_approval_delegations.sql`
- Create: `backend/app/routers/delegations.py` (prefix `/approvals/delegations`; register it in `main.py` before `approvals.router`, so its paths win)
- Modify: `backend/app/schemas/approvals.py` (`DelegationIn`), `backend/app/routers/approvals.py` (`_is_approver`, history names)
- Test: `backend/tests/test_approval_delegation.py`; add the new routes to the permission matrix in `backend/tests/test_api.py`

**Interfaces:**
- Produces:
  - The table `approval_delegations`, with the columns as in the spec.
  - SQL `fn_save_delegation(p_organization_id, p_user_id, p_delegate_user_id, p_starts_on DATE, p_ends_on DATE, p_actor) RETURNS SETOF approval_delegations`. It raises PT422 for a self-delegation, a non-member delegate or `ends_on < starts_on`, and PT409 for an overlap with an uncancelled delegation of the same user.
  - SQL `fn_cancel_delegation(p_organization_id, p_delegation_id, p_actor)`.
  - SQL `fn_step_acting_for(p_organization_id UUID, p_role TEXT, p_approver_user_id UUID, p_user UUID) RETURNS UUID`. It returns NULL when `p_user` is a direct approver. Otherwise it returns the `user_id` of a direct approver whose active delegation (today between `starts_on` and `ends_on`, not cancelled) names `p_user`, or NULL. One hop only.
  - `fn_is_step_approver` is re-created to return `direct OR fn_step_acting_for(...) IS NOT NULL`.
  - The column `approval_decisions.on_behalf_of UUID`, which `fn_decide_approval` sets from `fn_step_acting_for`.
  - Routes:
    - `GET /approvals/delegations`: own delegations, or everyone's with `approvals.manage`;
    - `POST /approvals/delegations`: the body is `DelegationIn {user_id: UUID | None, delegate_user_id: UUID, starts_on: date, ends_on: date}`, and `user_id` other than the caller requires `approvals.manage`;
    - `DELETE /approvals/delegations/{id}`: returns 204 for the owner or `approvals.manage`.

    Each delegation row returns `id`, `user_id`, `user_name`, `delegate_user_id`, `delegate_name`, `starts_on`, `ends_on` and `active` (bool).
  - History items gain `on_behalf_of_name` (str or null).

- [ ] **Step 1: Write the failing tests**

```python
def test_delegate_sees_and_decides_on_behalf(service, org, pm, requester, colleague):
    # chain: named step for pm; pm delegates to colleague today..today+5
    # colleague's inbox has the request; colleague approves -> 200; history last item on_behalf_of_name == pm's name

def test_delegation_only_counts_inside_its_dates_and_until_cancelled(...):
    # starts tomorrow -> not in colleague's inbox; cancelled -> not in inbox

def test_delegate_cannot_approve_their_own_request(...):
    # pm delegates to requester; requester's own request at pm's step -> decide returns 403

def test_a_direct_approver_never_acts_on_behalf(...):
    # role step project_manager; pm delegates to colleague who is also project_manager -> colleague approves, on_behalf_of_name is None

def test_overlapping_and_invalid_delegations_are_refused(...):
    # second overlapping -> 409; self -> 422; ends before starts -> 422; non-member delegate -> 422

def test_no_second_hop(...):
    # pm -> colleague, colleague -> other: other does not see pm's request

def test_only_managers_set_delegations_for_others(...):
    # pm posts user_id=requester -> 403; admin (org.client) posts it -> 200
```

- [ ] **Step 2: Run them and confirm they fail.**
- [ ] **Step 3: Write the migration.** It holds the table (RLS on, no policies, access only through the service role, like the other approval tables), the functions above, `on_behalf_of`, and the re-created `fn_is_step_approver`, `fn_decide_approval` and `fn_approval_inbox` (the inbox uses `fn_is_step_approver`). Apply it to test.
- [ ] **Step 4: Build the router and schema.** In `approvals.py`, replace the body of `_is_approver` with an RPC to `fn_is_step_approver`, so Python and SQL can't drift, and add `on_behalf_of_name` through `_people`.
- [ ] **Step 5: Run the delegation, engine, deadlines and API tests.** Expected: they pass.
- [ ] **Step 6: Commit** with the message "Approvals: delegation while away".

### Task 4: Reassignment

**Files:**
- Create: `supabase/migrations/20261108_approval_reassign.sql`
- Modify: `backend/app/routers/approvals.py` (`POST /requests/{run_id}/reassign`, `can_reassign` in `_request`, `assigned_to_name` in history), `backend/app/schemas/approvals.py` (`ReassignIn {user_id: UUID, reason: str (1..2000, stripped)}`)
- Test: `backend/tests/test_approval_delegation.py`; add the route to the `test_api.py` matrix as `approvals.manage`

**Interfaces:**
- Consumes: `fn_approval_due_on` (Task 1).
- Produces:
  - SQL `fn_reassign_approval(p_organization_id UUID, p_run_id UUID, p_to_user UUID, p_reason TEXT, p_actor UUID) RETURNS SETOF approval_runs`. It raises:
    - PT409 when the run isn't open;
    - PT422 when the target isn't an active member, or the reason is blank;
    - PT403 when the target is the submitter and separation of duties is on.

    The current step gets `approver_role = NULL`, `approver_user_id = p_to_user`, `paused_on = NULL` and `due_on = fn_approval_due_on(org, today, due_days, due_day_type)`. It inserts a decision with action `reassigned`, `assigned_to = p_to_user` and `notes = reason`.
  - The column `approval_decisions.assigned_to`. The action check gains `'reassigned'`, and the reason check gains `'reassigned'`.
  - API: `can_reassign` (bool) on a request, and `assigned_to_name` on history items.

- [ ] **Step 1: Write the failing tests**

```python
def test_admin_reassigns_a_stuck_request(service, org, pm, requester, colleague):
    # reassign to colleague with reason -> colleague's inbox has it, pm's doesn't;
    # history last: action 'reassigned', assigned_to_name == colleague name, notes == reason; due_on restarted from today

def test_reassign_is_refused_when_it_should_be(...):
    # pm (no approvals.manage) -> 403; to submitter -> 403; to non-member -> 422; blank reason -> 422; finished run -> 409
```

- [ ] **Step 2: Run them and confirm they fail.**
- [ ] **Step 3: Write the migration and apply it to test.**
- [ ] **Step 4: Add the route, `can_reassign` and `assigned_to_name`.**
- [ ] **Step 5: Run the delegation, engine and API tests.** Expected: they pass.
- [ ] **Step 6: Commit** with the message "Approvals: reassign a request".

### Task 5: Reminders and notifications API

**Files:**
- Create: `supabase/migrations/20261109_approval_reminders.sql`
- Create: `backend/app/routers/notifications.py` (prefix `/notifications`; register it in `main.py`)
- Test: `backend/tests/test_approval_reminders.py`; add the new routes to the `test_api.py` matrix as member-only

**Interfaces:**
- Consumes: `due_on` and `paused_on` (Tasks 1–2), and `fn_is_step_approver` with delegation (Task 3).
- Produces:
  - `reminders.kind` gains `'approval_due'` and `'approval_overdue'`. Drop and re-add the check constraint by name: look up its name with `pg_constraint`, as `20261103` does for invoices.
  - `fn_enqueue_reminders` is re-created with one more insert. It covers every current step with `due_on` and `paused_on IS NULL` on a `pending` run, for each distinct eligible `recipient_user_id`: active members for whom `fn_is_step_approver` is true, excluding the submitter.
    - `approval_due` when `today = due_on - 1` (business steps: `today` is the business day before `due_on`), with the dedupe `approval_due:<run>:<position>:<due_on>:<user>`;
    - `approval_overdue` when `today > due_on`, with the dedupe `approval_overdue:<run>:<position>:<today>:<user>`.

    Both use `entity_type 'approval_run'`, the payload `{position, title, due_on, overdue_days}` and the channel `'both'`. Each inserted reminder also inserts a `notifications` row, which needs `INSERT ... RETURNING` in a CTE:
    - `notification_type 'approval_reminder'`, `reference_type 'approval_run'` and `reference_id` = the run;
    - title "Approval due tomorrow: <title>" or "Approval overdue N days: <title>" ("1 day" when N is 1).
  - `fn_approval_finished` and `fn_cancel_approval` are re-created to set pending `approval_*` reminders for the run to `cancelled`. `fn_reassign_approval` does the same for the old recipients. Re-create it from Task 4 in this migration.
  - Routes:
    - `GET /notifications?unread_only=false` returns `[{id, title, message, notification_type, reference_type, reference_id, is_read, created_at}]`, newest first, at most 50, for (the caller, the active organization);
    - `POST /notifications/{id}/read` and `POST /notifications/read-all` return 204;
    - `GET /notifications/unread-count` returns `{count}`.

- [ ] **Step 1: Write the failing tests**

```python
def test_reminder_the_day_before(service, org, pm, requester):
    # calendar step; set due_on = today + 1; rpc fn_enqueue_reminders -> one approval_due reminder + one notification for pm

def test_overdue_reminder_every_day_once(service, org, pm, requester):
    # due_on = today - 2 -> approval_overdue for pm; second enqueue the same day adds 0 rows for this run

def test_no_reminders_while_paused_or_for_the_submitter(...):
    # hold -> nothing; requester never in recipients

def test_each_person_is_reminded_once_a_day(...):
    # role step where colleague is a direct approver AND delegate of pm -> exactly one reminder row for colleague

def test_finished_requests_get_no_more_reminders(...):
    # overdue reminder pending -> approve to finish -> reminder status 'cancelled'; enqueue again -> none

def test_notifications_api(...):
    # pm GET /notifications has the reminder; unread-count 1; read -> 0; other tenant's client sees none
```

- [ ] **Step 2: Run them and confirm they fail.**
- [ ] **Step 3: Write the migration and apply it to test.**
- [ ] **Step 4: Build the notifications router**, with `require_member`. Filter by `ctx.user_id` and `ctx.organization_id` through the service client.
- [ ] **Step 5: Run the full backend suite.** Expected: everything passes.
- [ ] **Step 6: Commit** with the message "Approvals: in-app reminders for due and overdue steps".

### Task 6: Frontend, rules editor and request screens

**Files:**
- Modify: `frontend/src/lib/api.ts` (types), `frontend/src/pages/ApprovalRulesPage.tsx`, `frontend/src/pages/ApprovalsPage.tsx`

**Interfaces:**
- Consumes: the API fields from Tasks 1–4.
- Produces:
  - `ApprovalStepRule` gains `due_days: number | null` and `due_day_type: "business" | "calendar" | null`.
  - `ApprovalRequestRow` and `ApprovalRequest` gain `due_on: string | null`, `overdue_days: number` and `paused: boolean`.
  - `ApprovalRequest` gains `can_reassign: boolean`.
  - History items gain `on_behalf_of_name` and `assigned_to_name`.

- [ ] **Step 1: Add the types.**
- [ ] **Step 2: Rules editor.** Add a "Days to complete" number input (empty means no limit) next to a select with "Business days" (the default) and "Calendar days". The card text appends "within N business days" or "within N calendar days".
- [ ] **Step 3: Inbox and request panel.**
  - A `DueChip` component in `ApprovalsPage.tsx`:
    - "Paused" (grey) when `paused`;
    - else "Overdue N days" (red) when `overdue_days > 0`;
    - else "Due 12 Nov" (blue) when `due_on` is set, formatted with `formatDate`;
    - else nothing.
  - Show it in the inbox rows and the panel header.
- [ ] **Step 4: Reassign.** When `can_reassign`, show a "Reassign" button that opens a form in the panel: a member select (from `useMembers`, excluding the submitter) and a required reason. On success, refresh the request and the inbox queries.
- [ ] **Step 5: History labels.** Add `reassigned: "Reassigned"` to `HISTORY_LABELS`. Show "<actor>, on behalf of <name>" when `on_behalf_of_name` is set, and "Reassigned to <name>" for `reassigned`.
- [ ] **Step 6: Run `npm run build`.** Expected: it passes.
- [ ] **Step 7: Commit** with the message "Approvals UI: time limits, due chips, reassign".

### Task 7: Frontend, away and notifications bell

**Files:**
- Create: `frontend/src/components/NotificationsBell.tsx`, `frontend/src/components/AwayPanel.tsx`
- Modify: `frontend/src/lib/api.ts`, `frontend/src/lib/queries.ts` (`useDelegations`, `useNotifications`, `useUnreadCount`), `frontend/src/pages/Workspace.tsx` (the bell in the shell header; "Away" in the profile menu), `frontend/src/pages/AccountPage.tsx` (an "Away" section opening `AwayPanel` for yourself) and `frontend/src/pages/TeamPage.tsx` (a "Set away" row action for `approvals.manage`)

**Interfaces:**
- Consumes: the delegation routes (Task 3) and the notifications routes (Task 5).
- Produces:
  - `NotificationsBell({ organization, token })`: an unread badge that polls `unread-count` every 60 s, a dropdown of the latest notifications, a click that opens the request (navigates to Approvals with the request selected) and marks it read, and "Mark all read".
  - `AwayPanel({ organization, token, userId? })`: a `SidePanel` with from and to dates, a delegate select of active members other than the user, the current and upcoming delegations with "Cancel", and the API errors shown in a `Notice`.

- [ ] **Step 1: Add the API types and query hooks.** Use query keys `["delegations", orgId]`, `["notifications", orgId]` and `["notifications-unread", orgId]`.
- [ ] **Step 2: Build `NotificationsBell` and mount it in the Workspace header.**
- [ ] **Step 3: Build `AwayPanel`.** Open it from the profile menu for yourself, and from a Team row for others when the caller can manage approvals.
- [ ] **Step 4: Run `npm run build`.** Expected: it passes.
- [ ] **Step 5: Commit** with the message "Approvals UI: away and notifications bell".

### Task 8: Docs, migrations to dev and the end-to-end check

**Files:**
- Modify: `README.md` (the Approvals section: time limits, reminders, delegation, reassignment; one short paragraph)

- [ ] **Step 1: Update the README paragraph.**
- [ ] **Step 2: Apply all five migrations to dev** with `python scripts/migrate.py`. Expected: "applied" for 20261105–20261109.
- [ ] **Step 3: Run the full backend suite and `npm run build`.** Expected: all pass.
- [ ] **Step 4: Browser check against the test project**, with two members:
  - set a 1-day limit;
  - start a sample request;
  - see the due chip;
  - backdate `due_on`, run `fn_enqueue_reminders`, and check that the bell shows the reminder;
  - set away and check that the delegate decides "on behalf of";
  - reassign with a reason and check the history.
- [ ] **Step 5: Commit** with the message "Docs: approval deadlines, reminders, delegation".
