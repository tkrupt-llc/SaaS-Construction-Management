from decimal import Decimal
from uuid import UUID

from pydantic import BaseModel, Field


class TaxCodeIn(BaseModel):
    name: str = Field(min_length=1, max_length=100)
    rate: Decimal = Field(ge=0, le=100, decimal_places=3)
    is_active: bool = True
    is_default: bool = False


class TaxCodeUpdate(BaseModel):
    """Only the fields sent change."""
    name: str | None = Field(default=None, min_length=1, max_length=100)
    rate: Decimal | None = Field(default=None, ge=0, le=100, decimal_places=3)
    is_active: bool | None = None
    is_default: bool | None = None


class ProjectTaxIn(BaseModel):
    tax_code_id: UUID | None   # None = the company default
