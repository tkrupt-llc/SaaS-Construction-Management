"""A Documents area in each project: folders one level deep, files with versions.
Everyone who sees the project reads; project editors change."""
import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)
PDF = b"%PDF-1.4 drawing"
DWG = b"AC1032 drawing"


@pytest.fixture()
def org(service):
    return _make_tenant(service, "pd")


@pytest.fixture()
def pm(service, org):
    return team_member(service, org, "project_manager")


def url(org, rest=""):
    return f"/projects/{org.project_id}/documents{rest}"


def listing(org, client):
    found = api.get(url(org), headers=headers(client))
    assert found.status_code == 200, found.text
    return found.json()


def folder(data, name):
    return next(f for f in data["folders"] if f["name"] == name)


def upload(org, client, folder_id, data=PDF, file_name="A-101.pdf", **form):
    return api.post(url(org), headers=headers(client), data={"folder_id": folder_id, **form},
                    files={"file": (file_name, data, "application/octet-stream")})


def test_folders_documents_and_versions(service, org, pm):
    first = listing(org, pm.client)
    assert first["can_edit"] is True
    assert [f["name"] for f in first["folders"]] == ["Drawings", "Permits", "Reports", "Contracts", "Photos", "Other"]
    drawings, permits = folder(first, "Drawings")["id"], folder(first, "Permits")["id"]

    added = upload(org, pm.client, drawings, name="Ground floor plan", note="Issued for bid")
    assert added.status_code == 201, added.text
    doc = folder(added.json(), "Drawings")["documents"][0]
    assert (doc["name"], doc["version"], doc["file_name"], doc["note"]) == ("Ground floor plan", 1, "A-101.pdf", "Issued for bid")
    assert upload(org, pm.client, drawings, data=DWG, file_name="site.dwg").status_code == 201   # named after the file
    assert upload(org, pm.client, drawings, data=b"MZ program", file_name="x.exe").status_code == 422
    assert upload(org, pm.client, drawings, data=DWG, file_name="site.txt").status_code == 422

    # A new version: the list shows the latest; the earlier one stays.
    again = api.post(url(org, f"/{doc['id']}/versions"), headers=headers(pm.client), data={"note": "Rev B"},
                     files={"file": ("A-101 rev B.pdf", PDF, "application/octet-stream")})
    assert again.status_code == 201, again.text
    latest = next(d for d in folder(again.json(), "Drawings")["documents"] if d["id"] == doc["id"])
    assert (latest["version"], latest["file_name"]) == (2, "A-101 rev B.pdf")
    history = api.get(url(org, f"/{doc['id']}/versions"), headers=headers(pm.client)).json()
    assert [(v["version"], v["note"]) for v in history] == [(2, "Rev B"), (1, "Issued for bid")]
    old = api.get(url(org, f"/{doc['id']}/versions/{history[1]['id']}/link"), headers=headers(pm.client))
    assert old.status_code == 200 and old.json()["url"]

    # Rename and move; folders.
    moved = api.patch(url(org, f"/{doc['id']}"), headers=headers(pm.client), json={"name": "Ground floor", "folder_id": permits})
    assert moved.status_code == 200
    assert [d["name"] for d in folder(moved.json(), "Permits")["documents"]] == ["Ground floor"]
    assert api.post(url(org, "/folders"), headers=headers(pm.client), json={"name": " permits "}).status_code == 409
    made = api.post(url(org, "/folders"), headers=headers(pm.client), json={"name": "Surveys"})
    assert made.status_code == 201 and folder(made.json(), "Surveys")["documents"] == []
    assert api.delete(url(org, f"/folders/{permits}"), headers=headers(pm.client)).status_code == 409   # not empty
    surveys = folder(made.json(), "Surveys")["id"]
    assert api.patch(url(org, f"/folders/{surveys}"), headers=headers(pm.client), json={"name": "Site surveys"}).status_code == 200
    assert api.delete(url(org, f"/folders/{surveys}"), headers=headers(pm.client)).status_code == 200

    # Deleting removes every version.
    assert api.delete(url(org, f"/{doc['id']}"), headers=headers(pm.client)).status_code == 204
    assert folder(listing(org, pm.client), "Permits")["documents"] == []
    assert api.get(url(org, f"/{doc['id']}/versions"), headers=headers(pm.client)).status_code == 404


def test_who_sees_and_changes_documents(service, org, pm):
    drawings = folder(listing(org, pm.client), "Drawings")["id"]
    doc = folder(upload(org, pm.client, drawings).json(), "Drawings")["documents"][0]
    engineer = team_member(service, org, "site_engineer")                          # on the team, can't edit
    seen = listing(org, engineer.client)
    assert seen["can_edit"] is False and folder(seen, "Drawings")["documents"][0]["id"] == doc["id"]
    assert api.get(url(org, f"/{doc['id']}/versions/{doc['version_id']}/link"), headers=headers(engineer.client)).status_code == 200
    assert upload(org, engineer.client, drawings).status_code == 403
    assert api.delete(url(org, f"/{doc['id']}"), headers=headers(engineer.client)).status_code == 403
    assert api.post(url(org, "/folders"), headers=headers(engineer.client), json={"name": "Mine"}).status_code == 403
    outsider = add_member(service, org.org_id, "project_manager")                  # not on the project
    assert api.get(url(org), headers=headers(outsider.client)).status_code == 404
    other = _make_tenant(service, "pe")
    assert api.get(url(org, f"/{doc['id']}/versions"), headers=headers(other.client)).status_code == 404
