-- Phase 9, task 2: milestones on a signed contract's lines. Optional. A milestone is a
-- name, an optional due date and an amount of one contract line; a line's milestones
-- together are at most the line. When someone who runs bidding marks a milestone done,
-- its amount becomes billable. A line with milestones is billable up to its done
-- milestones; a line without them, up to its amount (used by invoices, task 3).
-- The original `milestones` table is tied to tasks and certification, so a small new
-- table is used instead.
BEGIN;

CREATE TABLE public.contract_milestones (
  id              UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID          NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  contract_id     UUID          NOT NULL REFERENCES public.contracts(id)     ON DELETE CASCADE,
  budget_line_id  UUID          NOT NULL REFERENCES public.budget_lines(id)  ON DELETE RESTRICT,
  name            VARCHAR(200)  NOT NULL CHECK (btrim(name) <> '' AND name !~ '[\r\n]'),
  due_date        DATE,
  amount          NUMERIC(15,2) NOT NULL CHECK (amount > 0),
  created_by      UUID          NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  created_at      TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  done_at         TIMESTAMPTZ,
  done_by         UUID          REFERENCES public.users(id) ON DELETE RESTRICT,
  CONSTRAINT chk_contract_milestones_done CHECK ((done_at IS NULL) = (done_by IS NULL))
);
COMMENT ON TABLE public.contract_milestones IS 'Payable steps of a signed contract''s line. Done milestones are billable.';
CREATE INDEX idx_contract_milestones_contract ON public.contract_milestones (contract_id, budget_line_id);
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.contract_milestones
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
ALTER TABLE public.contract_milestones ENABLE ROW LEVEL SECURITY;  -- read through the API
REVOKE ALL ON public.contract_milestones FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.contract_milestones TO service_role;

-- A signed contract, locked, for someone who runs bidding on the project.
CREATE OR REPLACE FUNCTION public.fn_contract_for_billing(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_actor UUID)
RETURNS public.contracts AS $$
DECLARE
  c public.contracts;
BEGIN
  PERFORM public.fn_bid_package_for_edit(p_organization_id, p_project_id, NULL, p_actor);  -- project and who may
  SELECT * INTO c FROM public.contracts
   WHERE id = p_contract_id AND project_id = p_project_id AND organization_id = p_organization_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Contract not found' USING ERRCODE = 'PT404';
  END IF;
  IF c.status <> 'executed' THEN
    RAISE EXCEPTION 'Only a signed contract can have milestones and invoices' USING ERRCODE = 'PT409';
  END IF;
  RETURN c;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- p_milestone_id NULL adds one. p_data: {line_id, name, due_date, amount}. A done milestone cannot change.
CREATE OR REPLACE FUNCTION public.fn_save_contract_milestone(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_milestone_id UUID, p_data JSONB, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  c       public.contracts := public.fn_contract_for_billing(p_organization_id, p_project_id, p_contract_id, p_actor);
  m       public.contract_milestones;
  v_line  UUID := (p_data ->> 'line_id')::uuid;
  v_name  TEXT := btrim(COALESCE(p_data ->> 'name', ''));
  v_amt   NUMERIC := (p_data ->> 'amount')::numeric;
  v_limit NUMERIC;
  v_id    UUID := p_milestone_id;
BEGIN
  IF v_id IS NOT NULL THEN
    SELECT * INTO m FROM public.contract_milestones WHERE id = v_id AND contract_id = c.id FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Milestone not found' USING ERRCODE = 'PT404';
    END IF;
    IF m.done_at IS NOT NULL THEN
      RAISE EXCEPTION 'A done milestone cannot change. Mark it not done first.' USING ERRCODE = 'PT409';
    END IF;
  END IF;
  IF v_name = '' OR length(v_name) > 200 OR v_name ~ '[\r\n]' THEN
    RAISE EXCEPTION 'Give the milestone a one-line name' USING ERRCODE = 'PT422';
  END IF;
  IF v_amt IS NULL OR v_amt <= 0 THEN
    RAISE EXCEPTION 'The amount must be more than zero' USING ERRCODE = 'PT422';
  END IF;
  SELECT amount INTO v_limit FROM public.contract_budget_allocations WHERE contract_id = c.id AND budget_line_id = v_line;
  IF v_limit IS NULL OR v_limit <= 0 THEN
    RAISE EXCEPTION 'Choose a line of this contract' USING ERRCODE = 'PT422';
  END IF;
  IF v_amt + COALESCE((SELECT sum(amount) FROM public.contract_milestones
                        WHERE contract_id = c.id AND budget_line_id = v_line AND id IS DISTINCT FROM v_id), 0) > v_limit THEN
    RAISE EXCEPTION 'The line''s milestones would add up to more than the line (%)', to_char(v_limit, 'FM999,999,999,990.00')
      USING ERRCODE = 'PT422';
  END IF;
  IF v_id IS NULL THEN
    INSERT INTO public.contract_milestones (organization_id, contract_id, budget_line_id, name, due_date, amount, created_by)
    VALUES (p_organization_id, c.id, v_line, v_name, (p_data ->> 'due_date')::date, v_amt, p_actor) RETURNING id INTO v_id;
  ELSE
    UPDATE public.contract_milestones SET budget_line_id = v_line, name = v_name, due_date = (p_data ->> 'due_date')::date,
                                          amount = v_amt WHERE id = v_id;
  END IF;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_contract_milestone(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_milestone_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  c public.contracts := public.fn_contract_for_billing(p_organization_id, p_project_id, p_contract_id, p_actor);
  m public.contract_milestones;
BEGIN
  SELECT * INTO m FROM public.contract_milestones WHERE id = p_milestone_id AND contract_id = c.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Milestone not found' USING ERRCODE = 'PT404';
  END IF;
  IF m.done_at IS NOT NULL THEN
    RAISE EXCEPTION 'A done milestone cannot be removed. Mark it not done first.' USING ERRCODE = 'PT409';
  END IF;
  DELETE FROM public.contract_milestones WHERE id = m.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Done makes the amount billable. Undoing is allowed until it is invoiced (checked once invoices exist).
CREATE OR REPLACE FUNCTION public.fn_set_contract_milestone_done(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_milestone_id UUID, p_done BOOLEAN, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  c public.contracts := public.fn_contract_for_billing(p_organization_id, p_project_id, p_contract_id, p_actor);
  m public.contract_milestones;
BEGIN
  SELECT * INTO m FROM public.contract_milestones WHERE id = p_milestone_id AND contract_id = c.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Milestone not found' USING ERRCODE = 'PT404';
  END IF;
  IF p_done = (m.done_at IS NOT NULL) THEN
    RETURN;
  END IF;
  UPDATE public.contract_milestones
     SET done_at = CASE WHEN p_done THEN NOW() END, done_by = CASE WHEN p_done THEN p_actor END
   WHERE id = m.id;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, CASE WHEN p_done THEN 'contract.milestone_done' ELSE 'contract.milestone_undone' END,
          'contract', c.id, jsonb_build_object('milestone_id', m.id, 'name', m.name, 'amount', m.amount));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_contract_milestones(p_contract_id UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', m.id, 'line_id', m.budget_line_id, 'line_label', public.fn_budget_line_label(m.budget_line_id) ->> 'label',
           'name', m.name, 'due_date', m.due_date, 'amount', m.amount, 'done_at', m.done_at,
           'done_by', COALESCE(NULLIF(u.full_name, ''), u.email))
           ORDER BY public.fn_budget_line_label(m.budget_line_id) ->> 'label', m.due_date NULLS LAST, m.created_at), '[]'::jsonb)
    FROM public.contract_milestones m LEFT JOIN public.users u ON u.id = m.done_by
   WHERE m.contract_id = p_contract_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- What can be billed on each line: done milestones where the line has any, else the line.
CREATE OR REPLACE FUNCTION public.fn_contract_line_billable(p_contract_id UUID)
RETURNS TABLE (budget_line_id UUID, line_amount NUMERIC, billable NUMERIC, has_milestones BOOLEAN) AS $$
  SELECT al.budget_line_id, al.amount,
         CASE WHEN count(m.id) = 0 THEN al.amount
              ELSE LEAST(al.amount, COALESCE(sum(m.amount) FILTER (WHERE m.done_at IS NOT NULL), 0)) END,
         count(m.id) > 0
    FROM public.contract_budget_allocations al
    LEFT JOIN public.contract_milestones m ON m.contract_id = al.contract_id AND m.budget_line_id = al.budget_line_id
   WHERE al.contract_id = p_contract_id AND al.amount > 0
   GROUP BY al.budget_line_id, al.amount;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_contract_billable_json(p_contract_id UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_object_agg(budget_line_id, billable), '{}'::jsonb) FROM public.fn_contract_line_billable(p_contract_id);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The contract detail and the vendor's view gain milestones and what is billable.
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
                               'delay_penalty_per_day', (SELECT delay_penalty_per_day FROM public.contracts WHERE id = p_contract_id),
                               'vendor_link', public.fn_contract_link_status(p_contract_id),
                               'milestones', public.fn_contract_milestones(p_contract_id),
                               'billable', public.fn_contract_billable_json(p_contract_id));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_open_contract_link(p_token_hash TEXT)
RETURNS JSONB AS $$
DECLARE
  c public.contracts := public.fn_contract_link_contract(p_token_hash);
  j JSONB;
BEGIN
  IF c.id IS NULL THEN
    RETURN NULL;
  END IF;
  UPDATE public.contract_links SET opened_at = COALESCE(opened_at, NOW()) WHERE token_hash = p_token_hash;
  j := public.fn_contract_json(c.id, FALSE);
  RETURN jsonb_build_object(
           'organization_name', o.name, 'project_name', p.name, 'timezone', o.timezone,
           'contract_number', c.contract_number, 'contract_type', c.contract_type, 'title', c.title, 'scope', c.scope,
           'vendor_name', j ->> 'vendor_name', 'currency', c.currency, 'amount', c.contract_amount,
           'original_amount', c.original_contract_amount, 'retention_rate', c.retention_rate,
           'payment_terms_days', c.payment_terms_days, 'warranty_months', c.warranty_months,
           'delay_penalty_per_day', c.delay_penalty_per_day, 'start_date', c.start_date, 'end_date', c.end_date,
           'signed_at', c.signed_at,
           'lines', (SELECT COALESCE(jsonb_agg(jsonb_build_object('line_id', x ->> 'line_id', 'label', x ->> 'label',
                                                                  'amount', (x ->> 'amount')::numeric)), '[]'::jsonb)
                       FROM jsonb_array_elements(j -> 'lines') x WHERE (x ->> 'amount')::numeric > 0),
           'milestones', (SELECT COALESCE(jsonb_agg(x - 'done_by'), '[]'::jsonb)
                            FROM jsonb_array_elements(public.fn_contract_milestones(c.id)) x),
           'files', j -> 'files',
           'package_files', j -> 'package_files',
           'change_orders', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                                     'code', co.change_order_code, 'title', co.title, 'description', co.description,
                                     'amount', co.amount_change, 'decided_at', co.decided_at) ORDER BY co.decided_at), '[]'::jsonb)
                               FROM public.change_orders co WHERE co.contract_id = c.id AND co.status = 'approved'))
    FROM public.organizations o, public.projects p
   WHERE o.id = c.organization_id AND p.id = c.project_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_contract_for_billing(UUID, UUID, UUID, UUID),
  public.fn_save_contract_milestone(UUID, UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_contract_milestone(UUID, UUID, UUID, UUID, UUID),
  public.fn_set_contract_milestone_done(UUID, UUID, UUID, UUID, BOOLEAN, UUID),
  public.fn_contract_milestones(UUID),
  public.fn_contract_line_billable(UUID),
  public.fn_contract_billable_json(UUID),
  public.fn_contract(UUID, UUID, UUID, UUID),
  public.fn_open_contract_link(TEXT)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_save_contract_milestone(UUID, UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_contract_milestone(UUID, UUID, UUID, UUID, UUID),
  public.fn_set_contract_milestone_done(UUID, UUID, UUID, UUID, BOOLEAN, UUID),
  public.fn_contract(UUID, UUID, UUID, UUID),
  public.fn_open_contract_link(TEXT)
  TO service_role;

COMMIT;
