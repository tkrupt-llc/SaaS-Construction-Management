-- Task 8.10 (plan v1.8): warranty and delay-penalty defaults beside retention and payment
-- terms. Contract defaults set them; a new contract takes them; a draft may change them;
-- a signed contract keeps its own (the snapshot at signing).
BEGIN;

ALTER TABLE public.organization_settings
  ADD COLUMN default_warranty_months INTEGER NOT NULL DEFAULT 12 CHECK (default_warranty_months BETWEEN 0 AND 120),
  ADD COLUMN default_delay_penalty_per_day NUMERIC(15,2) NOT NULL DEFAULT 0 CHECK (default_delay_penalty_per_day >= 0);
COMMENT ON COLUMN public.organization_settings.default_delay_penalty_per_day IS 'Liquidated damages per day of delay for new contracts; 0 = none.';

ALTER TABLE public.contracts
  ADD COLUMN warranty_months INTEGER CHECK (warranty_months BETWEEN 0 AND 120),
  ADD COLUMN delay_penalty_per_day NUMERIC(15,2) CHECK (delay_penalty_per_day >= 0);

-- A new contract starts from the company's defaults.
CREATE OR REPLACE FUNCTION public.fn_contract_term_defaults()
RETURNS TRIGGER AS $$
BEGIN
  SELECT COALESCE(NEW.warranty_months, s.default_warranty_months),
         COALESCE(NEW.delay_penalty_per_day, s.default_delay_penalty_per_day)
    INTO NEW.warranty_months, NEW.delay_penalty_per_day
    FROM public.organization_settings s WHERE s.organization_id = NEW.organization_id;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_02_contracts_term_defaults BEFORE INSERT ON public.contracts
  FOR EACH ROW EXECUTE FUNCTION public.fn_contract_term_defaults();

-- Signed contracts keep theirs.
CREATE OR REPLACE FUNCTION public.fn_contract_terms_frozen()
RETURNS TRIGGER AS $$
BEGIN
  IF OLD.status IN ('executed', 'active', 'completed', 'terminated')
     AND (NEW.warranty_months IS DISTINCT FROM OLD.warranty_months
          OR NEW.delay_penalty_per_day IS DISTINCT FROM OLD.delay_penalty_per_day) THEN
    RAISE EXCEPTION 'Contract terms are frozen once the contract is executed' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;
CREATE TRIGGER trg_02_contracts_terms_frozen BEFORE UPDATE OF warranty_months, delay_penalty_per_day ON public.contracts
  FOR EACH ROW EXECUTE FUNCTION public.fn_contract_terms_frozen();

-- 20261151's draft edit plus the two terms.
CREATE OR REPLACE FUNCTION public.fn_save_contract(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_data JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  c public.contracts := public.fn_contract_for_edit(p_organization_id, p_project_id, p_contract_id, p_actor);
BEGIN
  IF c.status <> 'draft' THEN
    RAISE EXCEPTION 'Only a draft contract can change' USING ERRCODE = 'PT409';
  END IF;
  IF p_data ? 'title' AND NULLIF(btrim(p_data ->> 'title'), '') IS NULL THEN
    RAISE EXCEPTION 'Give the contract a title' USING ERRCODE = 'PT422';
  END IF;
  IF p_data ? 'retention_rate' AND p_data -> 'retention_rate' = 'null'::jsonb
     OR p_data ? 'payment_terms_days' AND p_data -> 'payment_terms_days' = 'null'::jsonb
     OR p_data ? 'warranty_months' AND p_data -> 'warranty_months' = 'null'::jsonb
     OR p_data ? 'delay_penalty_per_day' AND p_data -> 'delay_penalty_per_day' = 'null'::jsonb THEN
    RAISE EXCEPTION 'Retention and payment terms are needed' USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.contracts SET
    contract_type      = CASE WHEN p_data ? 'contract_type' THEN p_data ->> 'contract_type' ELSE contract_type END,
    title              = CASE WHEN p_data ? 'title' THEN btrim(p_data ->> 'title') ELSE title END,
    scope              = CASE WHEN p_data ? 'scope' THEN NULLIF(btrim(p_data ->> 'scope'), '') ELSE scope END,
    start_date         = CASE WHEN p_data ? 'start_date' THEN (p_data ->> 'start_date')::date ELSE start_date END,
    end_date           = CASE WHEN p_data ? 'end_date' THEN (p_data ->> 'end_date')::date ELSE end_date END,
    retention_rate     = CASE WHEN p_data ? 'retention_rate' THEN (p_data ->> 'retention_rate')::numeric ELSE retention_rate END,
    payment_terms_days = CASE WHEN p_data ? 'payment_terms_days' THEN (p_data ->> 'payment_terms_days')::int ELSE payment_terms_days END,
    warranty_months    = CASE WHEN p_data ? 'warranty_months' THEN (p_data ->> 'warranty_months')::int ELSE warranty_months END,
    delay_penalty_per_day = CASE WHEN p_data ? 'delay_penalty_per_day' THEN (p_data ->> 'delay_penalty_per_day')::numeric
                                 ELSE delay_penalty_per_day END
   WHERE id = c.id;
  IF p_data ? 'lines' THEN
    PERFORM public.fn_set_contract_lines(c.id, p_data -> 'lines');
  END IF;
EXCEPTION
  WHEN check_violation THEN
    RAISE EXCEPTION 'Check the dates, retention (0 to 100), payment terms (0 to 365 days), warranty (0 to 120 months) and delay penalty (0 or more)'
      USING ERRCODE = 'PT422';
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 20261155's detail plus the two terms.
CREATE OR REPLACE FUNCTION public.fn_contract(p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_actor UUID)
RETURNS JSONB AS $$
BEGIN
  PERFORM public.fn_contracts(p_organization_id, p_project_id, p_actor);  -- the project check
  IF NOT EXISTS (SELECT 1 FROM public.contracts WHERE id = p_contract_id AND project_id = p_project_id
                    AND organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'Contract not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN public.fn_contract_json(p_contract_id, public.fn_user_can_bid(p_organization_id, p_project_id, p_actor))
         || jsonb_build_object('signature', public.fn_contract_signature(p_contract_id),
                               'original_amount', (SELECT original_contract_amount FROM public.contracts WHERE id = p_contract_id),
                               'change_orders', public.fn_contract_change_orders(p_contract_id),
                               'warranty_months', (SELECT warranty_months FROM public.contracts WHERE id = p_contract_id),
                               'delay_penalty_per_day', (SELECT delay_penalty_per_day FROM public.contracts WHERE id = p_contract_id));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

DROP FUNCTION public.fn_save_contract_defaults(UUID, NUMERIC, INTEGER, INTEGER, INTEGER, UUID);
CREATE FUNCTION public.fn_save_contract_defaults(
  p_organization_id UUID, p_retention_rate NUMERIC, p_payment_terms_days INTEGER,
  p_reminder_days INTEGER, p_expire_days INTEGER, p_warranty_months INTEGER, p_delay_penalty_per_day NUMERIC, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'organization.manage');
  UPDATE public.organization_settings
     SET default_retention_rate = p_retention_rate, payment_terms_days = p_payment_terms_days,
         esign_reminder_days = p_reminder_days, esign_expire_days = p_expire_days,
         default_warranty_months = p_warranty_months, default_delay_penalty_per_day = p_delay_penalty_per_day,
         updated_by = p_actor
   WHERE organization_id = p_organization_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_save_contract_defaults(UUID, NUMERIC, INTEGER, INTEGER, INTEGER, INTEGER, NUMERIC, UUID),
  public.fn_contract_term_defaults() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_save_contract_defaults(UUID, NUMERIC, INTEGER, INTEGER, INTEGER, INTEGER, NUMERIC, UUID)
  TO service_role;

COMMIT;
