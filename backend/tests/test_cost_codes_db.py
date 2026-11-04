"""Task 7.2 (1/8): cost types, project work breakdown and hidden codes, and the
new rules on cost codes (database level)."""
import uuid

import pytest
from postgrest.exceptions import APIError

from conftest import _make_tenant
from test_roles_permissions import add_member

COST_TYPES = [("L", "Labor"), ("M", "Materials"), ("E", "Equipment"), ("S", "Subcontract"),
              ("PS", "Professional services"), ("O", "Other")]


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "cc")


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "cd")


@pytest.fixture(scope="module")
def outsider(service, org):
    return add_member(service, org.org_id, "project_manager")


def code_id(service, org, code):
    return (service.table("cost_codes").select("id").eq("organization_id", org.org_id).eq("code", code)
            .is_("deleted_at", "null").execute().data[0]["id"])


def add_code(service, org, code, name, parent_id=None):
    return service.table("cost_codes").insert({"organization_id": org.org_id, "code": code, "name": name,
                                               "parent_id": parent_id}).execute().data[0]


def add_wbs(service, org, name, parent_id=None, project_id=None, code=None):
    return service.table("project_wbs_items").insert({
        "organization_id": org.org_id, "project_id": project_id or org.project_id, "name": name,
        "parent_id": parent_id, "code": code}).execute().data[0]


def raises(code, fn):
    with pytest.raises(APIError) as error:
        fn()
    assert error.value.code == code, error.value
    return error.value


def test_new_org_gets_cost_types_and_permission(service, org):
    types = (service.table("cost_types").select("code,name,sort_order,is_active")
             .eq("organization_id", org.org_id).order("sort_order").execute().data)
    assert [(t["code"], t["name"]) for t in types] == COST_TYPES
    assert all(t["is_active"] for t in types)
    admin = service.table("roles").select("id").eq("organization_id", org.org_id).eq("key", "admin").execute().data[0]
    held = (service.table("role_permissions").select("permission_key").eq("role_id", admin["id"])
            .eq("permission_key", "cost_codes.manage").execute().data)
    assert held


def test_cost_type_code_and_name_unique(service, org, other):
    with pytest.raises(APIError):
        service.table("cost_types").insert({"organization_id": org.org_id, "code": "l", "name": "Labour",
                                            "sort_order": 50}).execute()
    with pytest.raises(APIError):
        service.table("cost_types").insert({"organization_id": org.org_id, "code": "LB", "name": "labor",
                                            "sort_order": 51}).execute()
    service.table("cost_types").insert({"organization_id": other.org_id, "code": "X", "name": "Extra",
                                        "sort_order": 50}).execute()


def test_code_in_use_cannot_change_number_but_can_be_renamed(service, org):
    code = add_code(service, org, f"U{uuid.uuid4().hex[:4]}", "Used code")
    budget = service.table("budgets").select("id").eq("project_id", org.project_id).execute().data
    budget_id = budget[0]["id"] if budget else service.table("budgets").insert({
        "organization_id": org.org_id, "project_id": org.project_id, "created_by": org.user_id}).execute().data[0]["id"]
    service.table("budget_lines").insert({"organization_id": org.org_id, "budget_id": budget_id,
                                          "cost_code_id": code["id"]}).execute()
    error = raises("PT409", lambda: service.table("cost_codes").update({"code": code["code"] + "X"})
                   .eq("id", code["id"]).execute())
    assert "its number cannot change" in error.message
    renamed = service.table("cost_codes").update({"name": "Renamed"}).eq("id", code["id"]).execute().data[0]
    assert renamed["name"] == "Renamed"


def test_code_with_active_children_cannot_be_turned_off(service, org):
    parent = add_code(service, org, f"P{uuid.uuid4().hex[:4]}", "Parent")
    child = add_code(service, org, parent["code"] + ".1", "Child", parent["id"])
    error = raises("PT409", lambda: service.table("cost_codes").update({"is_active": False})
                   .eq("id", parent["id"]).execute())
    assert "Turn off its sub-codes first" in error.message
    service.table("cost_codes").update({"is_active": False}).eq("id", child["id"]).execute()
    assert service.table("cost_codes").update({"is_active": False}).eq("id", parent["id"]).execute().data


def test_wbs_levels_loops_and_same_project(service, org):
    a = add_wbs(service, org, f"Tower {uuid.uuid4().hex[:4]}")
    b = add_wbs(service, org, "Level 1", a["id"])
    c = add_wbs(service, org, "Zone 1", b["id"])
    d = add_wbs(service, org, "Room 1", c["id"])
    assert d["level"] == 4
    error = raises("PT422", lambda: add_wbs(service, org, "Too deep", d["id"]))
    assert "at most 4 levels deep" in error.message

    other_project = service.table("projects").insert({"organization_id": org.org_id, "name": "Other project",
                                                      "created_by": org.user_id}).execute().data[0]
    error = raises("PT422", lambda: add_wbs(service, org, "Stray", a["id"], project_id=other_project["id"]))
    assert "same project" in error.message

    raises("PT422", lambda: service.table("project_wbs_items").update({"parent_id": c["id"]})
           .eq("id", a["id"]).execute())
    raises("PT409", lambda: service.table("project_wbs_items").update({"deleted_at": "now()"})
           .eq("id", c["id"]).execute())


def test_wbs_sibling_names_and_codes_unique(service, org):
    root = add_wbs(service, org, f"Site {uuid.uuid4().hex[:4]}")
    add_wbs(service, org, "Tower A", root["id"])
    with pytest.raises(APIError):
        add_wbs(service, org, "tower a", root["id"])
    other_root = add_wbs(service, org, f"Site {uuid.uuid4().hex[:4]}")
    add_wbs(service, org, "Tower A", other_root["id"])
    tag = f"W{uuid.uuid4().hex[:4]}"
    add_wbs(service, org, "Coded", root["id"], code=tag)
    with pytest.raises(APIError):
        add_wbs(service, org, "Coded twice", other_root["id"], code=tag.lower())


def test_hidden_code_must_be_a_company_code_of_same_org(service, org, other):
    foreign = code_id(service, other, "01")
    with pytest.raises(APIError):
        service.table("project_hidden_cost_codes").insert({"organization_id": org.org_id, "project_id": org.project_id,
                                                           "cost_code_id": foreign}).execute()
    service.table("project_hidden_cost_codes").insert({"organization_id": org.org_id, "project_id": org.project_id,
                                                       "cost_code_id": code_id(service, org, "10")}).execute()


def test_rls_reads(service, org, outsider):
    add_wbs(service, org, f"Visible {uuid.uuid4().hex[:4]}")
    # The tenant's admin created the project, so is on its team.
    assert org.client.table("project_wbs_items").select("id").eq("project_id", org.project_id).execute().data
    assert org.client.table("project_hidden_cost_codes").select("cost_code_id").eq("project_id", org.project_id) \
        .execute().data
    assert outsider.client.table("project_wbs_items").select("id").eq("project_id", org.project_id).execute().data == []
    assert outsider.client.table("project_hidden_cost_codes").select("cost_code_id") \
        .eq("project_id", org.project_id).execute().data == []
    assert len(outsider.client.table("cost_types").select("id").eq("organization_id", org.org_id).execute().data) >= 6
