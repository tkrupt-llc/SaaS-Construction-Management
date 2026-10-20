from enum import Enum

from pydantic import BaseModel, EmailStr, Field


class MemberRole(str, Enum):
    admin = "admin"
    project_manager = "project_manager"


class InvitationCreate(BaseModel):
    email: EmailStr
    role: MemberRole = MemberRole.project_manager
    valid_days: int = Field(default=7, ge=1, le=30)


class InvitationAccept(BaseModel):
    token: str = Field(min_length=32, max_length=256)
