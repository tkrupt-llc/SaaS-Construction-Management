"""Task 7.2 (4/8): importing cost codes from Excel or CSV, and exporting them."""
import csv
import io
import uuid

import pytest
from fastapi.testclient import TestClient
from openpyxl import Workbook, load_workbook

from conftest import _make_tenant
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)
XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "ci")


@pytest.fixture(scope="module")
def member(service, org):
    return add_member(service, org.org_id, "project_manager")


def xlsx(rows, header=("Code", "Name", "Parent code", "Active")) -> bytes:
    book = Workbook()
    sheet = book.active
    sheet.append(list(header))
    for row in rows:
        sheet.append(list(row))
    out = io.BytesIO()
    book.save(out)
    return out.getvalue()


def send(client, path, data: bytes, filename="codes.xlsx", mime=XLSX):
    return api.post(path, headers=headers(client), files={"file": (filename, data, mime)})


def codes(client) -> dict[str, dict]:
    return {c["code"]: c for c in api.get("/cost-codes", headers=headers(client)).json()}


def tag() -> str:
    return "T" + uuid.uuid4().hex[:4].upper()


def test_preview_changes_nothing(org):
    t = tag()
    preview = send(org.client, "/cost-codes/import/preview", xlsx([(t, "New code", None, None)]))
    assert preview.status_code == 200, preview.text
    body = preview.json()
    assert (body["added"], body["updated"], body["errors"]) == (1, 0, 0)
    assert body["rows"] == [{"row_number": 2, "code": t, "name": "New code", "action": "add", "error": None}]
    assert t not in codes(org.client)


def test_import_adds_and_updates_by_code(org):
    t = tag()
    result = send(org.client, "/cost-codes/import", xlsx([(t, "Parent", None, "yes"),
                                                         (f"{t}.1", "Child", t, None),
                                                         ("05", "Vertical works", None, None)]))
    assert result.status_code == 200, result.text
    assert (result.json()["added"], result.json()["updated"]) == (2, 1)
    listed = codes(org.client)
    assert listed[f"{t}.1"]["parent_id"] == listed[t]["id"]
    assert listed["05"]["name"] == "Vertical works"


def test_parent_defined_later_in_the_file(org):
    t = tag()
    result = send(org.client, "/cost-codes/import", xlsx([(f"{t}.1", "Child first", t, None),
                                                         (t, "Parent second", None, None)]))
    assert result.status_code == 200, result.text
    listed = codes(org.client)
    assert listed[f"{t}.1"]["parent_id"] == listed[t]["id"]


def test_codes_are_trimmed_and_case_insensitive(org):
    result = send(org.client, "/cost-codes/import", xlsx([(" 06 ", "Utilities and services", None, None)]))
    assert result.status_code == 200 and result.json()["updated"] == 1
    assert codes(org.client)["06"]["name"] == "Utilities and services"
    t = tag()
    dup = send(org.client, "/cost-codes/import/preview", xlsx([(f"{t}a", "One", None, None),
                                                               (f"{t}A", "Two", None, None)]))
    errors = [r["error"] for r in dup.json()["rows"]]
    assert errors == ["This code appears more than once in the file"] * 2


def test_errors_apply_nothing(org):
    t = tag()
    result = send(org.client, "/cost-codes/import", xlsx([(t, "Fine", None, None),
                                                         (f"{t}.1", None, t, None),
                                                         (f"{t}.2", "Orphan", "NOPE-404", None)]))
    assert result.status_code == 422, result.text
    rows = result.json()["detail"]["rows"]
    assert [r["action"] for r in rows] == ["add", "error", "error"]
    assert rows[1]["error"] == "Name is required" and rows[2]["error"] == "Parent code not found"
    assert t not in codes(org.client)


def test_numeric_cells_read_as_text(org):
    result = send(org.client, "/cost-codes/import/preview", xlsx([(91, "Int cell", None, None),
                                                                 (92.0, "Float cell", None, None)]))
    assert [r["code"] for r in result.json()["rows"]] == ["91", "92"]


def test_csv_with_bom(org):
    t = tag()
    data = f"Code,Name,Parent code\n{t},From CSV,\n".encode("utf-8-sig")
    result = send(org.client, "/cost-codes/import", data, "codes.csv", "text/csv")
    assert result.status_code == 200, result.text
    assert codes(org.client)[t]["name"] == "From CSV"


def test_limits_and_columns(org):
    many = xlsx([(f"R{i}", f"Row {i}", None, None) for i in range(2001)])
    assert send(org.client, "/cost-codes/import/preview", many).status_code == 422
    missing = send(org.client, "/cost-codes/import/preview", xlsx([("X", None)], header=("Code", "Label")))
    assert missing.status_code == 422 and "Name" in missing.json()["detail"]
    assert send(org.client, "/cost-codes/import/preview", b"%PDF-1.4", "codes.pdf", "application/pdf").status_code == 422
    huge = b"Code,Name\n" + b"x" * (2 * 1024 * 1024 + 1)
    assert send(org.client, "/cost-codes/import/preview", huge, "codes.csv", "text/csv").status_code == 422


def test_export_and_template_round_trip(org):
    for path in ("/cost-codes/export", "/cost-codes/import/template"):
        file = api.get(path, headers=headers(org.client))
        assert file.status_code == 200, file.text
        assert file.headers["content-type"].startswith(XLSX)
        assert "attachment" in file.headers["content-disposition"]
        preview = send(org.client, "/cost-codes/import/preview", file.content).json()
        assert preview["errors"] == 0 and preview["added"] == 0
        assert preview["updated"] == len(codes(org.client))


def test_template_columns_are_text(org):
    file = api.get("/cost-codes/import/template", headers=headers(org.client))
    sheet = load_workbook(io.BytesIO(file.content)).active
    assert [c.value for c in sheet[1]] == ["Code", "Name", "Parent code", "Active"]
    assert sheet["A2"].number_format == "@" and sheet["C2"].number_format == "@"
    assert sheet["A2"].value == "01"


def test_import_needs_permission(member):
    for path in ("/cost-codes/import/preview", "/cost-codes/import"):
        assert send(member.client, path, xlsx([("X", "X", None, None)])).status_code == 403
    for path in ("/cost-codes/export", "/cost-codes/import/template"):
        assert api.get(path, headers=headers(member.client)).status_code == 403
