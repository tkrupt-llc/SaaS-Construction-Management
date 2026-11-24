"""Task 8.3, simplified: files on a vendor, for Manage vendors only."""
import uuid

import httpx
import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_roles_permissions import add_member, headers
from test_vendors import add

from app.main import app
from app.routers.vendor_documents import MAX_BYTES

api = TestClient(app)
PDF = b"%PDF-1.4 test file"


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "vc")


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "vd")


@pytest.fixture()
def vendor(org):
    return add(org.client).json()["id"]


def docs(vendor_id, rest=""):
    return f"/vendors/{vendor_id}/documents{rest}"


def upload(client, vendor_id, data=PDF, name="w9.pdf", kind="w9"):
    return api.post(docs(vendor_id), headers=headers(client), data={"document_type": kind},
                    files={"file": (name, data, "application/octet-stream")})


def test_upload_open_and_remove(service, org, vendor):
    made = upload(org.client, vendor)
    assert made.status_code == 201, made.text
    row = made.json()[0]
    assert row["file_name"] == "w9.pdf" and row["document_type"] == "w9" and row["file_size"] == len(PDF)
    assert "file_path" not in row
    link = api.get(docs(vendor, f"/{row['id']}/link"), headers=headers(org.client))
    assert link.status_code == 200, link.text
    opened = httpx.get(link.json()["url"])
    assert opened.content == PDF and "w9.pdf" in opened.headers["content-disposition"]

    path = service.table("vendor_documents").select("file_path").eq("id", row["id"]).execute().data[0]["file_path"]
    assert path.startswith(f"{org.org_id}/{vendor}/")
    assert api.delete(docs(vendor, f"/{row['id']}"), headers=headers(org.client)).status_code == 204
    assert api.get(docs(vendor), headers=headers(org.client)).json() == []
    with pytest.raises(Exception):
        service.storage.from_("vendor-documents").download(path)          # the file is gone too
    assert api.get(docs(vendor, f"/{row['id']}/link"), headers=headers(org.client)).status_code == 404


def test_only_real_pdfs_and_images(org, vendor):
    assert upload(org.client, vendor, b"\x89PNG\r\n\x1a\n...", "a.png", "license").status_code == 201
    assert upload(org.client, vendor, b"\xff\xd8\xff...", "a.jpg", "other").status_code == 201
    assert upload(org.client, vendor, b"<script>alert(1)</script>", "fake.pdf").status_code == 422
    assert upload(org.client, vendor, b"", "empty.pdf").status_code == 422
    assert upload(org.client, vendor, kind="contract").status_code == 422
    assert upload(org.client, vendor, PDF + b"0" * MAX_BYTES).status_code == 413
    odd = upload(org.client, vendor, name="a\\b.pdf").json()[0]["file_name"]
    assert "/" not in odd and "\\" not in odd
    assert len(api.get(docs(vendor), headers=headers(org.client)).json()) == 3


def test_only_manage_vendors_and_only_this_company(service, org, other, vendor):
    pm = add_member(service, org.org_id, "project_manager")
    row = upload(org.client, vendor).json()[0]
    for client, code in ((pm.client, 403), (other.client, 404)):
        assert api.get(docs(vendor), headers=headers(client)).status_code == code
        assert upload(client, vendor).status_code == code
        assert api.get(docs(vendor, f"/{row['id']}/link"), headers=headers(client)).status_code == code
        assert api.delete(docs(vendor, f"/{row['id']}"), headers=headers(client)).status_code == code
    # Nobody reaches the table or the file directly.
    path = service.table("vendor_documents").select("file_path").eq("id", row["id"]).execute().data[0]["file_path"]
    for client in (pm.client, other.client):
        assert client.table("vendor_documents").select("id").eq("id", row["id"]).execute().data == []
    for client in (org.client, pm.client, other.client):
        with pytest.raises(Exception):
            client.storage.from_("vendor-documents").download(path)
    # Another vendor's id, or one that does not exist.
    second = add(org.client).json()["id"]
    assert api.get(docs(second, f"/{row['id']}/link"), headers=headers(org.client)).status_code == 404
    assert api.delete(docs(second, f"/{row['id']}"), headers=headers(org.client)).status_code == 404
    assert upload(org.client, uuid.uuid4()).status_code == 404
