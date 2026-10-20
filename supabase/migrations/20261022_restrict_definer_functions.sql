BEGIN;

-- Supabase linter 0028/0029: SECURITY DEFINER functions executable by anon or
-- authenticated through /rest/v1/rpc.

-- 1. Trigger and event-trigger functions. Postgres does not check EXECUTE when a
--    trigger fires, and they cannot be called directly, so clients never need it.
DO $$
DECLARE
  r RECORD;
BEGIN
  FOR r IN
    SELECT p.oid
      FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'public'
       AND p.prosecdef
       AND p.prorettype IN ('trigger'::regtype, 'event_trigger'::regtype)
       AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
  LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon, authenticated', r.oid::regprocedure);
  END LOOP;
END;
$$;

-- 2. fn_plan_limit reads any organization's plan limits. Its callers are trigger
--    functions (run as owner) and fn_request_ai_review (backend only), so only the
--    backend needs it.
REVOKE EXECUTE ON FUNCTION public.fn_plan_limit(UUID, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_plan_limit(UUID, TEXT) TO service_role;

-- Intentionally still callable by signed-in users (expected linter 0029 warnings):
--   fn_user_org_ids, fn_user_admin_org_ids, fn_coworker_user_ids  used inside RLS
--     policies; they return only the caller's own memberships.
--   fn_org_today  returns plain UTC for organizations the caller does not belong to.

COMMIT;
