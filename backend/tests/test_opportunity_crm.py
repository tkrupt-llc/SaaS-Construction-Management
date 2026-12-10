"""Opportunities as a CRM: contacts, activity, the next step and stage history."""
from datetime import date, timedelta

from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_dashboards import open_items
from test_opportunities import create, dev, opp_url, org, priced  # noqa: F401
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


def call(method, client, d, rest, **body):
    return api.request(method, opp_url(d, rest), headers=headers(client), **({"json": body} if body else {}))


def follow_ups(org, client):
    return [i for i in open_items(org, client)["items"] if i["kind"] == "follow_up"]


def test_contacts(org, dev):
    d = create(dev.client).json()
    got = call("POST", dev.client, d, "/contacts", name="Sam Broker", company="Landmark", role="Broker", email="", phone="555")
    assert got.status_code == 201, got.text
    k = got.json()["contacts"][0]
    assert (k["name"], k["company"], k["email"]) == ("Sam Broker", "Landmark", None)
    assert call("POST", dev.client, d, "/contacts", name="  ").status_code == 422
    assert call("PUT", dev.client, d, f"/contacts/{k['id']}", name="Sam B").json()["contacts"][0]["name"] == "Sam B"
    other = create(dev.client, name="Other").json()
    assert call("PUT", dev.client, other, f"/contacts/{k['id']}", name="X").status_code == 404   # another deal's contact
    assert call("DELETE", dev.client, d, f"/contacts/{k['id']}").json()["contacts"] == []


def test_activity_and_stage_history(service, org, dev):
    d = create(dev.client).json()
    got = call("POST", dev.client, d, "/activities", kind="call", body="Owner wants $2M", happened_on="2026-01-05")
    assert got.status_code == 201, got.text
    future = (date.today() + timedelta(days=5)).isoformat()
    assert call("POST", dev.client, d, "/activities", kind="note", body="x", happened_on=future).status_code == 422
    assert call("POST", dev.client, d, "/activities", kind="stage", body="x").status_code == 422
    moved = call("PATCH", dev.client, d, "", status="under_evaluation").json()
    stage, note = moved["activities"]                                     # newest first
    assert (stage["kind"], stage["from_status"], stage["to_status"]) == ("stage", "new", "under_evaluation")
    assert stage["by"] and note["body"] == "Owner wants $2M"
    assert moved["opportunity"]["last_activity_on"] == "2026-01-05"       # stage changes don't count
    assert call("DELETE", dev.client, d, f"/activities/{stage['id']}").status_code == 404   # history stays
    assert len(call("DELETE", dev.client, d, f"/activities/{note['id']}").json()["activities"]) == 1


def test_next_step_shows_on_home_until_done(org, dev):
    d = create(dev.client).json()
    soon = (date.today() + timedelta(days=2)).isoformat()
    assert call("PUT", dev.client, d, "/next-step", next_step="Call the broker").status_code == 422   # needs a date
    got = call("PUT", dev.client, d, "/next-step", next_step="Call the broker", next_step_on=soon)
    assert got.status_code == 200, got.text
    assert got.json()["opportunity"]["next_step_on"] == soon
    mine = follow_ups(org, dev.client)
    assert [(i["title"], i["sub"], i["due"]) for i in mine] == [("Call the broker", "Riverside lots", soon)]
    assert follow_ups(org, org.client) == []                              # only its owner's
    done = call("PUT", dev.client, d, "/next-step", done=True).json()
    assert done["opportunity"]["next_step"] is None
    assert [(a["kind"], a["body"]) for a in done["activities"]] == [("next_step", "Call the broker")]
    assert follow_ups(org, dev.client) == []
    call("PUT", dev.client, d, "/next-step", next_step="Later", next_step_on="2099-01-01")
    assert follow_ups(org, dev.client) == []                              # more than a week away


def test_stays_open_during_the_decision_and_closed_to_others(service, org, dev):
    d = priced(dev.client)
    assert call("POST", dev.client, d, "/go-no-go").status_code == 200
    assert call("PATCH", dev.client, d, "", name="x").status_code == 409
    assert call("POST", dev.client, d, "/activities", kind="call", body="Chased the board").status_code == 201
    executive = add_member(service, org.org_id, "executive")
    assert len(call("GET", executive.client, d, "").json()["activities"]) >= 2   # reads them
    assert call("POST", executive.client, d, "/contacts", name="X").status_code == 403
    assert call("PUT", executive.client, d, "/next-step", done=True).status_code == 403
    stranger = _make_tenant(service, "cx")
    assert call("POST", stranger.client, d, "/activities", body="x").status_code == 404
