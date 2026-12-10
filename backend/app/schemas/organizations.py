import re
from typing import Literal
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field, field_validator


CompanyType = Literal["developer", "contractor", "both"]


class ActiveOrganization(BaseModel):
    organization_id: UUID


def _currency(value: str | None) -> str | None:
    if value is None:
        return value
    value = value.strip().upper()
    if not re.fullmatch(r"[A-Z]{3}", value):
        raise ValueError("Currency must be a three-letter ISO 4217 code, such as USD")
    return value


class OrganizationCreate(BaseModel):
    name: str = Field(min_length=1, max_length=255)
    legal_name: str | None = Field(default=None, max_length=255)
    slug: str = Field(min_length=2, max_length=63)
    timezone: str = "UTC"
    fiscal_year_start_month: int = Field(default=1, ge=1, le=12)
    locale: str = Field(default="en-US", min_length=2, max_length=35)
    currency: str | None = None
    company_type: CompanyType = "both"

    @field_validator("currency")
    @classmethod
    def normalize_currency(cls, value: str | None) -> str | None:
        return _currency(value)

    @field_validator("slug")
    @classmethod
    def normalize_slug(cls, value: str) -> str:
        value = value.lower()
        if not re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", value):
            raise ValueError("Workspace URL may only contain lowercase letters, numbers and single hyphens")
        return value


class OrganizationUpdate(BaseModel):
    name: str | None = Field(default=None, min_length=1, max_length=255)
    legal_name: str | None = Field(default=None, max_length=255)
    slug: str | None = Field(default=None, min_length=2, max_length=63)
    timezone: str | None = None
    fiscal_year_start_month: int | None = Field(default=None, ge=1, le=12)
    locale: str | None = Field(default=None, min_length=2, max_length=35)
    currency: str | None = None
    company_type: CompanyType | None = None
    # Finishing (or skipping) the first-login setup, and hiding the Get started list.
    setup_done: Literal[True] | None = None
    setup_hidden: Literal[True] | None = None

    @field_validator("currency")
    @classmethod
    def normalize_currency(cls, value: str | None) -> str | None:
        return _currency(value)

    @field_validator("slug")
    @classmethod
    def normalize_slug(cls, value: str | None) -> str | None:
        if value is None:
            return value
        value = value.strip().lower()
        if not re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", value):
            raise ValueError("Workspace URL may only contain lowercase letters, numbers and single hyphens")
        return value


class Membership(BaseModel):
    """The caller's own membership: role key, display name and effective permissions."""
    model_config = ConfigDict(extra="ignore")
    user_id: str
    role: str
    role_name: str
    is_active: bool
    permissions: list[str]


class OrganizationProfile(BaseModel):
    model_config = ConfigDict(extra="ignore")
    id: str
    name: str
    legal_name: str | None = None
    slug: str
    timezone: str
    fiscal_year_start_month: int = 1
    locale: str = "en-US"
    currency: str = "USD"
    company_type: CompanyType = "both"
    setup_done_at: str | None = None
    membership: Membership | None = None
