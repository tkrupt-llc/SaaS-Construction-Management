import re
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field, field_validator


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


class NumberingFormat(BaseModel):
    """Effective numbering for one document type, as returned to clients."""
    counter_key: str
    label: str
    description: str
    scope: str
    in_use: bool
    prefix: str
    padding: int


class NumberingFormatUpdate(BaseModel):
    counter_key: str = Field(min_length=1, max_length=40)
    prefix: str = Field(min_length=1, max_length=16)
    padding: int = Field(ge=1, le=12)

    @field_validator("prefix")
    @classmethod
    def normalize_prefix(cls, value: str) -> str:
        value = value.strip().upper()
        if not re.fullmatch(r"[A-Z0-9]+(?:-[A-Z0-9]+)*", value):
            raise ValueError("Prefix may contain letters, numbers, and single hyphens")
        return value


class NumberingUpdate(BaseModel):
    formats: list[NumberingFormatUpdate] = Field(min_length=1, max_length=50)

    @field_validator("formats")
    @classmethod
    def unique_keys(cls, value: list[NumberingFormatUpdate]) -> list[NumberingFormatUpdate]:
        keys = [item.counter_key for item in value]
        if len(keys) != len(set(keys)):
            raise ValueError("Each document type may appear only once")
        return value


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
    membership: dict[str, str | bool] | None = None
