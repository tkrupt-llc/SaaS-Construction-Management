"""Task 8.10, option A: the company's contract documents, kept as files by contract type."""
import io

from docx import Document
import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)
DOCX = b"PK\x03\x04 word document"
PDF = b"%PDF-1.4 subcontract"


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "ct")


def upload(client, name="Standard subcontract", kind="subcontract", data=DOCX, file_name="subcontract.docx"):
    return api.post("/contract-templates", headers=headers(client), data={"name": name, "contract_type": kind},
                    files={"file": (file_name, data, "application/octet-stream")})


def listing(client):
    found = api.get("/contract-templates", headers=headers(client))
    assert found.status_code == 200, found.text
    return found.json()


def test_templates_by_contract_type(service, org):
    made = upload(org.client)
    assert made.status_code == 201, made.text
    po = upload(org.client, name="Purchase order", kind="purchase_order", data=PDF, file_name="po.pdf")
    assert po.status_code == 201, po.text
    rows = listing(org.client)
    assert [(t["contract_type"], t["name"], t["file_name"]) for t in rows] == [
        ("purchase_order", "Purchase order", "po.pdf"), ("subcontract", "Standard subcontract", "subcontract.docx")]

    assert upload(org.client, name=" standard SUBCONTRACT ").status_code == 409             # one name per type
    assert upload(org.client, name="Picture", data=b"\x89PNG\r\n\x1a\n", file_name="a.png").status_code == 422
    assert upload(org.client, name="Zip", file_name="a.zip").status_code == 422            # a .docx or a PDF only
    assert upload(org.client, name=" ").status_code == 422
    assert upload(org.client, name="Odd", kind="lease").status_code == 422

    pm = add_member(service, org.org_id, "project_manager")                                 # no Manage templates
    assert upload(pm.client, name="Mine").status_code == 403
    assert [t["name"] for t in listing(pm.client)] == ["Purchase order", "Standard subcontract"]  # everyone reads
    template = next(t for t in rows if t["contract_type"] == "subcontract")
    link = api.get(f"/contract-templates/{template['id']}/link", headers=headers(pm.client))
    assert link.status_code == 200 and link.json()["url"]
    assert api.delete(f"/contract-templates/{template['id']}", headers=headers(pm.client)).status_code == 403

    assert api.delete(f"/contract-templates/{template['id']}", headers=headers(org.client)).status_code == 204
    assert [t["name"] for t in listing(org.client)] == ["Purchase order"]
    other = _make_tenant(service, "cu")
    assert listing(other.client) == []
    assert api.get(f"/contract-templates/{po.json()['id']}/link", headers=headers(other.client)).status_code == 404


def test_starter_templates(service):
    org = _make_tenant(service, "cs")
    assert listing(org.client) == []                                                      # nothing is loaded for you
    offered = api.get("/contract-templates/starters", headers=headers(org.client)).json()
    assert [s["contract_type"] for s in offered] == ["subcontract", "purchase_order"]
    blank = api.get("/contract-templates/starters/subcontract", headers=headers(org.client))
    assert blank.status_code == 200 and blank.content.startswith(b"PK")
    cells = [c.text for table in Document(io.BytesIO(blank.content)).tables for row in table.rows for c in row.cells]
    assert any("/vendor_sig/" in c for c in cells) and any("/owner_sig/" in c for c in cells)   # where DocuSign signs
    pm = add_member(service, org.org_id, "project_manager")
    assert api.post("/contract-templates/starters/subcontract", headers=headers(pm.client)).status_code == 403
    added = api.post("/contract-templates/starters/subcontract", headers=headers(org.client))
    assert added.status_code == 201, added.text
    assert (added.json()["name"], added.json()["contract_type"]) == ("Starter subcontract", "subcontract")
    assert api.post("/contract-templates/starters/subcontract", headers=headers(org.client)).status_code == 409
    assert api.get("/contract-templates/starters/lease", headers=headers(org.client)).status_code == 422
    assert [t["name"] for t in listing(org.client)] == ["Starter subcontract"]
