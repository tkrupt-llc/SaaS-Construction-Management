from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException

from ..context import Context
from ..db import get_service_client
from ..permissions import require_member

# Phase 4: the caller's in-app notifications in their active organization
# (approval reminders so far), for the bell in the app shell.
router = APIRouter(prefix="/notifications", tags=["notifications"])

FIELDS = "id,title,message,notification_type,reference_type,reference_id,is_read,created_at"


@router.get("")
def list_notifications(unread_only: bool = False, ctx: Context = Depends(require_member)):
    """The latest 50, newest first."""
    query = (get_service_client().table("notifications").select(FIELDS)
             .eq("organization_id", ctx.organization_id).eq("user_id", ctx.user_id))
    if unread_only:
        query = query.eq("is_read", False)
    return query.order("created_at", desc=True).limit(50).execute().data


@router.get("/unread-count")
def unread_count(ctx: Context = Depends(require_member)):
    rows = (get_service_client().table("notifications").select("id", count="exact")
            .eq("organization_id", ctx.organization_id).eq("user_id", ctx.user_id).eq("is_read", False)
            .limit(1).execute())
    return {"count": rows.count or 0}


@router.post("/read-all", status_code=204)
def mark_all_read(ctx: Context = Depends(require_member)):
    (get_service_client().table("notifications").update({"is_read": True})
     .eq("organization_id", ctx.organization_id).eq("user_id", ctx.user_id).eq("is_read", False).execute())


@router.post("/{notification_id}/read", status_code=204)
def mark_read(notification_id: UUID, ctx: Context = Depends(require_member)):
    updated = (get_service_client().table("notifications").update({"is_read": True})
               .eq("id", str(notification_id)).eq("organization_id", ctx.organization_id)
               .eq("user_id", ctx.user_id).execute().data)
    if not updated:
        raise HTTPException(404, "Record not found")
