from pydantic import BaseModel, Field


class RoleCreate(BaseModel):
    name: str = Field(min_length=1, max_length=80)
    description: str | None = Field(default=None, max_length=300)
    permissions: list[str] = Field(default_factory=list, max_length=200)


class RoleUpdate(BaseModel):
    """Fields left out stay unchanged; `permissions` replaces the whole set."""
    name: str | None = Field(default=None, min_length=1, max_length=80)
    description: str | None = Field(default=None, max_length=300)
    permissions: list[str] | None = Field(default=None, max_length=200)


class MemberRoleUpdate(BaseModel):
    role: str = Field(pattern=r"^[a-z][a-z0-9_]{0,19}$")
