# Approval deadlines, reminders, delegation and reassignment

Phase 4, first piece. Builds on the Phase 3 approval engine
(`20261101_approval_engine.sql` to `20261104_approval_review_rules.sql`).
The email service comes after this; until then reminders are in-app only.

## Goal

Approvals stop getting stuck:

- each step can have a time limit, and late steps are visible;
- approvers are reminded before the limit and every day after it;
- someone who is away can hand their approvals to a colleague;
- an admin can move a stuck request to another person.

Success: a request whose approver is away or slow still reaches a decision,
and everyone can see who is late without asking.

## Decisions

- **Time limit per step:** "Days to complete: N, calendar days or business days",
  chosen per step, as in Procore. Default unit: business days. No limit is the
  default (the field is empty).
- **Business days** skip weekends and the organization's holidays
  (`fn_is_business_day`, `fn_add_business_days`). "Today" is in the
  organization's timezone.
- **Reminders:** one the day before the due date, then one every day while the
  step is overdue, until it is decided. No cap. No escalation to a manager.
- **The clock pauses** while the request is on hold or waiting for a
  clarification answer, and the due date moves out by the time paused.
- **Reminders are in-app for now.** They are also queued in `reminders` so the
  email service can send them later without changes here.

## Data

One migration, `20261105_approval_deadlines_delegation.sql`.

### Step time limits

`approval_steps` and `approval_run_steps` (the run copies the step, as it does today):

| Column | Type | Notes |
|---|---|---|
| `due_days` | SMALLINT, NULL | 1 to 365. NULL = no limit |
| `due_day_type` | VARCHAR(10), NULL | `business` or `calendar`; set exactly when `due_days` is |

`approval_run_steps` only:

| Column | Type | Notes |
|---|---|---|
| `due_on` | DATE, NULL | Last day to decide, in the organization's timezone. Set when the step becomes current |
| `paused_on` | DATE, NULL | Set when the clock pauses; cleared on resume |

Due date rule: when a step becomes current on day D, `due_on` is D + N days
(calendar), or `fn_add_business_days(org, D, N)` (business). A step is overdue
when today > `due_on`.

Pause rule: going on hold or asking for clarification sets `paused_on = today`.
Releasing the hold or answering the clarification moves `due_on` out by the days
between `paused_on` and today (business days counted the same way as the
step's unit) and clears `paused_on`.

### Delegations

New table `approval_delegations`:

| Column | Type | Notes |
|---|---|---|
| `id` | UUID | |
| `organization_id` | UUID | |
| `user_id` | UUID | The person who is away |
| `delegate_user_id` | UUID | Who acts for them; must be an active member; not `user_id` |
| `starts_on`, `ends_on` | DATE | Inclusive; `ends_on >= starts_on` |
| `created_by`, `created_at` | | |
| `cancelled_at` | TIMESTAMPTZ, NULL | Cancelling keeps the row for the history |

Rules:

- At most one active, uncancelled delegation per person for any given day
  (checked in the save function).
- One hop only: if the delegate is also away, their own delegation is not followed.
- While a delegation is active, the delegate can see and decide everything the
  away person could: role steps and steps naming them.
- The away person keeps their own access.

### History

`approval_decisions` gets two nullable columns and one new action:

| Column / value | Notes |
|---|---|
| `on_behalf_of` UUID | Set when a delegate decides. Shown as "Sam Lee, on behalf of Alex Admin" |
| `assigned_to` UUID | Set by the `reassigned` action |
| action `reassigned` | Notes (the reason) are required |

### Reminders

`reminders.kind` adds `approval_due` and `approval_overdue`.

- `fn_enqueue_reminders` (already scheduled every 15 minutes) adds, for every
  current, unpaused step with a `due_on`:
  - `approval_due` on the day before `due_on` (the business day before, for
    business-day steps);
  - `approval_overdue` on each day after `due_on`.
- Recipients: everyone who can decide the step today (role holders or the named
  approver, plus active delegates), except the submitter.
- `dedupe_key`: `approval_due:<run>:<position>:<due_on>` and
  `approval_overdue:<run>:<position>:<date>`, so each person gets one reminder
  per day.
- Each reminder row also inserts an in-app `notifications` row straight away.
- Rows are queued with channel `both`. The email worker (the next piece) will
  skip email for reminders more than a day old, so switching email on does not
  send a backlog.

## Engine changes

The functions below are re-created in the new migration.

- `fn_save_approval_chain` stores `due_days` and `due_day_type`.
- `fn_start_approval` copies them, and sets `due_on` on the first current step.
- `fn_decide_approval`:
  - sets `due_on` on the next step when the request advances;
  - sets `paused_on` on hold and on clarification;
  - accepts a delegate as a decider and records `on_behalf_of`.
- The hold release and the clarification answer resume the clock.
- `fn_can_decide` (or the check inside `fn_decide_approval`) treats an active
  delegate like the person they stand in for.
- Separation of duties and "one approval per person" apply to the delegate
  personally: a delegate cannot approve a request they submitted.
- New `fn_reassign_approval(org, run, to_user, reason, actor)`:
  - only for open requests;
  - the current step's approver becomes `to_user` (approver role cleared);
  - `due_on` restarts from today with the step's full time limit;
  - writes a `reassigned` history row.

  It refuses when `to_user` is the submitter and separation of duties is on, or
  when `to_user` is not an active member.
- `fn_approval_inbox` includes requests the caller can decide as a delegate,
  and returns `due_on`.

## API

| Method and path | Who | Purpose |
|---|---|---|
| `PUT /approvals/rules/{process}` | approvals.manage | Steps accept `due_days`, `due_day_type` |
| `GET /approvals/inbox`, `GET /approvals/requests/{id}` | as today | Add `due_on`, `overdue_days`, `paused`; history adds `on_behalf_of_name`, `assigned_to_name` |
| `POST /approvals/requests/{id}/reassign` | approvals.manage | Body: `user_id`, `reason` |
| `GET /approvals/delegations` | member | Own delegations; with approvals.manage, everyone's |
| `POST /approvals/delegations` | member for self; approvals.manage for others | Body: `user_id`?, `delegate_user_id`, `starts_on`, `ends_on` |
| `DELETE /approvals/delegations/{id}` | owner or approvals.manage | Cancels it |
| `GET /notifications` | member | Caller's notifications in the active organization, newest first |
| `POST /notifications/{id}/read`, `POST /notifications/read-all` | member | Mark read |

## Screens

- **Approval rules, step editor:** "Days to complete [N] [Business days ▾]".
  The step card shows "within 3 business days".
- **Approvals inbox and request panel:**
  - a "Due 12 Nov" chip, which turns red as "Overdue 2 days";
  - "Paused" while on hold or awaiting clarification;
  - a "Reassign" action for approvals.manage (pick a member, reason required);
  - history shows "on behalf of" and "reassigned to".
- **Away / delegation:** a small "Away" section in the user's profile menu (dates
  and delegate). Admins also get it on a member's row in Settings > Team.
- **Notifications:** a bell in the app shell with an unread count, a list, a
  link to the request and "Mark all read".

## Out of scope

- Sending email (the next piece: the email service).
- Escalation to a manager when overdue.
- Per-user notification preferences.
- Delegation chains (more than one hop).
- Delegation limited to one process or project.
- Hour-level deadlines.

## Tests (backend, pytest against the test project)

- **Due dates:**
  - calendar and business days;
  - business days skip weekends and a seeded holiday;
  - set on start and on advance;
  - none when the step has no limit.
- **Pause:** on hold and on clarification the date moves out by the paused days;
  no reminders while paused.
- **Reminders:**
  - `approval_due` the day before;
  - `approval_overdue` on each overdue day;
  - running the enqueue twice in a day adds nothing;
  - a notification row per reminder;
  - the submitter is never reminded.
- **Delegation:**
  - the delegate sees and decides the request, recorded on behalf of the away person;
  - the delegation is inactive outside its dates and after cancelling;
  - the delegate cannot approve their own request;
  - overlapping delegations are refused;
  - no second hop;
  - only approvals.manage can set one for someone else.
- **Reassignment:**
  - the step moves, the reason is recorded, and the due date restarts;
  - refused without approvals.manage, to the submitter or to a non-member;
  - refused on finished requests.
- **API:** permission matrix entries for the new routes (`test_api.py`).
- **Frontend:** `npm run build` passes. A browser check of the step editor, the
  inbox chips, reassign, away and the bell.
