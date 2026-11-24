from decimal import Decimal
from typing import Literal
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


class BudgetForecastIn(BaseModel):
    """A null amount returns the line to the automatic figure."""
    amount: Decimal | None = Field(ge=0, max_digits=15, decimal_places=2)
    note: str | None = Field(default=None, max_length=500)


class BudgetSnapshotIn(BaseModel):
    name: str = Field(min_length=1, max_length=120)


class BudgetLineContingencyIn(BaseModel):
    is_contingency: bool


class BudgetChangeIn(BaseModel):
    title: str = Field(min_length=1, max_length=200)
    reason: str = Field(min_length=1, max_length=2000)
    source: Literal["client_instruction", "variation", "site_change"]
    amount: Decimal = Field(gt=0, max_digits=15, decimal_places=2)
    schedule_days: int = Field(default=0, ge=0, le=3650)
    funding: Literal["line", "contingency", "additional"]
    to_line_id: UUID
    from_line_id: UUID | None = None
