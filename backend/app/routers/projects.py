from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException
from postgrest.exceptions import APIError

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_permission
from ..schemas.projects import DETAIL_KEYS, PhasesSave, ProjectCreate, ProjectUpdate, Status, TeamMemberSet

# Task 7.1: projects. A member sees the projects whose team they are on, or
# every project with View all / Manage all projects; editing needs a managing
# project role or Manage all projects (checked in the database functions).
router = APIRouter(prefix="/projects", tags=["projects"])

ROW_FIELDS = ("id,name,status,project_type_id,current_phase_id,start_date,estimated_end_date,archived_at,"
              "created_at,updated_at")
SEE_ALL = ("projects.view_all", "projects.manage_all")


def _rpc(name: str, params: dict) -> list[dict]:
    try:
        return get_service_client().rpc(name, params).execute().data
    except APIError as exc:
        if exc.code == "PT402":   # the plan's active-project limit
            raise HTTPException(409, exc.message) from exc
        raise db_error(exc) from exc


def _people(user_ids) -> dict[str, dict]:
    ids = sorted({str(i) for i in user_ids if i})
    if not ids:
        return {}
    rows = get_service_client().table("users").select("id,email,full_name").in_("id", ids).execute().data
    return {row["id"]: {"name": row["full_name"] or row["email"], "email": row["email"]} for row in rows}


def _team(organization_id: str, project_ids: list[str]) -> dict[str, list[dict]]:
    """Each project's team, with the project roles each member holds."""
    if not project_ids:
        return {}
    db = get_service_client()
    members = (db.table("project_members").select("project_id,user_id,added_at")
               .eq("organization_id", organization_id).in_("project_id", project_ids).order("added_at").execute().data)
    held = (db.table("project_member_roles").select("project_id,user_id,project_role_id")
            .eq("organization_id", organization_id).in_("project_id", project_ids).execute().data)
    roles = {r["id"]: r for r in db.table("project_roles").select("id,key,name,manages_project,sort_order")
             .eq("organization_id", organization_id).execute().data}
    people = _people(m["user_id"] for m in members)
    teams: dict[str, list[dict]] = {}
    for m in members:
        mine = sorted((roles[h["project_role_id"]] for h in held
                       if h["project_id"] == m["project_id"] and h["user_id"] == m["user_id"]),
                      key=lambda r: r["sort_order"])
        person = people.get(m["user_id"], {"name": None, "email": None})
        teams.setdefault(m["project_id"], []).append({
            "user_id": m["user_id"], "name": person["name"], "email": person["email"],
            "roles": [{"id": r["id"], "key": r["key"], "name": r["name"], "manages_project": r["manages_project"]}
                      for r in mine],
        })
    return teams


def _names(table: str, ids) -> dict[str, str]:
    ids = sorted({i for i in ids if i})
    if not ids:
        return {}
    return {r["id"]: r["name"] for r in get_service_client().table(table).select("id,name").in_("id", ids).execute().data}


def _rows(ctx: Context, projects: list[dict], teams: dict[str, list[dict]] | None = None) -> list[dict]:
    types = _names("project_types", (p["project_type_id"] for p in projects))
    phases = _names("project_phases", (p["current_phase_id"] for p in projects))
    if teams is None:
        teams = _team(ctx.organization_id, [p["id"] for p in projects])
    return [{**p, "type_name": types.get(p["project_type_id"]), "phase_name": phases.get(p["current_phase_id"]),
             "managers": [m["name"] for m in teams.get(p["id"], [])
                          if any(r["manages_project"] for r in m["roles"])]} for p in projects]


def _can_see(ctx: Context, project_id: str) -> bool:
    return _rpc("fn_user_can_see_project", {"p_organization_id": ctx.organization_id, "p_project_id": project_id,
                                            "p_user": ctx.user_id})


def project_detail(ctx: Context, project_id: str) -> dict:
    """One project with its phases, team and whether the caller may edit it; 404 when not visible."""
    db = get_service_client()
    found = (db.table("projects").select("*").eq("id", project_id).eq("organization_id", ctx.organization_id)
             .is_("deleted_at", "null").execute().data)
    if not found or not _can_see(ctx, project_id):
        raise HTTPException(404, "Project not found")
    project = found[0]
    project.pop("developer_name", None)   # column kept unused: Developer was dropped from projects (2026-11-02)
    phases = (db.table("project_phases").select("id,name,position").eq("project_id", project_id)
              .order("position").execute().data)
    teams = _team(ctx.organization_id, [project_id])
    row = _rows(ctx, [project], teams)[0]
    return {**project, **row, "phases": phases, "team": teams.get(project_id, []),
            "can_edit": _rpc("fn_user_can_edit_project", {"p_organization_id": ctx.organization_id,
                                                          "p_project_id": project_id, "p_user": ctx.user_id})}


@router.get("")
def list_projects(status: Status | None = None, type: UUID | None = None, search: str | None = None,
                  archived: bool = False, ctx: Context = Depends(require_member)):
    query = (get_service_client().table("projects").select(ROW_FIELDS)
             .eq("organization_id", ctx.organization_id).is_("deleted_at", "null"))
    query = query.not_.is_("archived_at", "null") if archived else query.is_("archived_at", "null")
    if not any(ctx.can(p) for p in SEE_ALL):
        mine = (get_service_client().table("project_members").select("project_id")
                .eq("organization_id", ctx.organization_id).eq("user_id", ctx.user_id).execute().data)
        if not mine:
            return []
        query = query.in_("id", [m["project_id"] for m in mine])
    if status:
        query = query.eq("status", status)
    if type:
        query = query.eq("project_type_id", str(type))
    if search and search.strip():
        query = query.ilike("name", f"%{search.strip()}%")
    return _rows(ctx, query.order("name").execute().data)


@router.post("", status_code=201)
def create_project(body: ProjectCreate, ctx: Context = Depends(require_permission("projects.create"))):
    details = body.model_dump(mode="json", include=set(DETAIL_KEYS))
    created = _rpc("fn_create_project", {
        "p_organization_id": ctx.organization_id, "p_actor": ctx.user_id, "p_name": body.name,
        "p_project_type_id": str(body.project_type_id), "p_status": body.status, "p_details": details,
        "p_my_project_role_id": str(body.my_project_role_id) if body.my_project_role_id else None,
    })
    return project_detail(ctx, created[0]["id"])


@router.get("/{project_id}")
def get_project(project_id: UUID, ctx: Context = Depends(require_member)):
    return project_detail(ctx, str(project_id))


@router.patch("/{project_id}")
def update_project(project_id: UUID, body: ProjectUpdate, ctx: Context = Depends(require_member)):
    _rpc("fn_update_project", {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id),
                               "p_actor": ctx.user_id, "p_changes": body.model_dump(mode="json", exclude_unset=True)})
    return project_detail(ctx, str(project_id))


@router.post("/{project_id}/archive")
def archive_project(project_id: UUID, ctx: Context = Depends(require_member)):
    _rpc("fn_archive_project", {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id),
                                "p_actor": ctx.user_id})
    return project_detail(ctx, str(project_id))


@router.post("/{project_id}/restore")
def restore_project(project_id: UUID, ctx: Context = Depends(require_member)):
    _rpc("fn_restore_project", {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id),
                                "p_actor": ctx.user_id})
    return project_detail(ctx, str(project_id))


@router.put("/{project_id}/team/{user_id}")
def set_team_member(project_id: UUID, user_id: UUID, body: TeamMemberSet, ctx: Context = Depends(require_member)):
    """Add someone to the team, or change the project roles they hold."""
    _rpc("fn_set_project_member", {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id),
                                   "p_user_id": str(user_id), "p_project_role_ids": [str(r) for r in body.project_role_ids],
                                   "p_actor": ctx.user_id})
    return project_detail(ctx, str(project_id))


@router.delete("/{project_id}/team/{user_id}")
def remove_team_member(project_id: UUID, user_id: UUID, ctx: Context = Depends(require_member)):
    _rpc("fn_remove_project_member", {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id),
                                      "p_user_id": str(user_id), "p_actor": ctx.user_id})
    return project_detail(ctx, str(project_id))


@router.put("/{project_id}/phases")
def save_phases(project_id: UUID, body: PhasesSave, ctx: Context = Depends(require_member)):
    _rpc("fn_save_project_phases", {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id),
                                    "p_phases": body.model_dump(mode="json")["phases"], "p_actor": ctx.user_id})
    return project_detail(ctx, str(project_id))
