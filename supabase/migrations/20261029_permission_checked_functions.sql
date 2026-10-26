BEGIN;

-- Phase 2 (Task 2.6): which database functions check which permission, read
-- from their source. The permission test suite compares this with the cases it
-- runs, so a new function that calls fn_require_permission fails the suite
-- until a test covers it.
CREATE OR REPLACE FUNCTION public.fn_permission_checked_functions()
RETURNS TABLE (function_name TEXT, permission_key TEXT) AS $$
  SELECT DISTINCT p.proname::text, m[1]
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace AND n.nspname = 'public'
    CROSS JOIN LATERAL regexp_matches(
      p.prosrc, 'fn_require_permission\s*\([^;]*?''([a-z_]+\.[a-z_]+)''', 'g') AS m
   WHERE p.proname <> 'fn_require_permission';
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

COMMENT ON FUNCTION public.fn_permission_checked_functions() IS 'Database functions that call fn_require_permission, with the permission each checks. Backend and tests only.';

REVOKE ALL ON FUNCTION public.fn_permission_checked_functions() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_permission_checked_functions() TO service_role;

COMMIT;
