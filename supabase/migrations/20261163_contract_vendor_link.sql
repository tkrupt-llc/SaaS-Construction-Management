-- Phase 9, task 1: the vendor's contract link. When a contract is signed (by hand or by
-- e-signature), the vendor's primary contact is emailed a personal link that needs no
-- account, like the bid link. It shows the contract and, later, milestones, invoices and
-- payments. The team can send a new one; the old one then stops working. Only the hash
-- of the token is kept; the email carries the token until it is sent.
BEGIN;

ALTER TABLE public.email_log DROP CONSTRAINT chk_email_log_type;
ALTER TABLE public.email_log ADD CONSTRAINT chk_email_log_type
  CHECK (email_type IN ('bid_invitation', 'bid_deadline_changed', 'bid_cancelled', 'bid_received', 'bid_reminder',
                        'bid_question', 'bid_answer', 'bid_addendum', 'contract_link',
                        'award_notification', 'decline_notification', 'milestone_alert', 'general', 'invitation',
                        'approval_waiting', 'approval_finished', 'approval_clarification', 'vendor_compliance'));

CREATE TABLE public.contract_links (
  id                UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id   UUID        NOT NULL REFERENCES public.organizations(id)   ON DELETE RESTRICT,
  contract_id       UUID        NOT NULL REFERENCES public.contracts(id)       ON DELETE CASCADE,
  vendor_contact_id UUID        NOT NULL REFERENCES public.vendor_contacts(id) ON DELETE RESTRICT,
  token_hash        TEXT        NOT NULL UNIQUE,
  sent_by           UUID        REFERENCES public.users(id) ON DELETE RESTRICT,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  opened_at         TIMESTAMPTZ,
  revoked_at        TIMESTAMPTZ
);
COMMENT ON TABLE public.contract_links IS 'Personal links to a signed contract for the vendor''s contact. Only the newest one works.';
CREATE INDEX idx_contract_links_contract ON public.contract_links (contract_id, created_at DESC);
CREATE UNIQUE INDEX uq_contract_links_live ON public.contract_links (contract_id) WHERE revoked_at IS NULL;
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.contract_links
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
ALTER TABLE public.contract_links ENABLE ROW LEVEL SECURITY;  -- no policies: read through the API only
REVOKE ALL ON public.contract_links FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.contract_links TO service_role;

-- A new link to the vendor's current primary contact; earlier links stop working.
-- Returns FALSE when the vendor has no primary contact to email.
CREATE OR REPLACE FUNCTION public.fn_send_contract_link(p_contract_id UUID, p_actor UUID)
RETURNS BOOLEAN AS $$
DECLARE
  c       public.contracts;
  v_token TEXT := translate(encode(extensions.gen_random_bytes(32), 'base64'), '+/=', '-_');
  v_contact public.vendor_contacts;
BEGIN
  SELECT * INTO c FROM public.contracts WHERE id = p_contract_id;
  SELECT * INTO v_contact FROM public.vendor_contacts WHERE vendor_id = c.vendor_id AND is_primary LIMIT 1;
  IF v_contact.id IS NULL THEN
    RETURN FALSE;
  END IF;
  UPDATE public.contract_links SET revoked_at = NOW() WHERE contract_id = c.id AND revoked_at IS NULL;
  INSERT INTO public.contract_links (organization_id, contract_id, vendor_contact_id, token_hash, sent_by)
  VALUES (c.organization_id, c.id, v_contact.id, encode(extensions.digest(v_token, 'sha256'), 'hex'), p_actor);
  PERFORM public.fn_queue_email(c.organization_id, v_contact.email, 'vendor_contact', 'contract_link', 'contract_link',
            jsonb_build_object('organization_name', o.name, 'contact_name', v_contact.full_name, 'project_name', p.name,
                               'contract_number', c.contract_number, 'title', c.title, 'contract_token', v_token),
            'contracts', c.id)
     FROM public.organizations o, public.projects p
    WHERE o.id = c.organization_id AND p.id = c.project_id;
  RETURN TRUE;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Signing sends the first link; voiding stops every link.
CREATE OR REPLACE FUNCTION public.fn_contract_link_on_status()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.status = 'executed' AND OLD.status IS DISTINCT FROM 'executed' THEN
    PERFORM public.fn_send_contract_link(NEW.id, NULL);
  ELSIF NEW.status = 'terminated' AND OLD.status IS DISTINCT FROM 'terminated' THEN
    UPDATE public.contract_links SET revoked_at = NOW() WHERE contract_id = NEW.id AND revoked_at IS NULL;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_contracts_vendor_link AFTER UPDATE OF status ON public.contracts
  FOR EACH ROW EXECUTE FUNCTION public.fn_contract_link_on_status();

-- The team: send a new link to a signed contract's vendor.
CREATE OR REPLACE FUNCTION public.fn_resend_contract_link(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  c public.contracts;
BEGIN
  PERFORM public.fn_bid_package_for_edit(p_organization_id, p_project_id, NULL, p_actor);  -- who may: those who run bidding
  SELECT * INTO c FROM public.contracts
   WHERE id = p_contract_id AND project_id = p_project_id AND organization_id = p_organization_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Contract not found' USING ERRCODE = 'PT404';
  END IF;
  IF c.status <> 'executed' THEN
    RAISE EXCEPTION 'Only a signed contract has a vendor link' USING ERRCODE = 'PT409';
  END IF;
  IF NOT public.fn_send_contract_link(c.id, p_actor) THEN
    RAISE EXCEPTION 'The vendor has no primary contact to email. Add one on the Vendors page.' USING ERRCODE = 'PT422';
  END IF;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'contract.vendor_link_sent', 'contract', c.id, '{}'::jsonb);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- The live link's details, for the team.
CREATE OR REPLACE FUNCTION public.fn_contract_link_status(p_contract_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object('sent_at', l.created_at, 'opened_at', l.opened_at, 'contact_name', vc.full_name, 'email', vc.email)
    FROM public.contract_links l JOIN public.vendor_contacts vc ON vc.id = l.vendor_contact_id
   WHERE l.contract_id = p_contract_id AND l.revoked_at IS NULL;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The contract a live link opens, or NULL.
CREATE OR REPLACE FUNCTION public.fn_contract_link_contract(p_token_hash TEXT)
RETURNS public.contracts AS $$
  SELECT c.* FROM public.contract_links l JOIN public.contracts c ON c.id = l.contract_id
   WHERE l.token_hash = p_token_hash AND l.revoked_at IS NULL AND c.status = 'executed';
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- What the vendor sees: the signed contract without budgets, bids or internal names.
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

-- A file of the contract (signed copy) or its package, for a live link. NULL otherwise.
CREATE OR REPLACE FUNCTION public.fn_contract_link_file(p_token_hash TEXT, p_file_id UUID)
RETURNS JSONB AS $$
DECLARE
  c public.contracts := public.fn_contract_link_contract(p_token_hash);
BEGIN
  IF c.id IS NULL THEN
    RETURN NULL;
  END IF;
  RETURN COALESCE(
    (SELECT jsonb_build_object('bucket', 'contract-files', 'file_path', f.file_path, 'file_name', f.file_name)
       FROM public.contract_files f WHERE f.id = p_file_id AND f.contract_id = c.id),
    (SELECT jsonb_build_object('bucket', 'bid-files', 'file_path', f.file_path, 'file_name', f.file_name)
       FROM public.bid_package_files f JOIN public.awards a ON a.bid_package_id = f.bid_package_id
      WHERE f.id = p_file_id AND a.id = c.award_id));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- The contract detail gains the vendor link's state.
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
                               'vendor_link', public.fn_contract_link_status(p_contract_id));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_send_contract_link(UUID, UUID),
  public.fn_contract_link_on_status(),
  public.fn_resend_contract_link(UUID, UUID, UUID, UUID),
  public.fn_contract_link_status(UUID),
  public.fn_contract_link_contract(TEXT),
  public.fn_open_contract_link(TEXT),
  public.fn_contract_link_file(TEXT, UUID),
  public.fn_contract(UUID, UUID, UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_resend_contract_link(UUID, UUID, UUID, UUID),
  public.fn_open_contract_link(TEXT),
  public.fn_contract_link_file(TEXT, UUID),
  public.fn_contract(UUID, UUID, UUID, UUID)
  TO service_role;

COMMIT;
