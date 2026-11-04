"""Task 7.2 final review fixes: no active code under an inactive one, missing
import columns keep existing values, lists and imports past PostgREST's row cap,
and over-long values reported per row."""
import io
import uuid

import pytest
from fastapi.testclient import TestClient
from openpyxl import Workbook
from postgrest.exceptions import APIError

from conftest import _make_tenant
from test_roles_permissions import headers

from app.main import app

api = TestClient(app)
XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "cr")


def tag() -> str:
    return "V" + uuid.uuid4().hex[:4].upper()


def add(org, code, name, parent_id=None, is_active=True):
    return api.post("/cost-codes", headers=headers(org.client),
                    json={"code": code, "name": name, "parent_id": parent_id, "is_active": is_active})


def codes(org) -> dict[str, dict]:
    return {c["code"]: c for c in api.get("/cost-codes", headers=headers(org.client)).json()}


def send(org, path, data: bytes, filename="codes.csv", mime="text/csv"):
    return api.post(path, headers=headers(org.client), files={"file": (filename, data, mime)})


def xlsx(rows) -> bytes:
    book = Workbook()
    book.active.append(["Code", "Name", "Parent code", "Active"])
    for row in rows:
        book.active.append(list(row))
    out = io.BytesIO()
    book.save(out)
    return out.getvalue()


# 1. No active code under an inactive one -----------------------------------------------

def test_active_code_cannot_sit_under_an_inactive_parent(org):
    t = tag()
    off = add(org, t, "Off parent", is_active=False).json()
    child = add(org, f"{t}.1", "Active child", off["id"])
    assert child.status_code == 409 and "Turn on its parent first" in child.json()["detail"]
    assert add(org, f"{t}.2", "Inactive child", off["id"], is_active=False).status_code == 201
    leaf = add(org, f"{t}L", "Active leaf").json()
    moved = api.patch(f"/cost-codes/{leaf['id']}", headers=headers(org.client), json={"parent_id": off["id"]})
    assert moved.status_code == 409
    inactive_child = codes(org)[f"{t}.2"]
    on = api.patch(f"/cost-codes/{inactive_child['id']}", headers=headers(org.client), json={"is_active": True})
    assert on.status_code == 409


def test_wbs_active_item_cannot_sit_under_an_inactive_one(service, org):
    def save(name, parent_id=None, is_active=True):
        return service.rpc("fn_save_wbs_item", {
            "p_organization_id": org.org_id, "p_project_id": org.project_id, "p_item_id": None, "p_code": None,
            "p_name": name, "p_parent_id": parent_id, "p_is_active": is_active, "p_actor": org.user_id}).execute().data[0]
    off = save(f"Off {uuid.uuid4().hex[:4]}", is_active=False)
    with pytest.raises(APIError) as error:
        save("Active under off", off["id"])
    assert error.value.code == "PT409"
    assert save("Inactive under off", off["id"], is_active=False)


def test_import_refuses_active_row_under_inactive_parent(org):
    t = tag()
    add(org, t, "Off parent", is_active=False)
    preview = send(org, "/cost-codes/import/preview", f"Code,Name,Parent code\n{t}.1,Child,{t}\n".encode())
    assert preview.json()["rows"][0]["error"] == "Its parent is turned off"
    both_on = send(org, "/cost-codes/import/preview", f"Code,Name,Parent code,Active\n{t},Parent,,yes\n{t}.1,Child,{t},yes\n".encode())
    assert both_on.json()["errors"] == 0


# 2. A missing optional column keeps existing values ------------------------------------

def test_missing_parent_and_active_columns_keep_existing_values(org):
    t = tag()
    parent = add(org, t, "Parent").json()
    add(org, f"{t}.1", "Child", parent["id"])
    off = add(org, f"{t}X", "Off code", is_active=False).json()
    result = send(org, "/cost-codes/import", f"Code,Name\n{t}.1,Child renamed\n{t}X,Off renamed\n".encode())
    assert result.status_code == 200, result.text
    listed = codes(org)
    assert listed[f"{t}.1"]["name"] == "Child renamed" and listed[f"{t}.1"]["parent_id"] == parent["id"]
    assert listed[f"{t}X"]["is_active"] is False and listed[f"{t}X"]["id"] == off["id"]


def test_present_but_blank_parent_still_moves_to_top_level(org):
    t = tag()
    parent = add(org, t, "Parent").json()
    add(org, f"{t}.1", "Child", parent["id"])
    send(org, "/cost-codes/import", f"Code,Name,Parent code\n{t}.1,Child,\n".encode())
    assert codes(org)[f"{t}.1"]["parent_id"] is None


# 3. Past PostgREST's 1,000-row cap ------------------------------------------------------

def test_lists_and_import_past_the_row_cap(org):
    t = tag()
    rows = [(f"{t}-{i:04d}", f"Row {i}", None, None) for i in range(1500)]
    rows[1200] = (f"{t}-1200", None, None, None)   # the only bad row, past row 1,000
    preview = send(org, "/cost-codes/import/preview", xlsx(rows), "codes.xlsx", XLSX).json()
    assert len(preview["rows"]) == 1500 and preview["errors"] == 1
    failed = send(org, "/cost-codes/import", xlsx(rows), "codes.xlsx", XLSX)
    assert failed.status_code == 422
    rows[1200] = (f"{t}-1200", "Row 1200", None, None)
    assert send(org, "/cost-codes/import", xlsx(rows), "codes.xlsx", XLSX).status_code == 200
    listed = codes(org)
    assert sum(code.startswith(f"{t}-") for code in listed) == 1500
    last = listed[f"{t}-1499"]
    renamed = api.patch(f"/cost-codes/{last['id']}", headers=headers(org.client), json={"name": "Last one"})
    assert renamed.status_code == 200 and renamed.json()["name"] == "Last one"


# 4. Over-long values are reported per row -----------------------------------------------

def test_over_long_code_or_name_is_a_row_error(org):
    long_code, long_name = "C" * 31, "N" * 201
    preview = send(org, "/cost-codes/import/preview", f"Code,Name\n{long_code},Fine\n{tag()},{long_name}\n".encode()).json()
    assert [r["error"] for r in preview["rows"]] == ["Code is longer than 30 characters",
                                                     "Name is longer than 200 characters"]
