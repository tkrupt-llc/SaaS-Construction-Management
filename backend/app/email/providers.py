"""Where emails go. The worker only knows the Provider interface; the provider
in use comes from EMAIL_PROVIDER: console (default; prints and saves each email
as a file), smtp (any mail server, e.g. Mailpit for a local inbox), ses (Amazon
SES). Every provider sends from the platform address, EMAIL_FROM_ADDRESS; a
company sets only the display name and a reply-to address."""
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
    reply_to: str | None = None


class Provider(Protocol):
    def send(self, message: EmailMessage) -> str:
        """Send it and return the provider's message id; raise on failure."""


def _mime(message: EmailMessage, from_address: str) -> MimeMessage:
    mime = MimeMessage()
    mime["From"] = formataddr((message.from_name, from_address))
    mime["To"] = message.to
    mime["Subject"] = message.subject
    mime["X-Email-Log-Id"] = message.reference
    if message.reply_to:
        mime["Reply-To"] = message.reply_to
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
        # The .eml wraps long lines, which breaks links copied from it; the .txt keeps them whole.
        path.with_suffix(".txt").write_text(f"To: {message.to}\nSubject: {message.subject}\n\n{message.text}\n", encoding="utf-8")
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


class SesProvider:
    """Amazon SES v2, sending from the platform address. Credentials use the standard
    AWS SDK chain. boto3 is imported here so the app runs without it otherwise."""

    def __init__(self):
        import boto3
        settings = get_settings()
        self.client = boto3.client("sesv2", region_name=settings.ses_region)
        self.configuration_set = settings.ses_configuration_set

    def send(self, message: EmailMessage) -> str:
        settings = get_settings()
        request = {
            "FromEmailAddress": formataddr((message.from_name, settings.email_from_address)),
            "Destination": {"ToAddresses": [message.to]},
            "Content": {"Simple": {"Subject": {"Data": message.subject, "Charset": "UTF-8"},
                                    "Body": {"Text": {"Data": message.text, "Charset": "UTF-8"},
                                             "Html": {"Data": message.html, "Charset": "UTF-8"}}}},
            "EmailTags": [{"Name": "email-log-id", "Value": message.reference}],
        }
        if message.reply_to:
            request["ReplyToAddresses"] = [message.reply_to]
        if self.configuration_set:
            request["ConfigurationSetName"] = self.configuration_set
        return self.client.send_email(**request)["MessageId"]


def get_provider() -> Provider:
    settings = get_settings()
    if settings.email_provider == "ses":
        return SesProvider()
    if settings.email_provider == "smtp":
        return SmtpProvider()
    return ConsoleProvider(settings.email_out_dir)
