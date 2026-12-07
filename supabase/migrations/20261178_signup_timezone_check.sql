-- Sign-up checks the timezone before it creates the account, so a typo sends no confirmation email
-- and leaves nothing to undo. Same list fn_create_organization accepts.
BEGIN;

CREATE OR REPLACE FUNCTION public.fn_is_timezone(p_name TEXT)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_timezone_names WHERE name = p_name);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_is_timezone(TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_is_timezone(TEXT) TO service_role;

COMMIT;
