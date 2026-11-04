"""Task 7.2 (2/8): the functions that change cost codes, cost types, a project's
work breakdown and its hidden codes."""
import uuid

import pytest
from postgrest.exceptions import APIError

from conftest import _make_tenant
from test_roles_permissions import add_member


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "cf")


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "cg")


@pytest.fixture(scope="module")
def engineer(service, org):
    """On the project's team, with a role that does not manage it."""
    member = add_member(service, org.org_id, "project_manager")
    role = (service.table("project_roles").select("id").eq("organization_id", org.org_id)
            .eq("key", "site_engineer").execute().data[0]["id"])
    service.table("project_members").insert({"organization_id": org.org_id, "project_id": org.project_id,
                                             "user_id": member.user_id}).execute()
    service.table("project_member_roles").insert({"organization_id": org.org_id, "project_id": org.project_id,
                                                  "user_id": member.user_id, "project_role_id": role}).execute()
    return member


@pytest.fixture(scope="module")
def outsider(service, org):
    return add_member(service, org.org_id, "project_manager")


def rpc(service, name, **params):
    return service.rpc(name, params).execute().data


def raises(code, fn):
    with pytest.raises(APIError) as error:
        fn()
    assert error.value.code == code, error.value
    return error.value


def save_code(service, org, code, name, parent_id=None, code_id=None, is_active=True):
    return rpc(service, "fn_save_cost_code", p_organization_id=org.org_id, p_cost_code_id=code_id, p_code=code,
               p_name=name, p_parent_id=parent_id, p_is_active=is_active, p_actor=org.user_id)[0]


def live_codes(service, org):
    return {r["code"] for r in service.table("cost_codes").select("code").eq("organization_id", org.org_id)
            .is_("deleted_at", "null").execute().data}


def code_id(service, org, code):
    return (service.table("cost_codes").select("id").eq("organization_id", org.org_id).eq("code", code)
            .is_("deleted_at", "null").execute().data[0]["id"])


def use_in_budget(service, org, cost_code_id):
    budget = service.table("budgets").select("id").eq("project_id", org.project_id).execute().data
    budget_id = budget[0]["id"] if budget else service.table("budgets").insert({
        "organization_id": org.org_id, "project_id": org.project_id, "created_by": org.user_id}).execute().data[0]["id"]
    service.table("budget_lines").insert({"organization_id": org.org_id, "budget_id": budget_id,
                                          "cost_code_id": cost_code_id}).execute()


def test_save_and_delete_cost_code(service, org):
    tag = uuid.uuid4().hex[:4].upper()
    top = save_code(service, org, f"  {tag} ", "Site works")
    assert top["code"] == tag and top["level"] == 1
    child = save_code(service, org, f"{tag}.1", "Earthworks", top["id"])
    assert child["level"] == 2
    renamed = save_code(service, org, child["code"], "Earthworks and grading", top["id"], code_id=child["id"])
    assert renamed["name"] == "Earthworks and grading"
    error = raises("PT409", lambda: save_code(service, org, f" {tag.lower()} ", "Duplicate"))
    assert "already exists" in error.message

    used = save_code(service, org, f"{tag}.2", "Used")
    use_in_budget(service, org, used["id"])
    error = raises("PT409", lambda: rpc(service, "fn_delete_cost_code", p_organization_id=org.org_id,
                                         p_cost_code_id=used["id"], p_actor=org.user_id))
    assert "turn it off instead" in error.message
    raises("PT409", lambda: rpc(service, "fn_delete_cost_code", p_organization_id=org.org_id,
                                 p_cost_code_id=top["id"], p_actor=org.user_id))
    rpc(service, "fn_delete_cost_code", p_organization_id=org.org_id, p_cost_code_id=child["id"], p_actor=org.user_id)
    assert f"{tag}.1" not in live_codes(service, org)


def test_delete_removes_project_hidden_rows(service, org):
    leaf = save_code(service, org, f"H{uuid.uuid4().hex[:4]}", "Hidden then deleted")
    rpc(service, "fn_set_project_hidden_cost_codes", p_organization_id=org.org_id, p_project_id=org.project_id,
        p_cost_code_ids=[leaf["id"]], p_actor=org.user_id)
    rpc(service, "fn_delete_cost_code", p_organization_id=org.org_id, p_cost_code_id=leaf["id"], p_actor=org.user_id)
    assert service.table("project_hidden_cost_codes").select("cost_code_id").eq("cost_code_id", leaf["id"]) \
        .execute().data == []


def test_cost_types_save_reorder_delete(service, org):
    rental = rpc(service, "fn_save_cost_type", p_organization_id=org.org_id, p_cost_type_id=None, p_code="R",
                 p_name="Rental", p_is_active=True, p_actor=org.user_id)[0]
    types = (service.table("cost_types").select("id,code,sort_order").eq("organization_id", org.org_id)
             .order("sort_order").execute().data)
    assert types[-1]["code"] == "R"
    raises("PT409", lambda: rpc(service, "fn_save_cost_type", p_organization_id=org.org_id, p_cost_type_id=None,
                                 p_code=" r ", p_name="Rentals", p_is_active=True, p_actor=org.user_id))
    ids = [t["id"] for t in types]
    raises("PT422", lambda: rpc(service, "fn_reorder_cost_types", p_organization_id=org.org_id,
                                 p_ids=ids[1:], p_actor=org.user_id))
    reordered = [ids[-1]] + ids[:-1]
    rpc(service, "fn_reorder_cost_types", p_organization_id=org.org_id, p_ids=reordered, p_actor=org.user_id)
    after = (service.table("cost_types").select("id").eq("organization_id", org.org_id).order("sort_order")
             .execute().data)
    assert [t["id"] for t in after] == reordered
    rpc(service, "fn_delete_cost_type", p_organization_id=org.org_id, p_cost_type_id=rental["id"], p_actor=org.user_id)
    assert not service.table("cost_types").select("id").eq("id", rental["id"]).execute().data


def test_hidden_codes_replace_the_set(service, org, other):
    a, b = code_id(service, org, "07"), code_id(service, org, "08")

    def hide(ids):
        rpc(service, "fn_set_project_hidden_cost_codes", p_organization_id=org.org_id, p_project_id=org.project_id,
            p_cost_code_ids=ids, p_actor=org.user_id)

    def hidden():
        return {r["cost_code_id"] for r in service.table("project_hidden_cost_codes").select("cost_code_id")
                .eq("project_id", org.project_id).execute().data}

    hide([a, b])
    assert hidden() == {a, b}
    hide([b])
    assert hidden() == {b}
    with pytest.raises(APIError) as error:
        hide([code_id(service, other, "01")])
    assert error.value.code in ("PT404", "PT422")
    assert hidden() == {b}


def test_wbs_save_reorder_delete(service, org):
    def save(name, parent_id=None, item_id=None, code=None):
        return rpc(service, "fn_save_wbs_item", p_organization_id=org.org_id, p_project_id=org.project_id,
                   p_item_id=item_id, p_code=code, p_name=name, p_parent_id=parent_id, p_is_active=True,
                   p_actor=org.user_id)[0]

    root = save(f"Phase {uuid.uuid4().hex[:4]}")
    tower_a, tower_b = save("Tower A", root["id"]), save("Tower B", root["id"])
    assert (tower_a["position"], tower_b["position"]) == (1, 2)
    level = save("Level 1", tower_a["id"])
    assert level["level"] == 3
    raises("PT409", lambda: save("tower a", root["id"]))

    rpc(service, "fn_reorder_wbs", p_organization_id=org.org_id, p_project_id=org.project_id,
        p_parent_id=root["id"], p_ids=[tower_b["id"], tower_a["id"]], p_actor=org.user_id)
    rows = {r["id"]: r["position"] for r in service.table("project_wbs_items").select("id,position")
            .eq("parent_id", root["id"]).execute().data}
    assert rows[tower_b["id"]] < rows[tower_a["id"]]
    raises("PT422", lambda: rpc(service, "fn_reorder_wbs", p_organization_id=org.org_id,
                                 p_project_id=org.project_id, p_parent_id=root["id"],
                                 p_ids=[tower_b["id"], level["id"]], p_actor=org.user_id))
    raises("PT409", lambda: rpc(service, "fn_delete_wbs_item", p_organization_id=org.org_id,
                                 p_project_id=org.project_id, p_item_id=tower_a["id"], p_actor=org.user_id))
    rpc(service, "fn_delete_wbs_item", p_organization_id=org.org_id, p_project_id=org.project_id,
        p_item_id=level["id"], p_actor=org.user_id)
    assert service.table("project_wbs_items").select("deleted_at").eq("id", level["id"]).execute().data[0]["deleted_at"]


def test_project_functions_need_project_edit(service, org, engineer, outsider):
    for actor, code in ((engineer, "PT403"), (outsider, "PT404")):
        raises(code, lambda: rpc(service, "fn_save_wbs_item", p_organization_id=org.org_id,
                                 p_project_id=org.project_id, p_item_id=None, p_code=None, p_name="Nope",
                                 p_parent_id=None, p_is_active=True, p_actor=actor.user_id))
        raises(code, lambda: rpc(service, "fn_set_project_hidden_cost_codes", p_organization_id=org.org_id,
                                 p_project_id=org.project_id, p_cost_code_ids=[], p_actor=actor.user_id))
