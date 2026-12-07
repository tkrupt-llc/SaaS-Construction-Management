# Task 10.1: dashboards and forecast (option B)

Chosen 2026-12-07: project dashboard + portfolio + cash flow + budget alerts (~18h). Delay engine,
delay-cost estimate and project profit wait for pilots (profit needs a revenue field nobody enters yet).

## Money on one project
From the approved budget (`v_budget_line_status`), the project's signed and closed contracts and their invoices:

| Figure | Rule |
| --- | --- |
| Original budget, budget | Sums of the approved budget's lines (budget = revised, with approved changes) |
| Committed, uncommitted | Signed contracts allocated to lines; the rest of the budget |
| In review | Gross of invoices submitted or on hold |
| Approved cost, paid | As on the budget lines (approved invoices; payments' share without tax and retention, plus released retention) |
| Outstanding payables | Approved invoices' payable amount less what is paid |
| Retention held | As on the contract page: retention on invoices not rejected or cancelled, less releases |
| Forecast at completion | Sum of the lines' forecast (Task 7.6: committed + expected remaining) |
| Cost to complete | Forecast at completion − approved cost |
| Variance | Budget − forecast; variance % = (forecast − budget) / budget |
| Pending change orders | Count and sum of change orders waiting for a decision |
| Overdue payments | Approved invoices past their due date with something left to pay |
| Late tasks | Tasks past their end date that are not completed or cancelled |

## Cash flow
Twelve months: the last six show payments made (confirmed, by payment date); this month and the next five show
what is expected: approved invoices left to pay by due date, and milestones not yet done by due date. Anything
already due falls in this month. Spend with no date (uncommitted budget, lines without milestones) is not placed.

## Where it shows
- Project Overview tab: the figures as tiles and the cash-flow chart, above the project details.
- Home: a Portfolio card replaces Budget health: one row per visible project with an approved budget
  (budget, forecast, variance %, committed %, paid, invoices in review, overdue payments, pending change orders,
  late tasks), totals, and the cash flow of all those projects together.

## Budget alerts
- Organization setting `budget_alert_percent` (default 5): a project is flagged when its forecast is that many
  percent or more over its budget. Settings → Organization.
- Flagged projects show in red on the portfolio and as "Check budget" in Pending tasks.
- The email worker checks every few hours: a project that newly crosses the line sends one alert
  (notification kind `budget_alert`, email + bell, per member preferences) to the organization's owners and
  admins and the project's team. It alerts again only after the project drops back under and crosses again.
  Closed projects are not checked.
