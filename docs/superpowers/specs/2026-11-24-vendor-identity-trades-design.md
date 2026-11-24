# Vendor identity and trades (Task 8.1)

Agreed with the user on 2026-11-24.

## Decisions

- **Vendors are separate per company** (#29). Each vendor record belongs to one company
  and nothing is shared. Vendors act through secure links, not logins. A vendor network
  can follow if pilots ask.
- **One award and one contract per bid package**, not per task. A package can cover
  several tasks and a task can have several packages. Built with bidding (8.4, 8.9, 8.11),
  which reworks the old one-task-one-award rules.
- **Purchase orders** are a contract kind alongside subcontracts (Features & Flow). The
  plan does not spell this out; cover it in 8.10 and 8.11.
- **Trades** (#30): a starter list shared by every company. A company adds its own and
  turns off those it does not use. The old due diligence/development setting is dropped,
  because projects have their own phases.
- **Manage vendors** is a new permission for Admin and Procurement Manager.

## Sources and market check

- **Features & Flow:** vendors with profiles and categories (civil, MEP, finishing);
  packages, quotes, then a subcontract or PO linked to cost codes and budget lines.
- **Northspyre:** a directory of the firm's own vendors, plus a separate marketplace.
  **Procore:** a company directory; network details are copied once. **Buildertrend:**
  each builder's own list. **JobTread:** vendor records with compliance dates.

## Data and API

Migration `20261140_trades.sql`: `trades.organization_id` (empty = starter list),
`organization_hidden_trades`, `fn_trade_rows`, `fn_save_trade`, `fn_delete_trade`, and a
check that a record uses a starter trade or its own company's.
`GET` and `POST /trades`, `PATCH` and `DELETE /trades/{id}`.

## Screens

Settings, Trades: the list with Starter or Yours, and Off. Starter trades can be turned
off but not renamed or deleted.
