#!/usr/bin/env python3
"""Start a sample approval request in the dev database, to try the approval inbox
before the modules that start real requests (awards, change orders, invoices)
are built.

Usage:
  python scripts/sample_approval.py --email you@example.com
  python scripts/sample_approval.py --email you@example.com --process invoice --amount 12500

The request is submitted as the member with --email, in their active
organization, so it appears under "Submitted by me" for them and in the inbox of
whoever the process's first step names. With separation of duties on (the
default), the submitter cannot decide it: sign in as another member to approve.

Connection: backend/.env (the dev project). Run with the backend's virtualenv.
"""
import argparse
import sys
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))

from app.db import get_service_client  # noqa: E402

PROCESSES = ["go_no_go", "award", "change_order", "invoice", "retention_release"]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--email", required=True, help="the submitting member's email")
    parser.add_argument("--process", choices=PROCESSES, default="change_order")
    parser.add_argument("--amount", type=float, default=4800.0, help="ignored for go_no_go, which has no amount")
    parser.add_argument("--title", default="Sample request")
    args = parser.parse_args()

    db = get_service_client()
    users = db.table("users").select("id").eq("email", args.email.lower()).execute().data
    if not users:
        sys.exit(f"No user with the email {args.email}")
    user_id = users[0]["id"]
    # The organization they last chose, else their only one.
    context = (db.table("user_organization_context").select("active_organization_id")
               .eq("user_id", user_id).execute().data)
    organization_id = context[0]["active_organization_id"] if context else None
    if not organization_id:
        memberships = (db.table("memberships").select("organization_id")
                       .eq("user_id", user_id).eq("is_active", True).execute().data)
        if len(memberships) != 1:
            sys.exit("Choose an organization in the app first, then run this again")
        organization_id = memberships[0]["organization_id"]
    run = db.rpc("fn_start_approval", {
        "p_organization_id": organization_id, "p_process_key": args.process,
        "p_subject_id": str(uuid.uuid4()), "p_project_id": None, "p_title": args.title,
        "p_amount": None if args.process == "go_no_go" else args.amount, "p_actor": user_id,
    }).execute().data[0]
    print(f"Started {args.process} request {run['id']} ({run['status']})")


if __name__ == "__main__":
    main()
