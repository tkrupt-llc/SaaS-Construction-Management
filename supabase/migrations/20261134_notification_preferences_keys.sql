-- notification_preferences referenced organizations and users as well as the
-- membership, which gave PostgREST two paths between memberships and organizations
-- and broke embedded reads (PGRST201). The membership key covers both.
BEGIN;

ALTER TABLE public.notification_preferences
  DROP CONSTRAINT notification_preferences_organization_id_fkey,
  DROP CONSTRAINT notification_preferences_user_id_fkey;

COMMIT;
