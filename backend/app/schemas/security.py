from pydantic import BaseModel, Field


class SecurityPolicyUpdate(BaseModel):
    require_mfa: bool
    # None = no organization limit on how long a sign-in lasts.
    session_max_hours: int | None = Field(default=None, ge=1, le=720)
