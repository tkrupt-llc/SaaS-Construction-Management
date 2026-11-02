"""Task 7.1 (2/9): project phases, the team, and team-based visibility."""
import uuid

import pytest
from postgrest.exceptions import APIError

from conftest import _make_tenant
from test_roles_permissions import add_member, create_role


@pytest.fixture(scope="module")
def org(service):
    tenant = _make_tenant(service, "pv")
    create_role(service, tenant.org_id, "portfolio", ["projects.view_all"])
    service.table("roles").insert({"organization_id": tenant.org_id, "key": "staff", "name": "Staff"}).execute()
    return tenant


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "pw")


@pytest.fixture(scope="module")
def pm(service, org):
    return add_member(service, org.org_id, "project_manager")


@pytest.fixture(scope="module")
def engineer(service, org):
    return add_member(service, org.org_id, "staff")


@pytest.fixture(scope="module")
def outsider(service, org):
    return add_member(service, org.org_id, "project_manager")


@pytest.fixture(scope="module")
def portfolio(service, org):
    return add_member(service, org.org_id, "portfolio")


def project_role(service, org, key):
    return service.table("project_roles").select("id").eq("organization_id", org.org_id).eq("key", key).execute().data[0]["id"]


def new_project(service, org, creator_id, name=None):
    return service.table("projects").insert({"organization_id": org.org_id, "name": name or f"P {uuid.uuid4().hex[:6]}",
                                             "created_by": creator_id}).execute().data[0]


def join(service, org, project_id, user_id, *role_keys):
    service.table("project_members").upsert({"organization_id": org.org_id, "project_id": project_id,
                                             "user_id": user_id}).execute()
    for key in role_keys:
        service.table("project_member_roles").insert({"organization_id": org.org_id, "project_id": project_id,
                                                      "user_id": user_id,
                                                      "project_role_id": project_role(service, org, key)}).execute()


def can_see(service, org, project_id, user_id) -> bool:
    return service.rpc("fn_user_can_see_project", {"p_organization_id": org.org_id, "p_project_id": project_id,
                                                   "p_user": user_id}).execute().data


def can_edit(service, org, project_id, user_id) -> bool:
    return service.rpc("fn_user_can_edit_project", {"p_organization_id": org.org_id, "p_project_id": project_id,
                                                    "p_user": user_id}).execute().data


def test_creator_joins_the_team_automatically(service, org, pm):
    project = new_project(service, org, pm.user_id)
    members = service.table("project_members").select("user_id").eq("project_id", project["id"]).execute().data
    assert [m["user_id"] for m in members] == [pm.user_id]


def test_existing_projects_keep_their_creator_on_the_team(service, org):
    members = service.table("project_members").select("user_id").eq("project_id", org.project_id).execute().data
    assert org.user_id in {m["user_id"] for m in members}


def test_team_member_sees_project_and_others_do_not(service, org, pm, outsider):
    project = new_project(service, org, pm.user_id)
    assert can_see(service, org, project["id"], pm.user_id) is True
    assert can_see(service, org, project["id"], outsider.user_id) is False


def test_view_all_and_manage_all_see_everything(service, org, pm, portfolio):
    project = new_project(service, org, pm.user_id)
    assert can_see(service, org, project["id"], portfolio.user_id) is True   # View all projects
    assert can_see(service, org, project["id"], org.user_id) is True         # Admin: Manage all projects
    assert can_edit(service, org, project["id"], portfolio.user_id) is False
    assert can_edit(service, org, project["id"], org.user_id) is True


def test_rls_hides_projects_from_non_members(service, org, pm, outsider):
    project = new_project(service, org, pm.user_id)
    assert outsider.client.table("projects").select("id").eq("id", project["id"]).execute().data == []
    assert pm.client.table("projects").select("id").eq("id", project["id"]).execute().data != []


def test_edit_right_comes_from_a_managing_role_or_manage_all(service, org, pm, engineer):
    project = new_project(service, org, pm.user_id)
    join(service, org, project["id"], engineer.user_id, "site_engineer")
    assert can_see(service, org, project["id"], engineer.user_id) is True
    assert can_edit(service, org, project["id"], engineer.user_id) is False
    assert can_edit(service, org, project["id"], pm.user_id) is False         # on the team, no managing role yet
    join(service, org, project["id"], pm.user_id, "project_manager")
    assert can_edit(service, org, project["id"], pm.user_id) is True


def test_inactive_member_loses_project_access(service, org, pm):
    leaver = add_member(service, org.org_id, "project_manager")
    project = new_project(service, org, pm.user_id)
    join(service, org, project["id"], leaver.user_id, "project_manager")
    assert can_see(service, org, project["id"], leaver.user_id) is True
    service.table("memberships").update({"is_active": False}).eq("organization_id", org.org_id) \
        .eq("user_id", leaver.user_id).execute()
    assert can_see(service, org, project["id"], leaver.user_id) is False
    assert can_edit(service, org, project["id"], leaver.user_id) is False


def test_current_phase_must_belong_to_the_project(service, org, pm):
    first, second = new_project(service, org, pm.user_id), new_project(service, org, pm.user_id)
    phase = service.table("project_phases").insert({"organization_id": org.org_id, "project_id": second["id"],
                                                    "name": "Construction", "position": 1}).execute().data[0]
    with pytest.raises(APIError):
        service.table("projects").update({"current_phase_id": phase["id"]}).eq("id", first["id"]).execute()
    service.table("projects").update({"current_phase_id": phase["id"]}).eq("id", second["id"]).execute()


def test_cross_tenant_rows_are_refused(service, org, other, pm):
    project = new_project(service, org, pm.user_id)
    with pytest.raises(APIError):   # a user from another organization cannot join
        service.table("project_members").insert({"organization_id": org.org_id, "project_id": project["id"],
                                                 "user_id": other.user_id}).execute()
    with pytest.raises(APIError):   # nor can another organization's project role be used
        other_role = project_role(service, other, "project_manager")
        service.table("project_member_roles").insert({"organization_id": org.org_id, "project_id": project["id"],
                                                      "user_id": pm.user_id, "project_role_id": other_role}).execute()


def test_helpers_answer_only_about_the_caller(service, org, pm, outsider):
    """A signed-in member cannot ask about someone else's access; the backend (service role) can."""
    project = new_project(service, org, pm.user_id)
    join(service, org, project["id"], pm.user_id, "project_manager")
    args = {"p_organization_id": org.org_id, "p_project_id": project["id"], "p_user": pm.user_id}
    assert pm.client.rpc("fn_user_can_see_project", args).execute().data is True
    assert outsider.client.rpc("fn_user_can_see_project", args).execute().data is False
    assert outsider.client.rpc("fn_user_can_edit_project", args).execute().data is False
    assert outsider.client.rpc("fn_is_active_member", {"p_organization_id": org.org_id,
                                                        "p_user": pm.user_id}).execute().data is False
    assert service.rpc("fn_user_can_edit_project", args).execute().data is True
