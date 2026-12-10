# Phase 6: Opportunities and feasibility

Phase 6 follows the End-to-End Construction Development System Flow, steps 1, 2 and 5. An opportunity is recorded, costed and tested, then approved or rejected through go/no-go. An approved opportunity converts into a project, and its estimate becomes the draft budget.

## Decisions

- Opportunities are their own records with their own menu item, and convert into a project. This follows the System Flow doc rather than Buildern's "lead is a project" model.
- The base schema's `opportunities`, `feasibility_scenarios`, `v_feasibility_metrics` and `fn_feasibility_cash_flow` are used as they are. There is no bill of quantities and no cost library.
- Costs are entered in nine categories: land, legal and due diligence, entitlements, horizontal, vertical, professional fees, financing, marketing and sales, contingency.
- Revenue is entered as units × price per unit, plot sales, and recurring income (rent, commercial leasing, parking, service charges) with an occupancy %.
- Results come from the base schema's monthly cash model:
  - total development cost
  - gross development value
  - profit and margin
  - return on cost
  - IRR and NPV
  - break-even price per unit and break-even occupancy
  - cost per unit and per sq ft
  - peak cash (funding required), with a debt and equity split
- Every opportunity has a base case. Each other scenario is a full copy of the base case with one named change, and can then be edited:
  - Best: costs −5%, revenue +10%.
  - Worst: costs +10%, revenue −10%, 6 months longer.
  - Delayed construction: 6 months longer.
  - Higher material cost: construction +15%.
  - Lower selling price: prices −10%.
  - Higher interest rate: financing +25%, discount rate +2 points.
  - Lower occupancy: −15 points.
  - Custom: a plain copy.
- Checks are rule-based, not AI:
  - cost categories with no cost
  - low contingency
  - weak margin
  - high financing share
  - no revenue
  - a scenario that loses money
  - cost per unit far from past opportunities of the same type
- Targets for the checks are company settings: minimum contingency 5%, minimum margin 15%, maximum financing 10%.
- Go/no-go uses the existing `go_no_go` approval process with no project. The default chain stays "Admin approval"; companies set Development → Finance → Executive in Approval rules. The base schema's `feasibility_reviews` table is not used.
- The approval request shows the base case, each scenario's profit, margin and IRR, and the checks.
- Statuses:
  - Set by hand: New, Under evaluation, On hold.
  - Sending for go/no-go sets Feasibility in progress.
  - An approved go/no-go sets Approved; a rejected one sets Rejected.
  - Withdrawing the request sets Under evaluation.
- Edits are locked while a go/no-go is in review, and after approval or rejection.
- Converting needs `projects.create`. It creates the project with the project type of the same name (else the first active type) and its phases, adds the converter as project manager and the owner to the team, and starts a draft budget on cost codes 01–09. The 09 line is marked contingency. The budget then goes through the usual budget approval.
- Permissions:
  - `opportunities.manage`: create, see and edit all. Given to Admin and Development Manager.
  - `opportunities.view_all`: read all. Given to Executive, Finance Manager and Auditor.
  - An opportunity's owner can always see and edit it.
- The funding plan (doc step 3) and the AI review (doc step 2.5) are later work.

## Approaches considered

- **Separate opportunity, then convert.** Chosen; it matches the System Flow doc.
- **A project with a pipeline status** (Northspyre Plan, Buildern). Fewer parts, but the user chose the System Flow doc.
- **Bill of quantities with a cost library** (Financial Arm doc). Dropped: there are no quantities before go/no-go, and the gap analysis says to defer the library.
