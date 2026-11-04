# Tax codes (Task 7.3)

Phase 7, third task. The smallest version that works, agreed on 2026-11-04: a
company list of tax codes and a default per project. Later records (budgets,
contracts, invoices) use these codes when they are built, so nothing is calculated
yet.

## Goal

- a company keeps a short list of tax codes, each with a name and a rate;
- one code is the company default; every company starts with **No tax 0%**, so a
  company that does not track tax needs no setup;
- a project uses the company default or picks its own code.

## Sources and market check

- **Plan v1.8, Task 7.3:** "Rates, rules, inclusive or exclusive, at organization
  and project level (#24)", 10 hours. Rules and inclusive or exclusive move to the
  later list below, so plan v1.9 should change this line.
- **Pre-Phase 3 decisions:** tax is set at company, project and contract level and
  frozen at contract signing. The contract level comes with Task 8.11.
- **Procore:** company tax codes with a default, switched on per project.
- **Autodesk:** per-project tax formulas. **Sage 300:** tax groups per job and cost
  type. **Northspyre:** nothing public on tax.

## Decisions

- **Permission:** the existing Manage organization. Any member reads the list.
- **Project level:** whoever can edit the project picks the code, on the project's
  Settings tab. Blank means the company default.
- **Rates:** 0 to 100 with up to three decimals (New York City is 8.875%).
- **Editing a rate** is allowed: contracts will freeze their rate at signing.
- **Turning off or deleting:** refused for the company default and for a code a
  live project uses. There is always exactly one default, and it is always active.
- **Old field:** `organization_settings.default_tax_rate` stays unused; Task 8.11
  replaces it and widens `contracts.tax_rate` to three decimals.

## Data

Migration `20261128_tax_codes.sql`.

| Table | Columns |
|---|---|
| `tax_codes` (new) | `id`, `organization_id`, `name`, `rate` NUMERIC(6,3), `is_default`, `is_active`, timestamps |
| `projects` (added) | `tax_code_id`, null for the company default; cleared if the code is deleted |

Names are unique per company (case-insensitive) and only one code can be the
default. Same-organization and RLS rules follow `cost_types`.

## API

| Route | Who | What |
|---|---|---|
| `GET /tax-codes` | any member | The list, default first, with `in_use` |
| `POST /tax-codes`, `PATCH /tax-codes/{id}`, `DELETE /tax-codes/{id}` | Manage organization | Add, edit, delete |
| `GET /projects/{id}/tax` | can see the project | The project's choice and the code in effect |
| `PUT /projects/{id}/tax` | can edit the project | Set the code, or null for the company default |

## Screens

- **Settings, Organization** (with Manage organization): a Tax codes card, with Default,
  Off and In use badges and a side panel for name, rate, Active and Company default.
- **Project page, Settings tab:** a Tax code dropdown, read-only for those who
  cannot edit the project.

## Later, if pilots ask

Taxing only some cost types; inclusive or exclusive amounts; gross or net of
retention; several rates on one line; future-dated rates; state rules.

## Tests

Seeds for new and existing companies; rates and names; one default; refused turn
off and delete; other organizations' codes refused; every route's access; project
choice and company default fallback. Then the full suite, frontend build and a
browser check.
