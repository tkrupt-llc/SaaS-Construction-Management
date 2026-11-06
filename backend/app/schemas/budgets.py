from decimal import Decimal
from uuid import UUID

from pydantic import BaseModel, Field


class BudgetLineIn(BaseModel):
    cost_code_id: UUID
    phase_id: UUID | None = None
    wbs_item_id: UUID | None = None
    cost_type_id: UUID | None = None
    description: str | None = Field(default=None, max_length=500)
    original_amount: Decimal = Field(ge=0, max_digits=15, decimal_places=2)


class BudgetLinesIn(BaseModel):
    lines: list[BudgetLineIn] = Field(min_length=1, max_length=500)


class BudgetLineUpdate(BaseModel):
    """Only the fields sent change."""
    cost_code_id: UUID | None = None
    phase_id: UUID | None = None
    wbs_item_id: UUID | None = None
    cost_type_id: UUID | None = None
    description: str | None = Field(default=None, max_length=500)
    original_amount: Decimal | None = Field(default=None, ge=0, max_digits=15, decimal_places=2)
