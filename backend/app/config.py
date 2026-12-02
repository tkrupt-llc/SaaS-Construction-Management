import os
from functools import lru_cache
from pathlib import Path

from dotenv import load_dotenv

load_dotenv(Path(__file__).resolve().parents[1] / ".env")


class Settings:
    supabase_url: str = os.environ["SUPABASE_URL"]
    supabase_anon_key: str = os.environ["SUPABASE_ANON_KEY"]
    supabase_service_role_key: str = os.environ["SUPABASE_SERVICE_ROLE_KEY"]
    # Where links in auth emails (sign-up confirmation) send the user back to.
    # Must be listed under Authentication > URL Configuration > Redirect URLs.
    frontend_url: str = os.environ.get("FRONTEND_URL", "http://localhost:5173")
    # Email (Task 4.5a). console: print and save each email under email_out_dir;
    # smtp: send through the SMTP_* server. The worker runs inside the API process.
    email_provider: str = os.environ.get("EMAIL_PROVIDER", "console")
    email_from_address: str = os.environ.get("EMAIL_FROM_ADDRESS", "no-reply@localhost")
    email_out_dir: str = os.environ.get("EMAIL_OUT_DIR", str(Path(__file__).resolve().parents[1] / ".mail"))
    email_worker: bool = os.environ.get("EMAIL_WORKER", "on") != "off"
    smtp_host: str = os.environ.get("SMTP_HOST", "localhost")
    smtp_port: int = int(os.environ.get("SMTP_PORT", "1025"))
    smtp_user: str = os.environ.get("SMTP_USER", "")
    smtp_password: str = os.environ.get("SMTP_PASSWORD", "")
    smtp_tls: bool = os.environ.get("SMTP_TLS", "off") == "on"
    # Amazon SES (EMAIL_PROVIDER=ses) sends from EMAIL_FROM_ADDRESS. The SNS topic is the
    # one SES publishes delivery, bounce and complaint events to.
    ses_region: str = os.environ.get("AWS_SES_REGION", os.environ.get("AWS_REGION", "us-east-1"))
    ses_configuration_set: str = os.environ.get("AWS_SES_CONFIGURATION_SET", "")
    ses_sns_topic_arn: str = os.environ.get("AWS_SES_SNS_TOPIC_ARN", "")
    # E-signature for contracts. console: a stand-in that keeps envelopes under esign_out_dir
    # and is signed with test buttons in the app; docusign: the platform DocuSign account
    # (JWT grant). Use account-d.docusign.com and demo.docusign.net while testing.
    esign_provider: str = os.environ.get("ESIGN_PROVIDER", "console")
    esign_out_dir: str = os.environ.get("ESIGN_OUT_DIR", str(Path(__file__).resolve().parents[1] / ".esign"))
    docusign_integration_key: str = os.environ.get("DOCUSIGN_INTEGRATION_KEY", "")
    docusign_user_id: str = os.environ.get("DOCUSIGN_USER_ID", "")
    docusign_account_id: str = os.environ.get("DOCUSIGN_ACCOUNT_ID", "")
    docusign_private_key_path: str = os.environ.get("DOCUSIGN_PRIVATE_KEY_PATH", "")
    docusign_auth_server: str = os.environ.get("DOCUSIGN_AUTH_SERVER", "account-d.docusign.com")
    docusign_base_path: str = os.environ.get("DOCUSIGN_BASE_PATH", "https://demo.docusign.net/restapi")


@lru_cache
def get_settings() -> Settings:
    return Settings()
