# Steps that need more than one approval (Task 7.11)

Option A, agreed with the user on 2026-11-23.

## Goal

A step can need several approvals, in any order, from the people who hold its role.

## Sources and market check

- **Plan v1.8, Task 7.11:** a step completes when all approvers agree, or at least N.
- **Procore:** "first responder decides" or "multiple responders decide"; parallel
  responders in financial tools. **Autodesk:** document reviews take all key reviewers
  or a minimum number from a group. **Northspyre, Buildertrend:** not found.

## Decisions

- **One approver per step, as before** (company role, project role or person), plus
  approvals needed: 1, 2 to 10, or everyone with the role. A step for one person needs one.
- **Capped** at the people able to approve when each decision is made: not the
  submitter under separation of duties, not someone who approved an earlier step when
  one step per person is on. So a step can always finish.
- **Each person counts once**, including a delegate standing in. One rejection ends the
  request. An adjusted amount applies to the approvals after it.
- **Reassigning** hands the step to one person, who alone decides it.
- **Notifications** go out when a step becomes current, not after each approval;
  reminders skip people who have already approved.
- **Not built:** several different roles on one step (option B), if a pilot needs it.

## Data and API

Migration `20261138_approval_step_counts.sql`: `approval_steps.approvals_needed`,
`approval_run_steps.approvals_wanted` and `approvals_given`, `fn_step_approvals_needed`,
`fn_approved_this_step`, and new versions of the chain, start, decide, reassign, inbox,
email and reminder functions. Rules take `approvals_needed`; a request's steps show
given, needed and who approved.
