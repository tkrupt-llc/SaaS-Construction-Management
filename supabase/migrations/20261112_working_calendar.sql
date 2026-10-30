BEGIN;

-- Working week (Phase 4, Task 4.3): the weekend is an organization setting
-- instead of Saturday and Sunday for everyone. Business-day arithmetic
-- (fn_is_business_day, fn_add_business_days, fn_business_days_between) and so
-- approval deadlines and reminders follow it. Holidays stay in the holidays
-- table; the backend now manages them.

INSERT INTO public.setting_definitions
  (key, module, label, description, value_type, default_value, nullable, choices, allowed_levels, edit_permission, sort_order)
VALUES
  ('calendar.weekend', 'Working calendar', 'Weekend',
   'The days off each week. Deadlines counted in business days skip them, and the holidays below.',
   'choice', '"sat_sun"', FALSE,
   '[{"value":"sat_sun","label":"Saturday and Sunday"},{"value":"fri_sat","label":"Friday and Saturday"},{"value":"sun","label":"Sunday only"},{"value":"fri","label":"Friday only"},{"value":"sat","label":"Saturday only"}]',
   ARRAY['organization'], 'organization.manage', 10);

-- The weekend's days of the week (0 = Sunday ... 6 = Saturday). Definer
-- rights so fn_is_business_day, which signed-in users may call, can read the
-- setting; it returns nothing but those day numbers.
CREATE OR REPLACE FUNCTION public.fn_weekend_days(p_organization_id UUID)
RETURNS INTEGER[] AS $$
  SELECT CASE public.fn_setting(p_organization_id, 'calendar.weekend') #>> '{}'
           WHEN 'fri_sat' THEN ARRAY[5, 6]
           WHEN 'sun' THEN ARRAY[0]
           WHEN 'fri' THEN ARRAY[5]
           WHEN 'sat' THEN ARRAY[6]
           ELSE ARRAY[0, 6] END;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_is_business_day(p_organization_id UUID, p_date DATE)
RETURNS BOOLEAN AS $$
  SELECT p_date IS NOT NULL
     AND NOT EXTRACT(DOW FROM p_date)::INTEGER = ANY (public.fn_weekend_days(p_organization_id))
     AND NOT EXISTS (
           SELECT 1 FROM public.holidays
            WHERE organization_id = p_organization_id AND holiday_date = p_date
         );
$$ LANGUAGE sql STABLE;

COMMENT ON FUNCTION public.fn_is_business_day(UUID, DATE) IS 'TRUE when the date is neither one of the organization''s weekend days (setting calendar.weekend) nor one of its holidays.';
COMMENT ON TABLE public.holidays IS 'Per-organization non-working days, managed under Settings, Organization. Weekend days come from the calendar.weekend setting, not this table.';

REVOKE ALL ON FUNCTION public.fn_weekend_days(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_weekend_days(UUID) TO authenticated, service_role;

COMMIT;
