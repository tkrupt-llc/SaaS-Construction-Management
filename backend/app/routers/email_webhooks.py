"""Amazon SES delivery, bounce and complaint events, forwarded by Amazon SNS. The
route is public, so only messages signed by SNS for the configured topic count."""
import json
import logging

from fastapi import APIRouter, HTTPException, Request, Response
from starlette.concurrency import run_in_threadpool

from ..config import get_settings
from ..db import get_service_client
from ..email.sns import InvalidSnsMessage, verify_message

router = APIRouter(prefix="/webhooks", tags=["email webhooks"])
log = logging.getLogger(__name__)

MAX_BODY = 256 * 1024
# The email_log status an event moves a sent email to, and the statuses it may move from.
EVENTS = {
    "Delivery": ("delivered", ("sent",)),
    "Bounce": ("bounced", ("sent", "delivered")),
    "Complaint": ("complained", ("sent", "delivered")),
}


def _confirm_subscription(region: str, topic_arn: str, token: str) -> None:
    import boto3  # only when SES events are set up; the app runs without boto3 otherwise
    boto3.client("sns", region_name=region).confirm_subscription(
        TopicArn=topic_arn, Token=token, AuthenticateOnUnsubscribe="true")


@router.post("/ses/events", status_code=204)
async def ses_events(request: Request):
    settings = get_settings()
    if not settings.ses_sns_topic_arn:
        raise HTTPException(503, "SES events are not configured")
    body = await request.body()
    if len(body) > MAX_BODY:
        raise HTTPException(413, "SNS message is too large")
    try:
        envelope = json.loads(body)
    except ValueError as exc:
        raise HTTPException(400, "Invalid SNS request body") from exc
    if not isinstance(envelope, dict):
        raise HTTPException(400, "Invalid SNS request body")
    try:
        # Fetching Amazon's signing certificate blocks, so it runs off the event loop.
        await run_in_threadpool(verify_message, envelope, settings.ses_sns_topic_arn)
    except InvalidSnsMessage as exc:
        raise HTTPException(403, str(exc)) from exc

    if envelope["Type"] == "SubscriptionConfirmation":
        try:
            await run_in_threadpool(_confirm_subscription, settings.ses_region, settings.ses_sns_topic_arn,
                                    envelope["Token"])
        except Exception as exc:
            log.exception("Could not confirm the SES SNS subscription")
            raise HTTPException(502, "Could not confirm the SNS subscription") from exc
        return Response(status_code=204)
    if envelope["Type"] != "Notification":
        return Response(status_code=204)

    try:
        event = json.loads(envelope["Message"])
        kind = event.get("eventType") or event.get("notificationType")
        message_id = event.get("mail", {}).get("messageId")
    except (TypeError, ValueError, AttributeError) as exc:
        raise HTTPException(400, "Invalid SES event") from exc
    if kind in EVENTS and isinstance(message_id, str) and message_id:
        status, from_statuses = EVENTS[kind]
        (get_service_client().table("email_log").update({"status": status})
         .eq("provider_message_id", message_id).in_("status", list(from_statuses)).execute())
    return Response(status_code=204)
