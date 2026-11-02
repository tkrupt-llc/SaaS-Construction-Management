# Projects (Task 7.1)

Phase 7, first task, built first under plan v1.8 (core features first). Phase 6
(feasibility) comes next and converts approved opportunities into projects.

## Goal

Projects become the record that budgets, bids, contracts, invoices and approvals
attach to. A company can create projects, give each a team with project roles,
and route approvals to "this project's PM".

Success:

- members see only the projects they work on, and admins see all;
- a project has a team where one person can hold several roles;
- an approval step can target a project role;
- companies set up their own project types, phases and roles.

## Decisions

These were agreed in conversation on 2026-10-30, after comparing Procore and
Autodesk Construction Cloud.

- **Visibility:** members see only projects whose team they are on. The "View all
  projects" permission sees every project, and the "Manage all projects"
  permission sees and edits every project. Both are given to Admin by default.
- **Project roles:**
  - one person can hold several roles on a project;
  - several people can share a role.
- **Project roles don't grant permissions.** They decide:
  - who is on the team, and so who sees the project;
  - who approvals go to;
  - who is shown as the project's PM and so on.

  What a person may do still comes from their company role.
- **Who edits a project:** anyone with "Manage all projects", or a team member
  who holds a project role marked "Manages the project" (Project Manager by
  default). Editing covers the details, phase, team and archiving.
- **Creating a project:** needs the "Create projects" permission (Admin and
  Project Manager by default). The creator joins the team, with the project role
  they pick on the form (default Project Manager).
- **Phases are work phases**, as in the End-to-End Flow (section 6): each
  project's own breakdown of the work (for example Horizontal Development and
  Vertical Construction), which budgets, bid packages, milestones and tasks hang
  under later. Several can run at once. A new project starts with a copy of its
  type's phases; its team can rename, add, reorder or remove them.
- **Progress stays on the fixed status:** Planning, Active, On hold, Completed or
  Cancelled (the existing column), which does the job of Procore's project
  stages. Custom stages are a later option (see Out of scope).

## Starter setup for every new organization (and existing ones)

Project types follow the End-to-End Flow's opportunity types (section 1), each
with starter work phases:

| Project type | Starter work phases |
|---|---|
| Raw land acquisition | Acquisition and due diligence; Entitlements |
| Horizontal land development | Site preparation; Infrastructure; Plot handover |
| Vertical residential development | Site and infrastructure works; Building construction |
| Commercial development | Site and infrastructure works; Building construction; Fit-out |
| Infrastructure development | Enabling works; Main works |
| Renovation or redevelopment | Strip-out and demolition; Renovation works |
| General contracting | Construction |

Starter project roles: Project manager (manages the project), Construction
manager, Procurement manager, Cost controller, Site engineer, Consultant.
Companies add others from the End-to-End Flow (section 4.2) as needed. Vendor is
never a project role: vendors work through secure links.

All three lists can be edited per company. A type, phase or role in use cannot be
deleted, only deactivated: it no longer appears for new choices, and existing
records keep it.

## Data

One migration, `20261115_projects.sql`.

| Table | Purpose | Key columns |
|---|---|---|
| `project_types` | A company's project types | `id`, `organization_id`, `name`, `sort_order`, `is_active` |
| `project_type_phases` | A type's starter phases, copied to new projects | `id`, `organization_id`, `project_type_id`, `name`, `position` |
| `project_phases` | A project's own work phases | `id`, `organization_id`, `project_id`, `name`, `position` |
| `project_roles` | A company's project roles | `id`, `organization_id`, `key`, `name`, `manages_project` (bool), `sort_order`, `is_active` |
| `project_members` | Who is on a project's team | `project_id`, `organization_id`, `user_id`, `added_by`, `added_at` |
| `project_member_roles` | The roles each team member holds | `project_id`, `organization_id`, `user_id`, `project_role_id` |

Added to `projects`:

- `project_type_id`, `current_phase_id` (one of the project's own phases, as a marker);
- `client_name`, `developer_name`, `general_contractor_name`, `construction_manager_name` (text; vendor links come in Phase 8).
  Changed 2026-11-02: Developer was dropped from the form and the API (a developer company is itself the
  developer, and for a contractor the client is usually the developer); the `developer_name` column stays, unused.

Existing columns stay as they are: address, city, state, ZIP, dates, status,
archive. The old `budget` column is left unused, and budgets come in Task 7.5.

Rules:

- **Team members:**
  - every team member must be an active member of the organization;
  - a team member may hold no role ("team member"), one role, or several.
- **Projects that already exist** (in dev and test) get the creator added to the
  team, so nobody loses sight of them. Their type and phase stay empty until
  someone edits them. New projects require a type.
- **Plan limit:** the project limit (`max_active_projects`) is already enforced.
  Check the dev and test subscriptions' limits, and raise them for dev and test
  if they block testing.
- **Visibility in the database:**
  - a helper `fn_user_can_see_project(org, project, user)` returns true for team
    members and holders of "View all projects" or "Manage all projects";
  - the projects read policy for signed-in users uses it;
  - project child tables follow in the phases that build them.

## Permissions

New entries in the permission catalog:

| Key | Label | Default roles |
|---|---|---|
| `projects.view_all` | View all projects | Admin |
| `projects.manage_all` | Manage all projects | Admin |
| `projects.create` | Create projects | Admin, Project Manager |
| `projects.setup` | Manage project setup (types, phases, roles) | Admin |

## Approvals targeting a project role

- **Step target:** a step's approver can be a company role, a named person, or a
  project role. The new column is `approval_steps.approver_project_role_id`, also
  copied to `approval_run_steps`. Exactly one of the three is set.
- **Who approves:** for a project-role step, the approvers are the team members
  of the request's project who hold that role. Delegation and reassignment work
  the same as for other steps.
- **Requests without a project:** a request whose chain has a project-role step
  but no project is refused at start ("This approval needs a project"). Modules
  that start approvals for projects (change orders, invoices, awards) always pass
  their project.
- **Engine changes:** the approver check (`fn_is_step_approver`) gains the
  project role and the project. Every caller is updated, so the inbox, decisions,
  reminders and emails all follow:
  - `fn_decide_approval`;
  - `fn_approval_inbox`;
  - `fn_step_acting_for`;
  - `fn_enqueue_approval_reminders`;
  - the approval email trigger;
  - the request API.
- **Approval rules screen:** the step editor's "Approved by" list gains a
  "Project role" group.

## API

| Method and path | Who | Purpose |
|---|---|---|
| `GET /projects` | member | Projects the caller can see; filters `status`, `type`, `phase`, `search`; includes `archived=true` |
| `POST /projects` | projects.create | Create; body includes `my_project_role_id` |
| `GET /projects/{id}` | can see | Details, type, phase, team with roles, `can_edit` |
| `PATCH /projects/{id}` | can edit | Details, status, current phase |
| `GET/POST/PATCH/DELETE /projects/{id}/phases` | can edit (read: can see) | The project's work phases: add, rename, reorder, remove (a phase in use cannot be removed) |
| `POST /projects/{id}/archive`, `/restore` | can edit | Archive or restore |
| `PUT /projects/{id}/team/{user_id}` | can edit | Add a team member or set their roles (body: `project_role_ids`) |
| `DELETE /projects/{id}/team/{user_id}` | can edit | Remove from the team; the last member who manages the project cannot be removed unless the caller has Manage all projects |
| `GET/POST/PATCH/DELETE /projects/setup/types`, `/types/{id}/phases`, `/roles` | projects.setup to change; any member to read | Project setup |

The existing project overrides for approval chains and settings keep their
endpoints. The project page uses them.

## Screens

- **Main menu: Projects**, after Approvals.
  - A list using the shared table: name, type, phase, status, PM, dates.
  - Filters for status, type and phase, and "Show archived".
  - "New project" for those who can create.
- **New project:** a side panel with name, type (its phases are copied in), status, location, client, general contractor, construction
  manager, dates, description, and "Your role on this project".
- **Project page:** header with name, status, phase and type, then tabs:
  - **Overview:** details, editable by those who can edit;
  - **Phases:** the project's work phases;
  - **Team:** members and their roles, add or remove people, change roles;
  - **Approval rules:** this project's chain overrides, using the existing
    editor, for those with approvals.manage;
  - **Settings:** project-level setting overrides, using the existing settings
    form at project level.
- **Settings, Project setup** (for projects.setup): types with their phases, and
  project roles, each with add, rename, reorder and deactivate.
- **Command bar:** "Projects" and each project the caller can see.

## Out of scope

- Default milestones per type (Task 7.9).
- Budget and cost codes (Tasks 7.2 and 7.5).
- Funding source (Phase 6).
- Currency per project (after launch).
- Project roles granting permissions.
- Restricting child records (documents, tasks) by team. Each phase that builds
  them uses `fn_user_can_see_project`.
- Project templates beyond type and phases.
- Deleting projects (archive only).
- A map view.
- Later, if customers ask: custom project stages as in Procore (for example
  Bidding, Not awarded, Warranty), each mapped to one of the five fixed statuses so
  plan limits and archiving keep working (about 3 to 4 hours).

## Tests (backend, pytest against the test project)

- **Visibility:**
  - a team member sees the project; a non-member doesn't, in the list or by id;
  - View all and Manage all see every project;
  - another organization sees none.
- **Create:**
  - needs projects.create;
  - the creator joins with the chosen role;
  - a type is required and the project starts with a copy of its type's phases;
  - the plan limit still applies.
- **Edit:**
  - the PM on the team can edit and a Site Engineer can't;
  - Manage all can edit any project;
  - work phases can be added, renamed and reordered; the current phase must be
    one of them.
- **Team:**
  - add, set several roles, and remove;
  - non-members of the organization are refused;
  - the last managing member is kept.
- **Setup:**
  - starter lists are seeded for new and existing organizations;
  - an in-use type, phase or role can't be deleted, only deactivated;
  - only projects.setup can change setup.
- **Approvals:**
  - a project-role step goes to the project's role holders only (another
    project's PM doesn't see it);
  - delegation covers it;
  - a project-role chain without a project is refused at start;
  - reminders and emails reach the right people.
- **Cross-tenant tests** for every new table and endpoint, plus the permission
  matrix and the API route list.
- **Frontend:** `npm run build`, and a browser check that creates a project, adds
  a team and routes an approval to "this project's PM".
