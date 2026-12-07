from datetime import date
from typing import Literal
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException
from postgrest.exceptions import APIError

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_permission, require_visible_project
from ..schemas.approvals import ApprovalChainSave, ApprovalDecisionIn, ApprovalNoteIn, ReassignIn
from .bids import _signed

router = APIRouter(prefix="/approvals", tags=["approvals"])

RUN_FIELDS = ("id,process_key,subject_id,project_id,title,requested_amount,current_amount,status,current_position,"
              "awaiting_clarification,submitted_by,submitted_at,finished_at")
STEP_FIELDS = ("position,name,approver_role,approver_user_id,approver_project_role_id,applies_above,applies_up_to,"
               "allowed_actions,"
               "due_days,due_day_type,approvals_needed")
OPEN = ("pending", "on_hold")


def _rpc(name: str, params: dict) -> list[dict]:
    try:
        return get_service_client().rpc(name, params).execute().data
    except APIError as exc:
        raise db_error(exc) from exc


def _people(user_ids) -> dict[str, str]:
    """Display names for user ids: full name, else email."""
    ids = sorted({str(i) for i in user_ids if i})
    if not ids:
        return {}
    rows = get_service_client().table("users").select("id,email,full_name").in_("id", ids).execute().data
    return {row["id"]: row["full_name"] or row["email"] for row in rows}


def _role_names(organization_id: str) -> dict[str, str]:
    """Approver names by company role key and by project role id (steps hold one or the other)."""
    db = get_service_client()
    rows = db.table("roles").select("key,name").eq("organization_id", organization_id).execute().data
    project_roles = db.table("project_roles").select("id,name").eq("organization_id", organization_id).execute().data
    return {row["key"]: row["name"] for row in rows} | {row["id"]: f"{row['name']} (this project)" for row in project_roles}


def _org_today(organization_id: str) -> date:
    return date.fromisoformat(get_service_client().rpc("fn_org_today", {"p_organization_id": organization_id}).execute().data)


def _due(step: dict | None, today: date) -> dict:
    """The current step's due date, how many days it is late (0 when not late), and
    whether its clock is paused."""
    due_on = step["due_on"] if step else None
    return {"due_on": due_on,
            "overdue_days": max(0, (today - date.fromisoformat(due_on)).days) if due_on else 0,
            "paused": bool(step and step["paused_on"])}


def _approver_label(step: dict, roles: dict[str, str], people: dict[str, str]) -> str:
    if step["approver_role"]:
        return roles.get(step["approver_role"], step["approver_role"])
    if step.get("approver_project_role_id"):
        return roles.get(step["approver_project_role_id"], "A project role")
    return people.get(step["approver_user_id"], "A former member")


# ---------------------------------------------------------------------------
# Rules (Task 3.7): each process's chain, and project overrides
# ---------------------------------------------------------------------------

@router.get("/rules")
def list_rules(project_id: UUID | None = None, ctx: Context = Depends(require_member)):
    """Every approval process with the chain that applies: the project's override
    when project_id is given and one exists, else the organization's."""
    require_visible_project(ctx, project_id)
    db = get_service_client()
    processes = (db.table("approval_processes").select("key,label,description,has_amount,actions")
                 .order("sort_order").execute().data)
    chains = (db.table("approval_chains").select(f"id,process_key,project_id,updated_by,updated_at,approval_steps({STEP_FIELDS})")
              .eq("organization_id", ctx.organization_id)
              .or_(f"project_id.is.null,project_id.eq.{project_id}" if project_id else "project_id.is.null")
              .execute().data)
    by_process: dict[str, dict] = {}
    for chain in sorted(chains, key=lambda c: c["project_id"] is not None):
        by_process[chain["process_key"]] = chain  # a project override replaces the organization's
    roles = _role_names(ctx.organization_id)
    people = _people([s["approver_user_id"] for c in chains for s in c["approval_steps"]]
                     + [c["updated_by"] for c in chains])
    active = {row["user_id"] for row in db.table("memberships").select("user_id")
              .eq("organization_id", ctx.organization_id).eq("is_active", True).execute().data}
    result = []
    for process in processes:
        chain = by_process.get(process["key"])
        steps = sorted(chain["approval_steps"], key=lambda s: s["position"]) if chain else []
        result.append({
            **process,
            "source": "project" if chain and chain["project_id"] else "organization",
            "updated_at": chain["updated_at"] if chain else None,
            "updated_by": people.get(chain["updated_by"]) if chain else None,
            "steps": [{**step, "approver_label": _approver_label(step, roles, people),
                       "approver_inactive": bool(step["approver_user_id"]) and step["approver_user_id"] not in active}
                      for step in steps],
            "can_edit": ctx.can("approvals.manage"),
        })
    return result


@router.put("/rules/{process_key}")
def save_rules(process_key: str, body: ApprovalChainSave, ctx: Context = Depends(require_permission("approvals.manage"))):
    """Replace a process's chain (the organization's, or a project's override)."""
    require_visible_project(ctx, body.project_id)
    steps = [{"name": step.name.strip(), "approver_role": step.approver_role,
              "approver_user_id": str(step.approver_user_id) if step.approver_user_id else None,
              "approver_project_role_id": str(step.approver_project_role_id) if step.approver_project_role_id else None,
              "applies_above": float(step.applies_above) if step.applies_above is not None else None,
              "applies_up_to": float(step.applies_up_to) if step.applies_up_to is not None else None,
              "allowed_actions": step.allowed_actions,
              "due_days": step.due_days, "due_day_type": step.due_day_type,
              "approvals_needed": step.approvals_needed} for step in body.steps]
    _rpc("fn_save_approval_chain", {
        "p_organization_id": ctx.organization_id, "p_process_key": process_key,
        "p_project_id": str(body.project_id) if body.project_id else None, "p_steps": steps, "p_actor": ctx.user_id,
    })
    return next(p for p in list_rules(body.project_id, ctx) if p["key"] == process_key)


@router.delete("/rules/{process_key}", status_code=204)
def delete_project_rules(process_key: str, project_id: UUID | None = None,
                         ctx: Context = Depends(require_permission("approvals.manage"))):
    """Remove a project's override; the project follows the organization's chain again."""
    require_visible_project(ctx, project_id)
    _rpc("fn_delete_approval_chain", {
        "p_organization_id": ctx.organization_id, "p_process_key": process_key,
        "p_project_id": str(project_id) if project_id else None, "p_actor": ctx.user_id,
    })


# ---------------------------------------------------------------------------
# Requests: the inbox, the caller's submissions and one request's history
# ---------------------------------------------------------------------------

def _summaries(ctx: Context, runs: list[dict]) -> list[dict]:
    """Requests as rows for a list: process label, current step and submitter."""
    if not runs:
        return []
    db = get_service_client()
    labels = {p["key"]: p["label"] for p in db.table("approval_processes").select("key,label").execute().data}
    current = {(s["run_id"], s["position"]): s for s in
               db.table("approval_run_steps").select("run_id,position,name,approver_role,approver_user_id,approver_project_role_id,due_on,paused_on")
               .in_("run_id", [r["id"] for r in runs]).eq("status", "current").execute().data}
    roles = _role_names(ctx.organization_id)
    people = _people([r["submitted_by"] for r in runs] + [s["approver_user_id"] for s in current.values()])
    today = _org_today(ctx.organization_id)
    rows = []
    for run in runs:
        step = current.get((run["id"], run["current_position"]))
        rows.append({
            **{key: run[key] for key in RUN_FIELDS.split(",")},
            "process_label": labels.get(run["process_key"], run["process_key"]),
            "submitted_by_name": people.get(run["submitted_by"], ""),
            "current_step": step["name"] if step else None,
            "current_approver": _approver_label(step, roles, people) if step else None,
            **_due(step, today),
        })
    return rows


@router.get("/inbox")
def inbox(ctx: Context = Depends(require_member)):
    """Requests waiting on the caller's decision."""
    return _summaries(ctx, _rpc("fn_approval_inbox", {"p_organization_id": ctx.organization_id, "p_user": ctx.user_id}))


@router.get("/submitted")
def submitted(ctx: Context = Depends(require_member)):
    """The caller's own requests, newest first."""
    runs = (get_service_client().table("approval_runs").select(RUN_FIELDS)
            .eq("organization_id", ctx.organization_id).eq("submitted_by", ctx.user_id)
            .order("submitted_at", desc=True).limit(200).execute().data)
    return _summaries(ctx, runs)


@router.get("/requests")
def all_requests(status: Literal["open", "finished"] = "open",
                 ctx: Context = Depends(require_permission("approvals.manage"))):
    """Every request in the organization, under way or finished, newest first."""
    query = (get_service_client().table("approval_runs").select(RUN_FIELDS)
             .eq("organization_id", ctx.organization_id))
    query = query.in_("status", OPEN) if status == "open" else query.not_.in_("status", OPEN)
    return _summaries(ctx, query.order("submitted_at", desc=True).limit(500).execute().data)


def _is_approver(ctx: Context, step: dict, project_id: str | None) -> bool:
    # fn_is_step_approver itself, so the delegation and project-role rules live in one place.
    return bool(_rpc("fn_is_step_approver", {"p_organization_id": ctx.organization_id, "p_role": step["approver_role"],
                                             "p_approver_user_id": step["approver_user_id"],
                                             "p_project_role_id": step["approver_project_role_id"],
                                             "p_project_id": project_id, "p_user": ctx.user_id}))


def _needed(run_id: str, step: dict) -> int:
    """How many approvals the current step needs, capped at the people able to give them."""
    if step["approvals_wanted"] == 1:
        return 1
    return get_service_client().rpc("fn_step_approvals_needed", {"p_run_id": run_id, "p_position": step["position"]}).execute().data


def _request(ctx: Context, run_id: UUID) -> dict:
    """One request with its steps and full history, for the submitter, anyone who
    approves one of its steps, or those who manage approvals. Anyone else: not found."""
    db = get_service_client()
    runs = (db.table("approval_runs").select(RUN_FIELDS).eq("id", str(run_id))
            .eq("organization_id", ctx.organization_id).execute().data)
    if not runs:
        raise HTTPException(404, "Record not found")
    run = runs[0]
    steps = (db.table("approval_run_steps")
             .select("position,name,approver_role,approver_user_id,approver_project_role_id,allowed_actions,status,approved_amount,decided_by,decided_at,"
                     "due_days,due_day_type,due_on,paused_on,approvals_wanted,approvals_given")
             .eq("run_id", run["id"]).order("position").execute().data)
    approver_of = [s for s in steps if _is_approver(ctx, s, run["project_id"])]
    if run["submitted_by"] != ctx.user_id and not approver_of and not ctx.can("approvals.manage"):
        raise HTTPException(404, "Record not found")

    decisions = (db.table("approval_decisions").select("id,position,action,amount,notes,actor,on_behalf_of,assigned_to,created_at")
                 .eq("run_id", run["id"]).order("created_at").execute().data)
    roles = _role_names(ctx.organization_id)
    people = _people([run["submitted_by"]] + [s["approver_user_id"] for s in steps]
                     + [s["decided_by"] for s in steps] + [d["actor"] for d in decisions]
                     + [d["on_behalf_of"] for d in decisions] + [d["assigned_to"] for d in decisions])
    process = (db.table("approval_processes").select("label,has_amount").eq("key", run["process_key"])
               .execute().data[0])

    open_ = run["status"] in OPEN
    current = next((s for s in steps if s["position"] == run["current_position"]), None)
    def setting(key: str):
        return db.rpc("fn_setting", {"p_organization_id": ctx.organization_id, "p_key": key,
                                     "p_project_id": run["project_id"]}).execute().data

    separation = setting("approvals.separation_of_duties") is not False
    own = run["submitted_by"] == ctx.user_id
    can_decide = bool(open_ and current and current in approver_of and not (separation and own))
    # Why the step cannot approve right now, as fn_decide_approval checks it.
    approve_blocked = None
    approved_by_me = bool(current) and any(
        d["position"] == current["position"] and d["actor"] == ctx.user_id
        and d["action"] in ("approved", "partial_approved", "amount_adjusted") for d in decisions[
            max([i + 1 for i, d in enumerate(decisions) if d["action"] == "reassigned"
                 and current and d["position"] == current["position"]], default=0):])
    if can_decide and approved_by_me:
        approve_blocked = "You have approved this step. It's waiting for the other approvals."
    elif can_decide and run["awaiting_clarification"]:
        approve_blocked = "Clarification requested: waiting for the submitter to respond."
    elif can_decide and setting("approvals.one_step_per_person") is True and any(
            d["actor"] == ctx.user_id and d["action"] in ("approved", "partial_approved", "amount_adjusted")
            and d["position"] is not None and d["position"] < current["position"] for d in decisions):
        approve_blocked = "You approved an earlier step, so someone else must approve this one."
    # The same limit as fn_approval_max_amount: what an adjusted approval may go up to.
    max_amount = None
    if can_decide and process["has_amount"]:
        max_amount = (run["requested_amount"] if setting("approvals.later_steps_can_increase") is True
                      else run["current_amount"])
    return {
        **run,
        "process_label": process["label"],
        "has_amount": process["has_amount"],
        "subject": _rpc("fn_approval_subject", {"p_organization_id": ctx.organization_id, "p_run_id": run["id"]}),
        "submitted_by_name": people.get(run["submitted_by"], ""),
        "steps": [{**s, "approver_label": _approver_label(s, roles, people),
                   "decided_by_name": people.get(s["decided_by"]),
                   "approvals_needed": _needed(run["id"], s) if s["status"] == "current" else
                   (s["approvals_given"] or 1),
                   "approved_by_names": [people.get(d["actor"], "") for d in decisions
                                         if d["position"] == s["position"]
                                         and d["action"] in ("approved", "partial_approved", "amount_adjusted")]}
                  for s in steps],
        "history": [{**d, "actor_name": people.get(d["actor"]) if d["actor"] else None,
                     "on_behalf_of_name": people.get(d["on_behalf_of"]) if d["on_behalf_of"] else None,
                     "assigned_to_name": people.get(d["assigned_to"]) if d["assigned_to"] else None}
                    for d in decisions],
        "can_decide": can_decide,
        "allowed_actions": current["allowed_actions"] if can_decide else [],
        "max_amount": max_amount,
        "approve_blocked": approve_blocked,
        **_due(current, _org_today(ctx.organization_id)),
        "can_answer": bool(open_ and own and run["awaiting_clarification"]),
        "can_cancel": bool(open_ and own),
        "can_reassign": bool(open_ and ctx.can("approvals.manage")),
    }


@router.get("/requests/{run_id}")
def get_request(run_id: UUID, ctx: Context = Depends(require_member)):
    return _request(ctx, run_id)


@router.get("/requests/{run_id}/invoice-file")
def request_invoice_file(run_id: UUID, ctx: Context = Depends(require_member)):
    """The PDF of the invoice an approval request is about, for whoever can see the request,
    including approvers who are not on the project."""
    _request(ctx, run_id)  # 404 unless the caller may see the request
    db = get_service_client()
    run = db.table("approval_runs").select("process_key,subject_id").eq("id", str(run_id)).execute().data[0]
    found = (db.table("invoices").select("invoice_file_path,invoice_file_name").eq("id", run["subject_id"])
             .eq("organization_id", ctx.organization_id).execute().data) if run["process_key"] == "invoice" else []
    if not found or not found[0]["invoice_file_path"]:
        raise HTTPException(404, "File not found")
    return _signed(found[0]["invoice_file_path"], found[0]["invoice_file_name"], "invoice-files")


@router.post("/requests/{run_id}/decision")
def decide(run_id: UUID, body: ApprovalDecisionIn, ctx: Context = Depends(require_member)):
    """Decide at the current step. Who may decide, and which actions the step
    allows, are checked in the database."""
    _rpc("fn_decide_approval", {
        "p_organization_id": ctx.organization_id, "p_run_id": str(run_id), "p_action": body.action,
        "p_amount": float(body.amount) if body.amount is not None else None, "p_notes": body.notes,
        "p_actor": ctx.user_id,
    })
    return _request(ctx, run_id)


@router.post("/requests/{run_id}/answer")
def answer(run_id: UUID, body: ApprovalNoteIn, ctx: Context = Depends(require_member)):
    """The submitter answers a clarification request."""
    _rpc("fn_answer_approval_clarification", {
        "p_organization_id": ctx.organization_id, "p_run_id": str(run_id), "p_notes": body.notes,
        "p_actor": ctx.user_id,
    })
    return _request(ctx, run_id)


@router.post("/requests/{run_id}/reassign")
def reassign(run_id: UUID, body: ReassignIn, ctx: Context = Depends(require_permission("approvals.manage"))):
    """Move the current step to another member, for this request only."""
    _rpc("fn_reassign_approval", {"p_organization_id": ctx.organization_id, "p_run_id": str(run_id),
                                  "p_to_user": str(body.user_id), "p_reason": body.reason, "p_actor": ctx.user_id})
    return _request(ctx, run_id)


@router.post("/requests/{run_id}/cancel")
def cancel(run_id: UUID, body: ApprovalNoteIn, ctx: Context = Depends(require_member)):
    """The submitter withdraws a request under way."""
    _rpc("fn_cancel_approval", {
        "p_organization_id": ctx.organization_id, "p_run_id": str(run_id), "p_notes": body.notes,
        "p_actor": ctx.user_id,
    })
    return _request(ctx, run_id)
