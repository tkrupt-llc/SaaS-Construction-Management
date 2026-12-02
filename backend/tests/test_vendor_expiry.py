"""Expiring vendor insurance and licenses, as Procore does it: "expiring soon"
from 14 days before the date, "expired" from the day after, and a daily email
until the date is updated. The vendor's primary contact gets one email per vendor;
each person who manages vendors gets one daily list."""
from datetime import date, timedelta

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_roles_permissions import headers
from test_vendors import add, contact, edit

from app.email.templates import render
from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "vx")


def days(n: int) -> str:
    return (date.today() + timedelta(days=n)).isoformat()


def queue(service, org) -> int:
    return service.rpc("fn_queue_vendor_expiry_emails", {"p_organization_id": org.org_id}).execute().data


def expiry_emails(service, org) -> list[dict]:
    return (service.table("email_log").select("*").eq("organization_id", org.org_id)
            .eq("email_type", "vendor_compliance").order("created_at").execute().data)


def test_daily_emails_until_the_dates_are_updated(service, org):
    soon = add(org.client, insurance_expires_on=days(5), license_expires_on=days(-3),
               contacts=[contact("soon@example.com")]).json()
    add(org.client, insurance_expires_on=days(15), contacts=[contact("fine@example.com")])
    add(org.client, insurance_expires_on=days(-1), is_active=False, contacts=[contact("off@example.com")])
    add(org.client, insurance_expires_on=days(-1))  # no contact: only the daily list mentions it

    queue(service, org)
    sent = expiry_emails(service, org)
    to_vendor = [r for r in sent if r["recipient_type"] == "vendor_contact"]
    assert [r["recipient_email"] for r in to_vendor] == ["soon@example.com"]
    items = {i["document"]: i for i in to_vendor[0]["payload"]["items"]}
    assert items["Insurance"]["expired"] is False and items["Insurance"]["date"] == days(5)
    assert items["License"]["expired"] is True
    listed = [r for r in sent if r["recipient_type"] == "user"]
    assert len(listed) == 1  # the owner manages vendors
    names = [v["vendor_name"] for v in listed[0]["payload"]["vendors"]]
    assert soon["company_name"] in names and len(names) == 2  # not the one turned off or the one far out

    queue(service, org)
    assert len(expiry_emails(service, org)) == len(sent)  # once a day

    # The next day: sent again.
    service.table("email_log").update({"created_at": (date.today() - timedelta(days=1)).isoformat() + "T12:00:00Z"}) \
        .eq("organization_id", org.org_id).eq("email_type", "vendor_compliance").execute()
    queue(service, org)
    assert len(expiry_emails(service, org)) == 2 * len(sent)

    # Updated dates stop the vendor's email.
    assert edit(org.client, soon["id"], insurance_expires_on=days(365), license_expires_on=days(365)).status_code == 200
    service.table("email_log").update({"created_at": (date.today() - timedelta(days=1)).isoformat() + "T12:00:00Z"}) \
        .eq("organization_id", org.org_id).eq("email_type", "vendor_compliance").execute()
    queue(service, org)
    latest = expiry_emails(service, org)[2 * len(sent):]
    assert [r["recipient_type"] for r in latest] == ["user"]
    assert soon["company_name"] not in {v["vendor_name"] for v in latest[0]["payload"]["vendors"]}


def test_the_emails_read_well():
    vendor = render("vendor_documents_expiring", {
        "organization_name": "Tkrupt", "contact_name": "Ann", "vendor_name": "Acme",
        "items": [{"document": "Insurance", "date": "2026-12-02", "expired": False},
                  {"document": "License", "date": "2026-11-20", "expired": True}]})
    assert "Acme" in vendor.subject
    assert "Insurance expires on Dec 2, 2026" in vendor.text and "License expired on Nov 20, 2026" in vendor.text
    listing = render("vendor_expiry_list", {
        "organization_name": "Tkrupt", "vendors": [{"vendor_name": "Acme", "items": [
            {"document": "Insurance", "date": "2026-12-02", "expired": False}]}]})
    assert "1 vendor" in listing.subject and "Acme: Insurance expires on Dec 2, 2026" in listing.text
