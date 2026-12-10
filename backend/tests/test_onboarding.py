"""Onboarding: company type and its defaults, the setup flags and list, and importing vendors."""
import uuid

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_cost_codes_import import send, xlsx
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)
HEAD = ("Company name", "Contact name", "Email", "Phone", "Trades", "Insurance expires")


def patch(client, **body):
    return api.patch("/organizations/me", headers=headers(client), json=body)


def names(client, path):
    return [x["name"] for x in api.get(path, headers=headers(client)).json() if x["is_active"]]


def progress(client):
    return api.get("/organizations/me/setup", headers=headers(client)).json()


def listed(client):
    return {v["company_name"]: v for v in api.get("/vendors", headers=headers(client)).json()}


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "ob")


@pytest.fixture(scope="module")
def fresh(service):
    """A contractor's brand-new company (no projects), active for its admin."""
    t = _make_tenant(service, "obc")
    r = api.post("/organizations", headers=headers(t.client), json={
        "name": "Build Co", "slug": f"build-{uuid.uuid4().hex[:8]}", "company_type": "contractor"})
    assert r.status_code == 201, r.text
    return t


def test_contractor_gets_contractor_defaults(fresh):
    me = api.get("/organizations/me", headers=headers(fresh.client)).json()
    assert (me["company_type"], me["setup_done_at"]) == ("contractor", None)
    codes = names(fresh.client, "/cost-codes")
    assert "Concrete Works" in codes and "Land Acquisition" not in codes
    types = names(fresh.client, "/projects/setup/types")
    assert types[0] == "General contracting" and "Raw land acquisition" not in types

    assert patch(fresh.client, company_type="developer").json()["company_type"] == "developer"
    codes = names(fresh.client, "/cost-codes")
    assert "Land Acquisition" in codes and "Concrete Works" not in codes
    types = names(fresh.client, "/projects/setup/types")
    assert "General contracting" not in types and "Raw land acquisition" in types


def test_changed_cost_codes_are_kept(fresh):
    assert api.post("/cost-codes", headers=headers(fresh.client), json={"code": "99", "name": "Ours"}).status_code == 201
    assert patch(fresh.client, company_type="contractor").status_code == 200
    codes = names(fresh.client, "/cost-codes")
    assert "Ours" in codes and "Land Acquisition" in codes and "Concrete Works" not in codes


def test_company_with_projects_keeps_its_lists(org):
    before = names(org.client, "/cost-codes"), names(org.client, "/projects/setup/types")
    assert patch(org.client, company_type="contractor").json()["company_type"] == "contractor"
    assert (names(org.client, "/cost-codes"), names(org.client, "/projects/setup/types")) == before
    assert patch(org.client, company_type="plumber").status_code == 422
    assert patch(org.client, company_type="both").status_code == 200


def test_setup_flags_and_list(service, org):
    first = progress(org.client)
    assert (first["hidden"], first["profile"], first["project"]) == (False, False, True)
    assert patch(org.client, setup_done=True, setup_hidden=True, legal_name="Ob LLC").json()["setup_done_at"]
    after = progress(org.client)
    assert after["hidden"] and after["profile"]
    member = add_member(service, org.org_id, "project_manager")
    assert patch(member.client, setup_done=True).status_code == 403
    assert progress(org.client)["team"]


def test_opening_a_page_ticks_it(service, org):
    """The seeded company has its own cost code, so only approvals starts unticked."""
    assert not progress(org.client)["approvals"]
    put = lambda client, step: api.put(f"/organizations/me/setup/{step}", headers=headers(client)).status_code  # noqa: E731
    member = add_member(service, org.org_id, "project_manager")
    assert put(member.client, "approvals") == 403
    assert put(org.client, "nothing") == 422
    assert put(org.client, "approvals") == put(org.client, "approvals") == 204
    assert progress(org.client)["approvals"]
    assert service.table("organizations").select("setup_seen").eq("id", org.org_id).execute().data[0]["setup_seen"] == ["approvals"]


def test_import_vendors(org):
    data = xlsx([("Ace Electric", "Ann Lee", "ANN@ace.com", "555-1", "electrical, Wizardry", "06/30/2027"),
                 ("ace electric", "Bo Ray", "bo@ace.com", None, "Plumbing", None),
                 ("Vendor ob", None, None, None, None, None),
                 (None, None, None, None, None, None),
                 ("Solo Roofing", "No Email", None, "555-2", None, None)], HEAD)
    preview = send(org.client, "/vendors/import/preview", data)
    assert preview.status_code == 200, preview.text
    body = preview.json()
    assert (body["added"], body["skipped"], body["errors"]) == (2, 1, 0)
    assert [r["action"] for r in body["rows"]] == ["add", "add", "skip", "add"]
    assert "Wizardry" in body["rows"][0]["note"] and "vendors" not in body
    assert "Ace Electric" not in listed(org.client)

    assert send(org.client, "/vendors/import", data).status_code == 200
    found = listed(org.client)
    ace = found["Ace Electric"]
    assert [(c["email"], c["is_primary"]) for c in ace["contacts"]] == [("ann@ace.com", True), ("bo@ace.com", False)]
    assert {t["name"] for t in ace["trades"]} == {"Electrical", "Plumbing"}
    assert ace["insurance_expires_on"] == "2027-06-30"
    assert found["Solo Roofing"]["phone"] == "555-2"
    again = send(org.client, "/vendors/import", data).json()
    assert (again["added"], again["skipped"]) == (0, 4)


def test_import_errors_add_nothing(service, org):
    data = xlsx([("Good Co", None, None, None, None, None), (None, "X", "x@y.com", None, None, None),
                 ("Bad Co", "B", "not-an-email", None, None, "soon")], HEAD)
    r = send(org.client, "/vendors/import", data)
    assert r.status_code == 422 and r.json()["detail"]["errors"] == 2
    assert "Good Co" not in listed(org.client)
    assert send(org.client, "/vendors/import", xlsx([("a",)], ("Name",))).status_code == 422


def test_import_needs_manage_vendors(service, org):
    role = service.table("roles").insert({"organization_id": org.org_id, "key": "looker", "name": "Looker"}).execute()
    assert role.data
    member = add_member(service, org.org_id, "looker")
    assert send(member.client, "/vendors/import", xlsx([("X Co",)], ("Company name",))).status_code == 403
    assert api.get("/vendors/import/template", headers=headers(member.client)).status_code == 403
    template = api.get("/vendors/import/template", headers=headers(org.client))
    assert template.status_code == 200
    assert send(org.client, "/vendors/import/preview", template.content).json()["rows"] == []
