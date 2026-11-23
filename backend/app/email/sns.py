"""Signature verification for Amazon SNS HTTP(S) notifications."""
import base64
import binascii
import re
from urllib.error import URLError
from urllib.request import urlopen

from cryptography import x509
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import padding, rsa


_FIELDS = {
    "Notification": ("Message", "MessageId", "Subject", "Timestamp", "TopicArn", "Type"),
    "SubscriptionConfirmation": ("Message", "MessageId", "SubscribeURL", "Timestamp", "Token", "TopicArn", "Type"),
    "UnsubscribeConfirmation": ("Message", "MessageId", "SubscribeURL", "Timestamp", "Token", "TopicArn", "Type"),
}
_CERT_HOST = re.compile(r"^sns\.[a-z0-9-]+\.amazonaws\.com(?:\.cn)?$")
_CERT_PATH = re.compile(r"^/SimpleNotificationService-[A-Za-z0-9-]+\.pem$")


class InvalidSnsMessage(ValueError):
    pass


def _certificate(url: str) -> x509.Certificate:
    from urllib.parse import urlparse

    parsed = urlparse(url)
    if (parsed.scheme != "https" or not parsed.hostname or parsed.port is not None or parsed.username is not None
            or parsed.password is not None or parsed.query or parsed.fragment
            or not _CERT_HOST.fullmatch(parsed.hostname) or not _CERT_PATH.fullmatch(parsed.path)):
        raise InvalidSnsMessage("Untrusted SNS signing certificate URL")
    try:
        # HTTPS validates the Amazon SNS endpoint certificate before accepting its signing key.
        with urlopen(url, timeout=5) as response:
            final_url = urlparse(response.geturl())
            if final_url.scheme != "https" or final_url.hostname != parsed.hostname or final_url.path != parsed.path:
                raise InvalidSnsMessage("SNS certificate URL redirected outside its trusted endpoint")
            pem = response.read(128 * 1024 + 1)
        if len(pem) > 128 * 1024:
            raise InvalidSnsMessage("SNS certificate is too large")
        return x509.load_pem_x509_certificate(pem)
    except (URLError, TimeoutError, ValueError) as exc:
        raise InvalidSnsMessage("Could not retrieve the SNS signing certificate") from exc


def verify_message(message: dict, expected_topic_arn: str) -> None:
    kind = message.get("Type")
    if kind not in _FIELDS:
        raise InvalidSnsMessage("Unsupported SNS message type")
    if not expected_topic_arn or message.get("TopicArn") != expected_topic_arn:
        raise InvalidSnsMessage("Unexpected SNS topic")
    version = message.get("SignatureVersion")
    algorithm = hashes.SHA1() if version == "1" else hashes.SHA256() if version == "2" else None
    if algorithm is None:
        raise InvalidSnsMessage("Unsupported SNS signature version")
    try:
        signature = base64.b64decode(message["Signature"], validate=True)
    except (KeyError, binascii.Error) as exc:
        raise InvalidSnsMessage("Invalid SNS signature encoding") from exc

    fields = []
    for key in _FIELDS[kind]:
        if key == "Subject" and key not in message:
            continue
        if key not in message:
            raise InvalidSnsMessage("SNS message is missing a signed field")
        fields.extend((key, str(message[key])))
    string_to_sign = "\n".join(fields) + "\n"
    public_key = _certificate(str(message.get("SigningCertURL", ""))).public_key()
    if not isinstance(public_key, rsa.RSAPublicKey):
        raise InvalidSnsMessage("SNS signing certificate is not an RSA certificate")
    try:
        public_key.verify(signature, string_to_sign.encode("utf-8"), padding.PKCS1v15(), algorithm)
    except InvalidSignature as exc:
        raise InvalidSnsMessage("SNS signature verification failed") from exc
