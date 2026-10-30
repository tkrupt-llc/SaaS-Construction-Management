"""Where emails go. The worker only knows the Provider interface; the provider
in use comes from EMAIL_PROVIDER: console (default; prints and saves each email
as a file), smtp (any mail server, e.g. Mailpit for a local inbox). SES is added
with the sender domains (Task 4.5b)."""
import re
import smtplib
import uuid
from dataclasses import dataclass
from datetime import datetime, timezone
from email.message import EmailMessage as MimeMessage
from email.utils import formataddr
from pathlib import Path
from typing import Protocol

from ..config import get_settings


@dataclass(frozen=True)
class EmailMessage:
    to: str
    subject: str
    text: str
    html: str
    from_name: str
    reference: str  # the email_log id, for tracing a message back to its row


class Provider(Protocol):
    def send(self, message: EmailMessage) -> str:
        """Send it and return the provider's message id; raise on failure."""


def _mime(message: EmailMessage, from_address: str) -> MimeMessage:
    mime = MimeMessage()
    mime["From"] = formataddr((message.from_name, from_address))
    mime["To"] = message.to
    mime["Subject"] = message.subject
    mime["X-Email-Log-Id"] = message.reference
    mime.set_content(message.text)
    mime.add_alternative(message.html, subtype="html")
    return mime


class ConsoleProvider:
    """Sends nothing: logs the email and saves it as an .eml file that any mail
    program (or a browser) opens. For development before a mail server exists."""

    def __init__(self, folder: Path | str):
        self.folder = Path(folder)

    def send(self, message: EmailMessage) -> str:
        self.folder.mkdir(parents=True, exist_ok=True)
        stamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
        safe_to = re.sub(r"[^A-Za-z0-9@._-]", "_", message.to)
        path = self.folder / f"{stamp}-{safe_to}-{message.reference[:8]}.eml"
        path.write_text(_mime(message, get_settings().email_from_address).as_string(), encoding="utf-8")
        print(f"[email] to {message.to}: {message.subject} ({path})")
        return f"console-{uuid.uuid4()}"


class SmtpProvider:
    def send(self, message: EmailMessage) -> str:
        settings = get_settings()
        mime = _mime(message, settings.email_from_address)
        message_id = f"<{uuid.uuid4()}@{settings.email_from_address.split('@')[-1]}>"
        mime["Message-ID"] = message_id
        with smtplib.SMTP(settings.smtp_host, settings.smtp_port, timeout=30) as server:
            if settings.smtp_tls:
                server.starttls()
            if settings.smtp_user:
                server.login(settings.smtp_user, settings.smtp_password)
            server.send_message(mime)
        return message_id


def get_provider() -> Provider:
    settings = get_settings()
    if settings.email_provider == "smtp":
        return SmtpProvider()
    return ConsoleProvider(settings.email_out_dir)
