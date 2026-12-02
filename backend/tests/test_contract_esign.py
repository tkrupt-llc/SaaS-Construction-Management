"""E-signature for contracts, with the test stand-in in place of DocuSign. The vendor's
primary contact signs first, then the company signer; when both have, the signed PDF
joins the contract's files and the contract is Signed."""
import pytest
from fastapi.testclient import TestClient

from test_bid_submissions import close, compare, open_bids, sent, submit  # noqa: F401
from test_bids import PDF, lines, mail, org, pm, token, vendor  # noqa: F401
from test_contracts import attach, awarded, committed, create, curl, detail, edit, sign, void
from test_roles_permissions import headers

from app.config import get_settings
from app.main import app

api = TestClient(app)


@pytest.fixture(autouse=True)
def stand_in(tmp_path, monkeypatch):
    monkeypatch.setattr(get_settings(), "esign_provider", "console")
    monkeypatch.setattr(get_settings(), "esign_out_dir", str(tmp_path))


def signer(org, client, **body):
    return api.post("/contract-signers", headers=headers(client),
                    json={"full_name": "Pat Owner", "email": "pat@example.com", "title": "President", **body})


def send(org, client, contract_id, **body):
    return api.post(curl(org, f"/{contract_id}/signature/send"), headers=headers(client), json=body)


def act(org, client, contract_id, event):
    return api.post(curl(org, f"/{contract_id}/signature/simulate"), headers=headers(client), json={"event": event})


def test_signing_a_contract(service, org, pm, lines, sent):
    big, small = lines
    pid, v = awarded(service, org, pm, lines, sent)
    c = create(org, pm.client, pid).json()
    assert c["signature"] is None

    assert signer(org, pm.client).status_code == 403                               # Settings: Manage organization
    made = signer(org, org.client)
    assert made.status_code == 201, made.text
    pat = made.json()[0]
    assert (pat["full_name"], pat["email"], pat["is_active"]) == ("Pat Owner", "pat@example.com", True)
    assert signer(org, org.client, email="PAT@example.com").status_code == 409
    assert [s["full_name"] for s in api.get("/contract-signers", headers=headers(pm.client)).json()] == ["Pat Owner"]

    starter = api.post("/contract-templates/starters/subcontract", headers=headers(org.client)).json()
    assert send(org, pm.client, c["id"], signer_id=pat["id"]).status_code == 422          # what to send
    out = send(org, pm.client, c["id"], signer_id=pat["id"], template_id=starter["id"])
    assert out.status_code == 200, out.text
    s = out.json()["signature"]
    assert (s["status"], s["provider"], s["signer_email"], s["vendor_email"]) == \
        ("sent", "console", "pat@example.com", v["contacts"][0]["email"])
    assert (s["reminder_days"], s["expire_days"]) == (3, 120)                                 # the company defaults
    assert s["document_name"].endswith("Starter subcontract.docx")

    # Locked while it is out.
    assert edit(org, pm.client, c["id"], retention_rate=5).status_code == 409
    assert attach(org, pm.client, c["id"]).status_code == 409
    assert sign(org, pm.client, c["id"]).status_code == 409
    assert void(org, pm.client, c["id"]).status_code == 409
    assert send(org, pm.client, c["id"], signer_id=pat["id"], template_id=starter["id"]).status_code == 409

    # Cancelled: a draft again.
    cancel = api.post(curl(org, f"/{c['id']}/signature/cancel"), headers=headers(pm.client), json={"reason": " "})
    assert cancel.status_code == 422
    cancel = api.post(curl(org, f"/{c['id']}/signature/cancel"), headers=headers(pm.client), json={"reason": "Wrong dates"})
    assert cancel.status_code == 200 and cancel.json()["signature"]["status"] == "voided"
    assert edit(org, pm.client, c["id"], start_date="2026-12-01").status_code == 200

    # Declined by the vendor: a draft again too.
    assert attach(org, pm.client, c["id"], name="final.pdf").status_code == 201
    final = detail(org, pm.client, c["id"])["files"][0]
    assert send(org, pm.client, c["id"], signer_id=pat["id"], file_id=final["id"]).status_code == 200
    declined = act(org, pm.client, c["id"], "declined")
    assert declined.status_code == 200 and declined.json()["signature"]["status"] == "declined"
    assert declined.json()["status"] == "draft"

    # Signed by both: the contract is Signed and committed.
    assert send(org, pm.client, c["id"], signer_id=pat["id"], file_id=final["id"]).status_code == 200
    assert act(org, pm.client, c["id"], "completed").status_code == 409                   # the vendor signs first
    vendor_done = act(org, pm.client, c["id"], "vendor_signed").json()
    assert vendor_done["signature"]["status"] == "signed" and vendor_done["signature"]["vendor_signed_at"]
    assert vendor_done["status"] == "draft" and committed(org, pm.client) == {big["id"]: 0, small["id"]: 0}
    refreshed = api.post(curl(org, f"/{c['id']}/signature/refresh"), headers=headers(pm.client))
    assert refreshed.status_code == 200 and refreshed.json()["signature"]["status"] == "signed"

    done = act(org, pm.client, c["id"], "completed").json()
    assert done["status"] == "executed" and done["signed_at"] and done["signature"]["status"] == "completed"
    assert [f["file_name"] for f in done["files"]] == ["final.pdf", "Signed contract.pdf"]
    assert committed(org, pm.client) == {big["id"]: 900, small["id"]: 600}
    link = api.get(curl(org, f"/{c['id']}/files/{done['files'][1]['id']}/link"), headers=headers(pm.client))
    assert link.status_code == 200
    assert api.post(curl(org, f"/{c['id']}/signature/refresh"), headers=headers(pm.client)).status_code == 409
    actions = [x["action"] for x in service.table("audit_log").select("action").eq("entity_id", c["id"])
               .order("created_at").execute().data]
    assert {"contract.sent_for_signature", "contract.signature_cancelled", "contract.signature_declined",
            "contract.signed"} <= set(actions)
    listed = api.get(curl(org), headers=headers(pm.client)).json()
    assert listed[0]["signature_status"] == "completed"


def test_a_docusign_envelope_carries_the_reminders():
    """What would go to DocuSign: signing order, anchors, reminders and expiry. Nothing is sent."""
    from app.esign import DocuSignProvider, SignRequest, Signer

    sent_body = {}

    class Reply:
        def json(self):
            return {"envelopeId": "env-1"}

    provider = DocuSignProvider.__new__(DocuSignProvider)
    provider._call = lambda method, path, **kw: (sent_body.update(kw["json"]), Reply())[1]
    envelope = provider.send(SignRequest(b"%PDF-1.4", "CON-0001 Standard.docx", "Please sign", "Hello",
                                         [Signer("Ann", "ann@example.com", "/vendor_sig/"),
                                          Signer("Pat", "pat@example.com", "/owner_sig/")],
                                         reminder_days=3, expire_days=120))
    assert envelope == "env-1"
    signers = sent_body["recipients"]["signers"]
    assert [(s["email"], s["routingOrder"], s["tabs"]["signHereTabs"][0]["anchorString"]) for s in signers] == [
        ("ann@example.com", "1", "/vendor_sig/"), ("pat@example.com", "2", "/owner_sig/")]
    assert sent_body["documents"][0]["fileExtension"] == "docx"
    note = sent_body["notification"]
    assert note["useAccountDefaults"] == "false"
    assert note["reminders"] == {"reminderEnabled": "true", "reminderDelay": "3", "reminderFrequency": "3"}
    assert note["expirations"]["expireAfter"] == "120"
