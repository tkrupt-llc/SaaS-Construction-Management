import re
from datetime import date
from uuid import UUID

from pydantic import BaseModel, Field, field_validator

EMAIL = re.compile(r"[^\s@<>,;\"]+@(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}")


class VendorContactIn(BaseModel):
    id: UUID | None = None
    full_name: str = Field(min_length=1, max_length=255)
    email: str = Field(max_length=255)
    phone: str | None = Field(default=None, max_length=50)
    is_primary: bool = False

    @field_validator("full_name")
    @classmethod
    def has_name(cls, value: str) -> str:
        if not value.strip():
            raise ValueError("Give the contact a name")
        return value.strip()

    @field_validator("email")
    @classmethod
    def valid_email(cls, value: str) -> str:
        value = value.strip().lower()
        if not EMAIL.fullmatch(value):
            raise ValueError("Enter a valid email address")
        return value


class VendorIn(BaseModel):
    """On an update, only the fields sent change. trade_ids and contacts replace the list."""
    company_name: str | None = Field(default=None, max_length=255)
    phone: str | None = Field(default=None, max_length=50)
    address: str | None = Field(default=None, max_length=500)
    city: str | None = Field(default=None, max_length=100)
    state: str | None = Field(default=None, max_length=50)
    zip_code: str | None = Field(default=None, max_length=20)
    license_number: str | None = Field(default=None, max_length=80)
    license_expires_on: date | None = None
    insurance_expires_on: date | None = None
    rating_performance: int | None = Field(default=None, ge=1, le=5)
    rating_quality: int | None = Field(default=None, ge=1, le=5)
    rating_payment: int | None = Field(default=None, ge=1, le=5)
    rating_note: str | None = Field(default=None, max_length=2000)
    is_active: bool = True
    trade_ids: list[UUID] = Field(default_factory=list, max_length=50)
    contacts: list[VendorContactIn] = Field(default_factory=list, max_length=20)
