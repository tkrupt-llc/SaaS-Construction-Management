BEGIN;

-- Supabase linter fixes.
--
-- 0011 function_search_path_mutable: pin search_path on every function in public
-- that does not set one, so name resolution cannot be changed by the caller's
-- session. None of these functions uses extension objects (pgcrypto lives in the
-- extensions schema), so public, pg_temp keeps their current behavior.
-- New functions should declare SET search_path = public, pg_temp themselves.
DO $$
DECLARE
  r RECORD;
BEGIN
  FOR r IN
    SELECT p.oid
      FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'public'
       AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
       AND NOT EXISTS (SELECT 1 FROM unnest(COALESCE(p.proconfig, '{}')) c WHERE c LIKE 'search_path=%')
  LOOP
    EXECUTE format('ALTER ROUTINE %s SET search_path = public, pg_temp', r.oid::regprocedure);
  END LOOP;
END;
$$;

-- 0010 security_definer_view: the backend-only catalog view reads system
-- catalogs with the caller's rights instead of its owner's.
ALTER VIEW public.v_backend_rpc_catalog SET (security_invoker = true);

COMMIT;
