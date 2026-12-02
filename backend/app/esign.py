"""E-signature for contracts. The app only knows the Provider interface; the provider
for new envelopes comes from ESIGN_PROVIDER, and each envelope remembers its own.

- console: a stand-in for development before a DocuSign account exists. Envelopes are
  kept under esign_out_dir, and signing is done with test buttons in the app.
- docusign: the platform DocuSign account (Phase Decisions: one platform account at
  launch), using the JWT grant. Signatures go where the document has /vendor_sig/ and
  /owner_sig/; a document without them lets each signer place their own.

Envelopes are followed by polling (sync_active, run by the worker, and a Refresh button),
so nothing has to reach this server from DocuSign."""
import base64
import json
import logging
import time
import uuid
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Protocol

import httpx

from .config import get_settings
from .db import get_service_client

log = logging.getLogger(__name__)
BUCKET = "contract-files"
ACTIVE = ("sent", "delivered", "signed")


@dataclass(frozen=True)
class Signer:
    name: str
    email: str
    anchor: str  # the text in the document where the signature goes


@dataclass(frozen=True)
class SignRequest:
    document: bytes
    file_name: str  # with its extension: .pdf or .docx
    subject: str
    message: str
    signers: list[Signer]  # in signing order
    reminder_days: int = 3   # days between reminders to whoever has not signed; 0 = none
    expire_days: int = 120   # an unsigned envelope expires after this


@dataclass(frozen=True)
class EnvelopeStatus:
    status: str  # sent, delivered, signed (the first signer has signed), completed, declined, voided
    vendor_signed_at: datetime | None = None
    completed_at: datetime | None = None


class Provider(Protocol):
    name: str

    def send(self, request: SignRequest) -> str: ...
    def status(self, envelope_id: str) -> EnvelopeStatus: ...
    def void(self, envelope_id: str, reason: str) -> None: ...
    def download(self, envelope_id: str) -> bytes: ...


def _now() -> datetime:
    return datetime.now(timezone.utc)


def _when(value: str | None) -> datetime | None:
    return datetime.fromisoformat(value.replace("Z", "+00:00")) if value else None


def _pdf(lines: list[str]) -> bytes:
    """A small one-page PDF, for the stand-in's signed copy."""
    text = "BT /F1 12 Tf 72 740 Td 16 TL " + " ".join(
        "(" + line.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)") + ") Tj T*" for line in lines) + " ET"
    objects = ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
               "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
               f"<< /Length {len(text)} >>\nstream\n{text}\nendstream",
               "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
    out, offsets = b"%PDF-1.4\n", []
    for number, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += f"{number} 0 obj\n{body}\nendobj\n".encode("latin-1")
    xref = len(out)
    out += f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n".encode()
    out += b"".join(f"{o:010d} 00000 n \n".encode() for o in offsets)
    out += f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode()
    return out


class ConsoleProvider:
    """Sends nothing. Keeps each envelope as a folder; simulate() plays the signers."""
    name = "console"

    def __init__(self, folder: Path | str):
        self.folder = Path(folder)

    def _state_path(self, envelope_id: str) -> Path:
        return self.folder / envelope_id / "state.json"

    def _state(self, envelope_id: str) -> dict:
        path = self._state_path(envelope_id)
        if not path.exists():
            raise LookupError(f"No stand-in envelope {envelope_id}")
        return json.loads(path.read_text(encoding="utf-8"))

    def _save(self, envelope_id: str, state: dict) -> None:
        self._state_path(envelope_id).write_text(json.dumps(state, indent=2), encoding="utf-8")

    def send(self, request: SignRequest) -> str:
        envelope_id = f"test-{uuid.uuid4()}"
        folder = self.folder / envelope_id
        folder.mkdir(parents=True, exist_ok=True)
        (folder / request.file_name).write_bytes(request.document)
        self._save(envelope_id, {"status": "sent", "subject": request.subject, "file_name": request.file_name,
                                 "reminder_days": request.reminder_days, "expire_days": request.expire_days,
                                 "signers": [s.__dict__ for s in request.signers], "events": []})
        print(f"[esign] {envelope_id}: {request.subject} to " + ", then ".join(s.email for s in request.signers))
        return envelope_id

    def status(self, envelope_id: str) -> EnvelopeStatus:
        state = self._state(envelope_id)
        return EnvelopeStatus(state["status"], _when(state.get("vendor_signed_at")), _when(state.get("completed_at")))

    def void(self, envelope_id: str, reason: str) -> None:
        state = self._state(envelope_id)
        state["status"], state["void_reason"] = "voided", reason
        self._save(envelope_id, state)

    def download(self, envelope_id: str) -> bytes:
        state = self._state(envelope_id)
        signed = [f"{s['name']} <{s['email']}>" for s in state["signers"]]
        return _pdf([state["subject"], "", "Signed copy from the test stand-in, not a real signature.",
                     f"Document: {state['file_name']}", *[f"Signed by {who}" for who in signed],
                     f"Completed {state.get('completed_at', '')}"])

    def simulate(self, envelope_id: str, event: str) -> None:
        """vendor_signed, completed (the company signer too) or declined."""
        state = self._state(envelope_id)
        if state["status"] not in ACTIVE:
            raise ValueError("The envelope is no longer out")
        now = _now().isoformat()
        if event == "vendor_signed":
            state["status"], state["vendor_signed_at"] = "signed", now
        elif event == "completed":
            if state["status"] != "signed":
                raise ValueError("The vendor signs first")
            state["status"], state["completed_at"] = "completed", now
        elif event == "declined":
            state["status"] = "declined"
        else:
            raise ValueError(f"Unknown event {event}")
        state["events"].append({"event": event, "at": now})
        self._save(envelope_id, state)


class DocuSignProvider:
    """The platform DocuSign account, through the eSignature REST API v2.1 and the JWT grant."""
    name = "docusign"

    def __init__(self):
        s = get_settings()
        missing = [k for k, v in {"DOCUSIGN_INTEGRATION_KEY": s.docusign_integration_key,
                                  "DOCUSIGN_USER_ID": s.docusign_user_id, "DOCUSIGN_ACCOUNT_ID": s.docusign_account_id,
                                  "DOCUSIGN_PRIVATE_KEY_PATH": s.docusign_private_key_path}.items() if not v]
        if missing:
            raise RuntimeError("DocuSign is not set up: " + ", ".join(missing))
        self.settings = s
        self.base = f"{s.docusign_base_path.rstrip('/')}/v2.1/accounts/{s.docusign_account_id}"
        self._token: tuple[str, float] | None = None

    def _assertion(self) -> str:
        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import padding

        def b64(data: bytes) -> str:
            return base64.urlsafe_b64encode(data).rstrip(b"=").decode()

        now = int(time.time())
        header = b64(json.dumps({"alg": "RS256", "typ": "JWT"}).encode())
        body = b64(json.dumps({"iss": self.settings.docusign_integration_key, "sub": self.settings.docusign_user_id,
                               "aud": self.settings.docusign_auth_server, "iat": now, "exp": now + 3600,
                               "scope": "signature impersonation"}).encode())
        key = serialization.load_pem_private_key(Path(self.settings.docusign_private_key_path).read_bytes(), password=None)
        signature = key.sign(f"{header}.{body}".encode(), padding.PKCS1v15(), hashes.SHA256())
        return f"{header}.{body}.{b64(signature)}"

    def _headers(self) -> dict:
        if not self._token or self._token[1] < time.time() + 60:
            response = httpx.post(f"https://{self.settings.docusign_auth_server}/oauth/token", timeout=30, data={
                "grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer", "assertion": self._assertion()})
            if response.status_code != 200:
                # consent_required: open the consent link once for the integration key's user.
                raise RuntimeError(f"DocuSign sign-in failed: {response.text[:300]}")
            data = response.json()
            self._token = (data["access_token"], time.time() + int(data.get("expires_in", 3600)))
        return {"Authorization": f"Bearer {self._token[0]}"}

    def _call(self, method: str, path: str, **kwargs) -> httpx.Response:
        response = httpx.request(method, f"{self.base}{path}", headers=self._headers(), timeout=60, **kwargs)
        if response.status_code >= 400:
            raise RuntimeError(f"DocuSign {method} {path} failed ({response.status_code}): {response.text[:300]}")
        return response

    def send(self, request: SignRequest) -> str:
        name, _, extension = request.file_name.rpartition(".")
        signers = [{
            "email": s.email, "name": s.name, "recipientId": str(i), "routingOrder": str(i),
            "tabs": {"signHereTabs": [{"anchorString": s.anchor, "anchorUnits": "pixels", "anchorXOffset": "0",
                                       "anchorYOffset": "0", "anchorIgnoreIfNotPresent": "true"}],
                     "dateSignedTabs": [{"anchorString": s.anchor, "anchorUnits": "pixels", "anchorXOffset": "180",
                                         "anchorYOffset": "0", "anchorIgnoreIfNotPresent": "true"}]},
        } for i, s in enumerate(request.signers, 1)]
        envelope = {
            "emailSubject": request.subject[:100], "emailBlurb": request.message[:10000], "status": "sent",
            "documents": [{"documentBase64": base64.b64encode(request.document).decode(), "name": name or request.file_name,
                           "fileExtension": extension or "pdf", "documentId": "1"}],
            "recipients": {"signers": signers},
            # DocuSign's own reminders and expiry, not the account's defaults.
            "notification": {
                "useAccountDefaults": "false",
                "reminders": {"reminderEnabled": "true" if request.reminder_days else "false",
                              "reminderDelay": str(request.reminder_days or 1),
                              "reminderFrequency": str(request.reminder_days or 1)},
                "expirations": {"expireEnabled": "true", "expireAfter": str(request.expire_days),
                                "expireWarn": str(min(3, max(request.expire_days - 1, 0)))},
            },
        }
        return self._call("POST", "/envelopes", json=envelope).json()["envelopeId"]

    def status(self, envelope_id: str) -> EnvelopeStatus:
        data = self._call("GET", f"/envelopes/{envelope_id}", params={"include": "recipients"}).json()
        signers = sorted(data.get("recipients", {}).get("signers", []), key=lambda s: int(s.get("routingOrder", 0)))
        first = signers[0] if signers else {}
        vendor_signed = _when(first.get("signedDateTime")) if first.get("status") == "completed" else None
        status = data["status"]
        if status in ("sent", "delivered") and vendor_signed:
            status = "signed"
        if status not in ("sent", "delivered", "signed", "completed", "declined", "voided"):
            status = "sent"  # created or correcting: still out
        return EnvelopeStatus(status, vendor_signed, _when(data.get("completedDateTime")))

    def void(self, envelope_id: str, reason: str) -> None:
        self._call("PUT", f"/envelopes/{envelope_id}", json={"status": "voided", "voidedReason": reason[:200]})

    def download(self, envelope_id: str) -> bytes:
        return self._call("GET", f"/envelopes/{envelope_id}/documents/combined").content


def get_provider(name: str | None = None) -> Provider:
    name = name or get_settings().esign_provider
    if name == "docusign":
        return DocuSignProvider()
    return ConsoleProvider(get_settings().esign_out_dir)


def sync(envelope_id: str, provider_name: str, organization_id: str, contract_id: str) -> str:
    """Brings one envelope up to date; when both have signed, stores the signed PDF and
    the contract becomes Signed. Returns the status."""
    db = get_service_client()
    status = get_provider(provider_name).status(envelope_id)
    if status.status == "completed":
        pdf = get_provider(provider_name).download(envelope_id)
        path = f"{organization_id}/{contract_id}/{uuid.uuid4()}.pdf"
        db.storage.from_(BUCKET).upload(path, pdf, {"content-type": "application/pdf"})
        done = db.rpc("fn_esign_complete", {"p_envelope_id": envelope_id, "p_file_name": "Signed contract.pdf",
                                            "p_file_path": path, "p_file_size": len(pdf),
                                            "p_completed_at": (status.completed_at or _now()).isoformat()}).execute().data
        if not done:
            db.storage.from_(BUCKET).remove([path])
    else:
        db.rpc("fn_esign_update", {"p_envelope_id": envelope_id, "p_status": status.status,
                                   "p_vendor_signed_at": status.vendor_signed_at.isoformat() if status.vendor_signed_at else None,
                                   "p_payload": None}).execute()
    return status.status


def sync_active(organization_id: str | None = None) -> int:
    """Follows every envelope still out. One failing never stops the rest."""
    rows = get_service_client().rpc("fn_esign_active", {"p_organization_id": organization_id}).execute().data
    for row in rows:
        try:
            sync(row["envelope_id"], row["provider"], row["organization_id"], row["contract_id"])
        except Exception:
            log.exception("Could not follow envelope %s", row["envelope_id"])
    return len(rows)
