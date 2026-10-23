from dataclasses import dataclass, field

from fastapi import Depends, HTTPException

from .auth import get_user_id
from .db import get_service_client


@dataclass(frozen=True)
class Context:
    user_id: str
    organization_id: str
    role: str
    permissions: frozenset[str] = field(default_factory=frozenset)

    def can(self, permission: str) -> bool:
        return permission in self.permissions


def get_context(user_id: str = Depends(get_user_id)) -> Context:
    """Resolve active organization from trusted membership data, never request input."""
    db = get_service_client()
    profile = db.table("users").select("is_active,deleted_at").eq("id", user_id).execute().data
    if not profile or not profile[0]["is_active"] or profile[0]["deleted_at"]:
        raise HTTPException(403, "User is inactive")

    rows = (db.table("memberships").select("organization_id,role,organizations!inner(status,deleted_at)")
            .eq("user_id", user_id).eq("is_active", True).execute().data)
    rows = [r for r in rows if r["organizations"]["status"] == "active"
            and not r["organizations"]["deleted_at"]]
    if not rows:
        raise HTTPException(403, "No active organization membership")

    active = db.table("user_organization_context").select("active_organization_id").eq("user_id", user_id).execute().data
    chosen = next((r for r in rows if active and r["organization_id"] == active[0]["active_organization_id"]), None)
    if chosen is None:
        if len(rows) > 1:
            raise HTTPException(409, "Multiple organizations: set an active organization first")
        chosen = rows[0]
    permissions = db.rpc("fn_member_permissions", {
        "p_organization_id": chosen["organization_id"], "p_user_id": user_id,
    }).execute().data or []
    return Context(user_id, chosen["organization_id"], chosen["role"], frozenset(permissions))
