from uuid import UUID

from pydantic import BaseModel, Field


class HiddenCodesIn(BaseModel):
    cost_code_ids: list[UUID] = Field(max_length=2000)


class WbsItemIn(BaseModel):
    code: str | None = Field(default=None, max_length=30)
    name: str = Field(min_length=1, max_length=200)
    parent_id: UUID | None = None   # None = top level
    is_active: bool = True


class WbsItemUpdate(BaseModel):
    """Only the fields sent change."""
    code: str | None = Field(default=None, max_length=30)
    name: str | None = Field(default=None, min_length=1, max_length=200)
    parent_id: UUID | None = None
    is_active: bool | None = None


class WbsOrderIn(BaseModel):
    parent_id: UUID | None = None
    ids: list[UUID] = Field(min_length=1, max_length=500)
