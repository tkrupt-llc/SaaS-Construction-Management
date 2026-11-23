# Tasks and schedule baseline (Task 7.9)

Option A, agreed with the user: a task list with dates and an approved baseline. No
Gantt chart, dependencies or file import.

## Goal

- a project editor lists a project's tasks with dates, phase, work breakdown item, cost
  code and responsible person;
- the schedule goes through the approval engine, which freezes the baseline dates;
- later dates are compared against the baseline.

## Sources and market check

- **Plan v1.8, Task 7.9:** tasks with dates and cost codes; Draft, Reviewed, Approved
  Baseline; progress compared against the baseline.
- **Features & Flow:** milestones and progress, not tasks. Those stay in Phase 9.
- **Northspyre:** tasks, milestones, timeline views, dependency and baseline tracking;
  a true Gantt chart is not confirmed. **Procore, Autodesk:** import Primavera and
  Microsoft Project. **Buildertrend:** phases, Gantt view, critical path.

## Decisions

- **Tasks stay in `tasks`.** Its bid-era fields (trade, phase, bid type) become optional,
  so a task can exist before bidding. Phase 8 decides whether one contract per task stays.
- **Who:** whoever can edit the project changes tasks and submits the schedule; the
  project team reads them.
- **Approval:** a new process, `schedule_baseline`, with no amount and one Admin step by
  default. In review is the plan's Reviewed stage, and tasks are locked during it.
- **Submit needs** at least one task, and dates on every task.
- **Approval** copies each task's dates to its baseline. Submitting again replaces it;
  each submission is kept in `schedule_baselines`.
- **Slip** is the end date minus the baseline end date, in calendar days.
- **Responsible person** must be on the project team.

## Data

Migration `20261132_schedule.sql`: new columns on `tasks`, `schedule_baselines`, team
read access, the in-use functions, `fn_project_schedule`, `fn_save_task`,
`fn_delete_task`, `fn_submit_schedule` and the finish hook.

## API

Under `/projects/{id}`: `GET /tasks`, `POST /tasks`, `PATCH /tasks/{task}`,
`DELETE /tasks/{task}`, `POST /schedule/submit`. Decisions use the approval routes.

## Screens

A Schedule tab after Budget: tasks grouped by phase with start, end, baseline end and
slip; a side panel to add or edit; Submit baseline; a status chip.

## Later

- Dependencies, a timeline view, subtasks, Microsoft Project or P6 import, if pilots ask.
- Vendor on a task (Phase 8). Milestone, required documents, inspection and payment
  eligibility (Phase 9). This differs from Plan v1.8; record it in v1.9.
- Working-day slip, using the company calendar.
