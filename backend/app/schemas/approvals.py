from decimal import Decimal
from typing import Literal
from uuid import UUID

from pydantic import BaseModel, Field, model_validator

OptionalAction = Literal["partial_approved", "amount_adjusted", "revision_requested", "clarification_requested", "on_hold"]
Decision = Literal["approved", "partial_approved", "amount_adjusted", "rejected", "revision_requested",
                   "clarification_requested", "on_hold", "hold_released"]


class ApprovalStepIn(BaseModel):
    name: str = Field(min_length=1, max_length=80)
    approver_role: str | None = Field(default=None, pattern=r"^[a-z][a-z0-9_]{0,19}$")
    approver_user_id: UUID | None = None
    # The step is needed when the amount is above applies_above and at most
    # applies_up_to; None = no limit on that side.
    applies_above: Decimal | None = Field(default=None, ge=0, max_digits=15, decimal_places=2)
    applies_up_to: Decimal | None = Field(default=None, ge=0, max_digits=15, decimal_places=2)
    allowed_actions: list[OptionalAction] = Field(default_factory=list, max_length=5)

    @model_validator(mode="after")
    def one_approver(self):
        if (self.approver_role is None) == (self.approver_user_id is None):
            raise ValueError("Choose either a role or a person to approve each step.")
        if self.applies_above is not None and self.applies_up_to is not None and self.applies_up_to <= self.applies_above:
            raise ValueError("A step's upper amount must be more than its lower one.")
        return self


class ApprovalChainSave(BaseModel):
    """The chain's steps in order; replaces them all. A project_id saves that
    project's override instead of the organization's chain."""
    project_id: UUID | None = None
    steps: list[ApprovalStepIn] = Field(min_length=1, max_length=10)


class ApprovalDecisionIn(BaseModel):
    action: Decision
    amount: Decimal | None = Field(default=None, gt=0, max_digits=15, decimal_places=2)
    notes: str | None = Field(default=None, max_length=2000)


class ApprovalNoteIn(BaseModel):
    notes: str | None = Field(default=None, max_length=2000)
