# Task 10.2 — Reports (option B)

## Scope

- **Project report.** A printable page at `/projects/{id}/report`, opened from the **Report** button in the project header. The browser prints it or saves it as a PDF, so there is no server PDF library.
- **Excel downloads.**
  - The whole project in one workbook.
  - The portfolio as a single sheet.

Scheduled report emails and a report builder are out of scope until a pilot asks for them.

## Project report

**Period.** The period defaults to the first of this month through today, and both dates can be changed. These parts use the period:

- changes approved in it
- invoices dated in it
- payments made in it

**As of today.** Everything else shows today's figures:

- the summary
- the budget by cost code
- contracts
- cash flow
- late items

**Sections, in order:**

1. **Header:** organization, project, address, client, the period, and the date the figures are as of.
2. **Summary:**
   - current and original budget
   - committed and percent committed
   - forecast and variance
   - approved cost, paid, approved not yet paid
   - retention held
   - cost to complete
3. **Budget by cost code:** original, changes, budget, committed, approved, paid, forecast, variance, with a total row.
4. **Cash flow:** the dashboard chart.
5. **Contracts:** signed, active and completed contracts. Each shows value (and the original value when it has changed), billed, percent billed, retention held and paid, with totals.
6. **Changes approved in the period:** budget changes (by their update date) and contract change orders (by decision date).
7. **Invoices in the period:** cancelled invoices are left out. Each shows gross, retention, payable and paid, with totals.
8. **Payments in the period:** confirmed payments only, with a total.
9. **Late items:** tasks past their end date, and approved invoices past due with money left to pay.

## Excel

**`GET /projects/{id}/export.xlsx`** gives one workbook with these sheets:

- Summary
- Budget
- Contracts
- Changes
- Invoices
- Payments

It covers all dates. Money columns are formatted as numbers, dates are real dates, and headers are frozen. The Budget, Contracts, Invoices and Payments sheets end with a total row.

**`GET /portfolio/export.xlsx`** has the same rows as the Home Portfolio card, with a total row.

## Data and access

- `fn_project_report(org, project, actor, from, to)` returns everything as JSON. It checks access through `fn_project_dashboard`, so a project the member cannot see returns 404.
- A start date after the end date returns 422.
- All three routes are open to any member of the organization. What each member sees is limited to the projects they can see.
