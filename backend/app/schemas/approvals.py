from datetime import date
from decimal import Decimal
from typing import Literal
from uuid import UUID

from pydantic import BaseModel, Field, model_validator

OptionalAction = Literal["partial_approved", "amount_adjusted", "clarification_requested", "on_hold"]
Decision = Literal["approved", "partial_approved", "amount_adjusted", "rejected",
                   "clarification_requested", "on_hold", "hold_released"]


class ApprovalStepIn(BaseModel):
    name: str = Field(min_length=1, max_length=80)
    approver_role: str | None = Field(default=None, pattern=r"^[a-z][a-z0-9_]{0,19}$")
    approver_user_id: UUID | None = None
    approver_project_role_id: UUID | None = None   # whoever holds this role on the request's project
    # The step is needed when the amount is above applies_above and at most
    # applies_up_to; None = no limit on that side.
    applies_above: Decimal | None = Field(default=None, ge=0, max_digits=15, decimal_places=2)
    applies_up_to: Decimal | None = Field(default=None, ge=0, max_digits=15, decimal_places=2)
    allowed_actions: list[OptionalAction] = Field(default_factory=list, max_length=5)
    # Days to complete the step once it is current; None = no time limit.
    due_days: int | None = Field(default=None, ge=1, le=365)
    due_day_type: Literal["business", "calendar"] | None = None
    # Approvals the step needs: 1 to 10, or 0 for everyone who holds the role (Task 7.11).
    approvals_needed: int = Field(default=1, ge=0, le=10)

    @model_validator(mode="after")
    def one_approver(self):
        if sum(x is not None for x in (self.approver_role, self.approver_user_id, self.approver_project_role_id)) != 1:
            raise ValueError("Choose one role, project role or person to approve each step.")
        if self.applies_above is not None and self.applies_up_to is not None and self.applies_up_to <= self.applies_above:
            raise ValueError("A step's upper amount must be more than its lower one.")
        if (self.due_days is None) != (self.due_day_type is None):
            raise ValueError("Give both the days to complete and whether they are business or calendar days.")
        if self.approver_user_id is not None and self.approvals_needed != 1:
            raise ValueError("A step for one person needs one approval.")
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


class DelegationIn(BaseModel):
    """Time away: delegate_user_id approves for user_id (default: the caller)
    from starts_on to ends_on, both included."""
    user_id: UUID | None = None
    delegate_user_id: UUID
    starts_on: date
    ends_on: date


class ReassignIn(BaseModel):
    """Move a request's current step to another member."""
    user_id: UUID
    reason: str = Field(min_length=1, max_length=2000)
