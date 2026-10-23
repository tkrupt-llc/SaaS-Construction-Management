from pydantic import BaseModel, EmailStr, Field


class InvitationCreate(BaseModel):
    email: EmailStr
    # Key of one of the organization's roles; the database checks it exists.
    role: str = Field(default="project_manager", pattern=r"^[a-z][a-z0-9_]{0,19}$")
    valid_days: int = Field(default=7, ge=1, le=30)


class InvitationAccept(BaseModel):
    token: str = Field(min_length=32, max_length=256)
