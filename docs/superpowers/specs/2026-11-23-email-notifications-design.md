# Email sender, templates and notification preferences (Block B: Tasks 4.5b, 4.6)

Option A, agreed on 2026-11-23: every email comes from the platform address. A
company chooses the display name and a reply-to address; there are no custom
sending domains at launch.

## Goal

- recipients see the company's name and can reply to the company;
- a company admin can reword the built-in emails;
- each member chooses email and in-app delivery for each kind of notification;
- delivery, bounce and complaint events from Amazon SES update the email log.

## Sources and market check

- **Plan v1.8, Tasks 4.5b and 4.6:** sender domain and template editing; notification
  catalog and preferences, with bid and approval reminders going through the catalog.
- **Procore:** sends from its own domain (procoretech.com); replies route back to
  the sender. Buildertrend and JobTread: not found.
- **Amazon SES:** verifies a domain through DNS but does not stop two tenants on one
  platform using the same domain; the application must enforce that.

## Decisions

- **Sender:** the From address is always the platform's (`EMAIL_FROM_ADDRESS`). The
  display name is "<sender name> via <app>", defaulting to the company name. A
  reply-to address is optional. Custom domains wait for pilots (record in v1.9).
- **Templates:** an admin edits the subject and plain text of each built-in email.
  The HTML version is built from that text, with every value escaped. Placeholders
  must be from the template's list.
- **Preferences:** a catalog of notification kinds, each with email and in-app
  defaults; a member's choice overrides them. Approval emails and approval reminders
  follow them. Invitations go to people who are not members yet, so they always send.
- **SES:** the provider is for the platform address only. `boto3` loads only when
  SES is used, so the app runs without it.
- **SES events:** a public webhook accepts only messages signed by Amazon SNS for the
  configured topic. The certificate is fetched off the main thread.

## Data

Migration `20261133_email_notification_settings.sql`: `organization_email_settings`
(sender name, reply-to), `email_template_overrides` (subject, text),
`notification_catalog`, `notification_preferences`, `fn_notification_enabled`, and
new versions of `fn_queue_email`, `fn_enqueue_approval_reminders` (built on the
20261120 version), `fn_claim_due_reminders` and `fn_complete_reminder`.

## API

`GET /email-settings`, `PUT /email-settings/sender`, `GET /email-settings/templates`,
`PUT` and `DELETE /email-settings/templates/{key}`, `GET /email-settings/notifications`,
`PUT /email-settings/notifications/{key}`, and `POST /webhooks/ses/events`. Changing
the sender or templates needs Manage organization.

## Later

- Custom sending domains, with each domain owned by one company (if pilots ask).
- Notification kinds for bids, payments and defects as those modules are built.
