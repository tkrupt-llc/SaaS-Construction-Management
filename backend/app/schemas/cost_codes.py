from uuid import UUID

from pydantic import BaseModel, Field


class CostCodeIn(BaseModel):
    code: str = Field(min_length=1, max_length=30)
    name: str = Field(min_length=1, max_length=200)
    parent_id: UUID | None = None   # None = a top-level code
    is_active: bool = True


class CostCodeUpdate(BaseModel):
    """Only the fields sent change."""
    code: str | None = Field(default=None, min_length=1, max_length=30)
    name: str | None = Field(default=None, min_length=1, max_length=200)
    parent_id: UUID | None = None
    is_active: bool | None = None


class CostTypeIn(BaseModel):
    code: str = Field(min_length=1, max_length=10)
    name: str = Field(min_length=1, max_length=100)
    is_active: bool = True


class CostTypeUpdate(BaseModel):
    code: str | None = Field(default=None, min_length=1, max_length=10)
    name: str | None = Field(default=None, min_length=1, max_length=100)
    is_active: bool | None = None


class CostTypeOrder(BaseModel):
    ids: list[UUID] = Field(max_length=200)
