from datetime import date
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException
from postgrest.exceptions import APIError
from pydantic import BaseModel, Field, field_validator

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_permission

# Task 4.3: the organization's holidays. Business-day arithmetic
# (fn_is_business_day) skips them, together with the weekend setting.
router = APIRouter(prefix="/organizations/holidays", tags=["organizations"])

FIELDS = "id,holiday_date,name"


class HolidayIn(BaseModel):
    holiday_date: date
    name: str = Field(min_length=1, max_length=100)

    @field_validator("name")
    @classmethod
    def not_blank(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("Give the holiday a name.")
        return value


@router.get("")
def list_holidays(ctx: Context = Depends(require_member)):
    return (get_service_client().table("holidays").select(FIELDS)
            .eq("organization_id", ctx.organization_id).order("holiday_date").execute().data)


@router.post("", status_code=201)
def add_holiday(body: HolidayIn, ctx: Context = Depends(require_permission("organization.manage"))):
    try:
        return (get_service_client().table("holidays")
                .insert({"organization_id": ctx.organization_id, "holiday_date": body.holiday_date.isoformat(),
                         "name": body.name, "source": "manual", "created_by": ctx.user_id})
                .execute().data[0])
    except APIError as exc:
        if exc.code == "23505":
            raise HTTPException(409, "There is already a holiday on that date") from exc
        raise db_error(exc) from exc


@router.delete("/{holiday_id}", status_code=204)
def remove_holiday(holiday_id: UUID, ctx: Context = Depends(require_permission("organization.manage"))):
    removed = (get_service_client().table("holidays").delete()
               .eq("id", str(holiday_id)).eq("organization_id", ctx.organization_id).execute().data)
    if not removed:
        raise HTTPException(404, "Record not found")
