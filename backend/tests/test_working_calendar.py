"""Phase 4 Task 4.3: the working week per organization, and its holidays.

Fixed dates: 2030-01-03 is a Thursday, 01-04 Friday, 01-05 Saturday,
01-06 Sunday, 01-07 Monday. (Each test tenant is seeded with a holiday on
2030-01-01, which these tests stay clear of.)"""
import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "wc")


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "wd")


@pytest.fixture(scope="module")
def pm(service, org):
    return add_member(service, org.org_id, "project_manager")


@pytest.fixture(autouse=True)
def default_week(org):
    yield
    api.delete("/settings/calendar.weekend", headers=headers(org.client))


def is_business_day(service, org, day) -> bool:
    return service.rpc("fn_is_business_day", {"p_organization_id": org.org_id, "p_date": day}).execute().data


def add_business_days(service, org, start, days) -> str:
    return service.rpc("fn_add_business_days", {"p_organization_id": org.org_id, "p_start": start,
                                                "p_days": days}).execute().data


def holiday(client, day, name="Holiday"):
    return api.post("/organizations/holidays", headers=headers(client), json={"holiday_date": day, "name": name})


def test_weekend_is_a_registered_setting(org):
    found = {s["key"]: s for s in api.get("/settings", headers=headers(org.client)).json()}
    setting = found["calendar.weekend"]
    assert (setting["value"], setting["source"], setting["edit_permission"]) == ("sat_sun", "platform", "organization.manage")
    assert {c["value"] for c in setting["choices"]} == {"sat_sun", "fri_sat", "sun", "fri", "sat"}


def test_default_weekend_is_saturday_and_sunday(service, org):
    assert [is_business_day(service, org, d) for d in ["2030-01-04", "2030-01-05", "2030-01-06"]] == [True, False, False]
    assert add_business_days(service, org, "2030-01-03", 1) == "2030-01-04"
    assert add_business_days(service, org, "2030-01-04", 1) == "2030-01-07"


def test_friday_and_saturday_weekend(service, org):
    assert api.put("/settings/calendar.weekend", headers=headers(org.client), json={"value": "fri_sat"}).status_code == 200
    assert [is_business_day(service, org, d) for d in ["2030-01-04", "2030-01-05", "2030-01-06"]] == [False, False, True]
    assert add_business_days(service, org, "2030-01-03", 1) == "2030-01-06"


def test_one_day_weekends(service, org):
    for choice, off in [("sun", "2030-01-06"), ("fri", "2030-01-04"), ("sat", "2030-01-05")]:
        assert api.put("/settings/calendar.weekend", headers=headers(org.client), json={"value": choice}).status_code == 200
        week = ["2030-01-04", "2030-01-05", "2030-01-06"]
        assert [d for d in week if not is_business_day(service, org, d)] == [off], choice


def test_only_organization_managers_change_the_weekend(org, pm):
    assert api.put("/settings/calendar.weekend", headers=headers(pm.client), json={"value": "fri_sat"}).status_code == 403


def test_holidays_are_listed_added_and_removed(service, org):
    added = holiday(org.client, "2030-01-07", "New Year bank holiday")
    assert added.status_code == 201, added.text
    assert added.json()["name"] == "New Year bank holiday"
    listed = api.get("/organizations/holidays", headers=headers(org.client)).json()
    assert ("2030-01-07", "New Year bank holiday") in {(h["holiday_date"], h["name"]) for h in listed}
    assert add_business_days(service, org, "2030-01-04", 1) == "2030-01-08"  # Monday is now a holiday
    assert holiday(org.client, "2030-01-07", "Again").status_code == 409
    assert api.delete(f"/organizations/holidays/{added.json()['id']}", headers=headers(org.client)).status_code == 204
    assert add_business_days(service, org, "2030-01-04", 1) == "2030-01-07"


def test_holiday_input_is_validated(org):
    assert holiday(org.client, "2030-01-09", "  ").status_code == 422
    assert holiday(org.client, "not-a-date").status_code == 422


def test_holidays_need_organization_manage_and_stay_in_their_tenant(org, other, pm):
    assert holiday(pm.client, "2030-02-01").status_code == 403
    assert api.get("/organizations/holidays", headers=headers(pm.client)).status_code == 200  # members can read
    mine = holiday(org.client, "2030-02-04", "Mine").json()
    assert mine["id"] not in {h["id"] for h in api.get("/organizations/holidays", headers=headers(other.client)).json()}
    assert api.delete(f"/organizations/holidays/{mine['id']}", headers=headers(other.client)).status_code == 404
    assert api.delete(f"/organizations/holidays/{mine['id']}", headers=headers(pm.client)).status_code == 403
    assert api.delete(f"/organizations/holidays/{mine['id']}", headers=headers(org.client)).status_code == 204
