-- E-signature for contracts, as the Phase Decisions doc planned: one platform DocuSign
-- account at launch, uploading the signed copy as the fallback. The vendor's primary
-- contact signs first, then the company signer chosen when sending, as in the original
-- app. While an envelope is out the contract is locked; when it is completed the signed
-- PDF is added to the contract's files and the contract becomes Signed.
BEGIN;

-- Who may sign contracts for the company (the original app's roster).
COMMENT ON TABLE public.contract_signers IS 'People who sign contracts for the organization. One is chosen when a contract is sent for signature.';
DROP POLICY IF EXISTS org_read ON public.contract_signers;

ALTER TABLE public.docusign_envelopes
  ADD COLUMN provider         TEXT NOT NULL DEFAULT 'docusign' CHECK (provider IN ('docusign', 'console')),
  ADD COLUMN signer_id        UUID REFERENCES public.contract_signers(id) ON DELETE RESTRICT,
  ADD COLUMN signer_name      TEXT,
  ADD COLUMN signer_email     TEXT,
  ADD COLUMN vendor_name      TEXT,
  ADD COLUMN vendor_email     TEXT,
  ADD COLUMN document_name    TEXT,
  ADD COLUMN vendor_signed_at TIMESTAMPTZ,
  ADD COLUMN sent_by          UUID REFERENCES public.users(id) ON DELETE RESTRICT,
  ADD COLUMN void_reason      TEXT CHECK (length(void_reason) <= 2000);
COMMENT ON TABLE public.docusign_envelopes IS 'A contract sent for e-signature. Status: sent, delivered, signed (the vendor has signed), completed, declined, voided.';
COMMENT ON COLUMN public.docusign_envelopes.provider IS 'docusign, or console: a stand-in used in development before a DocuSign account exists.';
CREATE UNIQUE INDEX idx_envelopes_one_active ON public.docusign_envelopes (contract_id)
  WHERE status IN ('sent', 'delivered', 'signed');
DROP POLICY IF EXISTS org_read ON public.docusign_envelopes;

-- ---------------------------------------------------------------------------
-- Company signers
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_contract_signers(p_organization_id UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', id, 'full_name', full_name, 'email', email, 'title', title,
                                               'is_active', is_active) ORDER BY is_active DESC, lower(full_name)), '[]'::jsonb)
    FROM public.contract_signers WHERE organization_id = p_organization_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_save_contract_signer(
  p_organization_id UUID, p_signer_id UUID, p_full_name TEXT, p_email TEXT, p_title TEXT, p_is_active BOOLEAN, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_id UUID := p_signer_id;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'organization.manage');
  IF NULLIF(btrim(p_full_name), '') IS NULL OR NULLIF(btrim(p_email), '') IS NULL THEN
    RAISE EXCEPTION 'A signer needs a name and an email' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.contract_signers WHERE organization_id = p_organization_id
                AND lower(email) = lower(btrim(p_email)) AND id IS DISTINCT FROM p_signer_id) THEN
    RAISE EXCEPTION 'A signer already has that email' USING ERRCODE = 'PT409';
  END IF;
  IF v_id IS NULL THEN
    INSERT INTO public.contract_signers (organization_id, full_name, email, title, is_active)
    VALUES (p_organization_id, btrim(p_full_name), lower(btrim(p_email)), NULLIF(btrim(p_title), ''), COALESCE(p_is_active, TRUE))
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.contract_signers
       SET full_name = btrim(p_full_name), email = lower(btrim(p_email)), title = NULLIF(btrim(p_title), ''),
           is_active = COALESCE(p_is_active, is_active)
     WHERE id = v_id AND organization_id = p_organization_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Signer not found' USING ERRCODE = 'PT404';
    END IF;
  END IF;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- A contract out for signature is locked
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_contract_for_edit(p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_actor UUID)
RETURNS public.contracts AS $$
DECLARE
  c public.contracts;
BEGIN
  PERFORM public.fn_bid_package_for_edit(p_organization_id, p_project_id, NULL, p_actor);
  SELECT * INTO c FROM public.contracts
   WHERE id = p_contract_id AND project_id = p_project_id AND organization_id = p_organization_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Contract not found' USING ERRCODE = 'PT404';
  END IF;
  IF EXISTS (SELECT 1 FROM public.docusign_envelopes WHERE contract_id = c.id AND status IN ('sent', 'delivered', 'signed')) THEN
    RAISE EXCEPTION 'The contract is out for signature. Cancel the signing first to change it.' USING ERRCODE = 'PT409';
  END IF;
  RETURN c;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- The latest signing of a contract, or NULL.
CREATE OR REPLACE FUNCTION public.fn_contract_signature(p_contract_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object('id', e.id, 'status', e.status, 'provider', e.provider, 'signer_name', e.signer_name,
                            'signer_email', e.signer_email, 'vendor_name', e.vendor_name, 'vendor_email', e.vendor_email,
                            'document_name', e.document_name, 'sent_at', e.sent_at, 'vendor_signed_at', e.vendor_signed_at,
                            'completed_at', e.completed_at, 'void_reason', e.void_reason)
    FROM public.docusign_envelopes e WHERE e.contract_id = p_contract_id
   ORDER BY e.created_at DESC LIMIT 1;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_contract(p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_actor UUID)
RETURNS JSONB AS $$
BEGIN
  PERFORM public.fn_contracts(p_organization_id, p_project_id, p_actor);  -- the project check
  IF NOT EXISTS (SELECT 1 FROM public.contracts WHERE id = p_contract_id AND project_id = p_project_id
                    AND organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'Contract not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN public.fn_contract_json(p_contract_id, public.fn_user_can_bid(p_organization_id, p_project_id, p_actor))
         || jsonb_build_object('signature', public.fn_contract_signature(p_contract_id));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_contracts(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.projects WHERE id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL)
     OR NOT public.fn_user_can_see_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Project not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN COALESCE((
    SELECT jsonb_agg(jsonb_build_object(
             'id', c.id, 'contract_number', c.contract_number, 'contract_type', c.contract_type, 'status', c.status,
             'title', c.title, 'amount', c.contract_amount, 'currency', c.currency, 'vendor_id', c.vendor_id,
             'vendor_name', v.company_name, 'package_id', a.bid_package_id, 'signed_at', c.signed_at,
             'created_at', c.created_at,
             'signature_status', (SELECT e.status FROM public.docusign_envelopes e WHERE e.contract_id = c.id
                                   ORDER BY e.created_at DESC LIMIT 1)) ORDER BY c.created_at DESC)
      FROM public.contracts c
      JOIN public.vendors v ON v.id = c.vendor_id
      JOIN public.awards a ON a.id = c.award_id
     WHERE c.project_id = p_project_id AND c.organization_id = p_organization_id), '[]'::jsonb);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Sending, following and finishing a signing
-- ---------------------------------------------------------------------------
-- Checks the contract can be sent and returns who signs. Nothing changes.
CREATE OR REPLACE FUNCTION public.fn_esign_prepare(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_signer_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  c       public.contracts := public.fn_contract_for_edit(p_organization_id, p_project_id, p_contract_id, p_actor);
  s       public.contract_signers;
  k       RECORD;
  v_lines NUMERIC;
BEGIN
  IF c.status <> 'draft' THEN
    RAISE EXCEPTION 'Only a draft contract can be sent for signature' USING ERRCODE = 'PT409';
  END IF;
  SELECT COALESCE(sum(amount), 0) INTO v_lines FROM public.contract_budget_allocations WHERE contract_id = c.id;
  IF v_lines <> c.contract_amount THEN
    RAISE EXCEPTION 'The lines add up to %, not the contract amount %', v_lines, c.contract_amount USING ERRCODE = 'PT422';
  END IF;
  SELECT * INTO s FROM public.contract_signers
   WHERE id = p_signer_id AND organization_id = p_organization_id AND is_active;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Choose who signs for the company' USING ERRCODE = 'PT422';
  END IF;
  SELECT vc.full_name, vc.email, v.company_name INTO k
    FROM public.vendors v
    LEFT JOIN public.vendor_contacts vc ON vc.vendor_id = v.id AND vc.is_primary
   WHERE v.id = c.vendor_id;
  IF NULLIF(btrim(k.email), '') IS NULL THEN
    RAISE EXCEPTION 'The vendor needs a primary contact with an email' USING ERRCODE = 'PT422';
  END IF;
  RETURN jsonb_build_object('contract_number', c.contract_number, 'title', c.title,
                            'organization_name', (SELECT name FROM public.organizations WHERE id = p_organization_id),
                            'vendor_name', k.full_name, 'vendor_company', k.company_name, 'vendor_email', k.email,
                            'signer_name', s.full_name, 'signer_email', s.email);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Records an envelope the provider has accepted.
CREATE OR REPLACE FUNCTION public.fn_esign_record(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_signer_id UUID, p_provider TEXT,
  p_envelope_id TEXT, p_document_name TEXT, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  w    JSONB := public.fn_esign_prepare(p_organization_id, p_project_id, p_contract_id, p_signer_id, p_actor);
  v_id UUID;
BEGIN
  INSERT INTO public.docusign_envelopes (organization_id, contract_id, envelope_id, status, sent_at, provider, signer_id,
                                         signer_name, signer_email, vendor_name, vendor_email, document_name, sent_by)
  VALUES (p_organization_id, p_contract_id, p_envelope_id, 'sent', now(), p_provider, p_signer_id,
          w ->> 'signer_name', w ->> 'signer_email', w ->> 'vendor_name', w ->> 'vendor_email', p_document_name, p_actor)
  RETURNING id INTO v_id;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'contract.sent_for_signature', 'contract', p_contract_id,
          jsonb_build_object('envelope_id', p_envelope_id, 'provider', p_provider, 'signer', w ->> 'signer_email',
                             'vendor', w ->> 'vendor_email', 'document', p_document_name));
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Envelopes still out, for the worker that follows them.
CREATE OR REPLACE FUNCTION public.fn_esign_active(p_organization_id UUID DEFAULT NULL)
RETURNS TABLE (envelope_id TEXT, provider TEXT, status TEXT, contract_id UUID, organization_id UUID) AS $$
  SELECT e.envelope_id::text, e.provider, e.status::text, e.contract_id, e.organization_id
    FROM public.docusign_envelopes e
   WHERE e.status IN ('sent', 'delivered', 'signed') AND (p_organization_id IS NULL OR e.organization_id = p_organization_id)
   ORDER BY e.sent_at;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- A status reported by the provider: delivered, signed (the vendor), declined or voided.
CREATE OR REPLACE FUNCTION public.fn_esign_update(p_envelope_id TEXT, p_status TEXT, p_vendor_signed_at TIMESTAMPTZ, p_payload JSONB)
RETURNS VOID AS $$
DECLARE
  e public.docusign_envelopes;
BEGIN
  SELECT * INTO e FROM public.docusign_envelopes WHERE envelope_id = p_envelope_id FOR UPDATE;
  IF NOT FOUND OR e.status IN ('completed', 'declined', 'voided') THEN
    RETURN;
  END IF;
  UPDATE public.docusign_envelopes
     SET status = p_status, vendor_signed_at = COALESCE(vendor_signed_at, p_vendor_signed_at),
         webhook_payload = COALESCE(p_payload, webhook_payload)
   WHERE id = e.id;
  IF p_status IN ('declined', 'voided') THEN
    INSERT INTO public.audit_log (organization_id, action, entity_type, entity_id, details)
    VALUES (e.organization_id, 'contract.signature_' || p_status, 'contract', e.contract_id,
            jsonb_build_object('envelope_id', p_envelope_id));
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Both have signed: the signed PDF joins the contract's files and the contract is Signed.
CREATE OR REPLACE FUNCTION public.fn_esign_complete(
  p_envelope_id TEXT, p_file_name TEXT, p_file_path TEXT, p_file_size BIGINT, p_completed_at TIMESTAMPTZ)
RETURNS BOOLEAN AS $$
DECLARE
  e public.docusign_envelopes;
BEGIN
  SELECT * INTO e FROM public.docusign_envelopes WHERE envelope_id = p_envelope_id FOR UPDATE;
  IF NOT FOUND OR e.status NOT IN ('sent', 'delivered', 'signed') THEN
    RETURN FALSE;
  END IF;
  UPDATE public.docusign_envelopes
     SET status = 'completed', completed_at = COALESCE(p_completed_at, now()), vendor_signed_at = COALESCE(vendor_signed_at, p_completed_at)
   WHERE id = e.id;
  INSERT INTO public.contract_files (organization_id, contract_id, file_name, file_path, file_size, uploaded_by)
  VALUES (e.organization_id, e.contract_id, p_file_name, p_file_path, p_file_size, e.sent_by);
  UPDATE public.contracts SET status = 'executed', signed_at = COALESCE(p_completed_at, now())
   WHERE id = e.contract_id AND status = 'draft';
  INSERT INTO public.audit_log (organization_id, action, entity_type, entity_id, details)
  VALUES (e.organization_id, 'contract.signed', 'contract', e.contract_id,
          jsonb_build_object('envelope_id', p_envelope_id, 'provider', e.provider, 'signer', e.signer_email,
                             'vendor', e.vendor_email));
  RETURN TRUE;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Cancels the signing that is out; returns the envelope id so the provider voids it too.
CREATE OR REPLACE FUNCTION public.fn_esign_cancel(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_reason TEXT, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  e public.docusign_envelopes;
BEGIN
  PERFORM public.fn_bid_package_for_edit(p_organization_id, p_project_id, NULL, p_actor);
  SELECT d.* INTO e FROM public.docusign_envelopes d JOIN public.contracts c ON c.id = d.contract_id
   WHERE d.contract_id = p_contract_id AND c.project_id = p_project_id AND d.organization_id = p_organization_id
     AND d.status IN ('sent', 'delivered', 'signed')
   FOR UPDATE OF d;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The contract is not out for signature' USING ERRCODE = 'PT409';
  END IF;
  IF NULLIF(btrim(p_reason), '') IS NULL THEN
    RAISE EXCEPTION 'Say why the signing is cancelled' USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.docusign_envelopes SET status = 'voided', void_reason = btrim(p_reason) WHERE id = e.id;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'contract.signature_cancelled', 'contract', p_contract_id,
          jsonb_build_object('envelope_id', e.envelope_id, 'reason', btrim(p_reason)));
  RETURN jsonb_build_object('envelope_id', e.envelope_id, 'provider', e.provider);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_contract_signers(UUID),
  public.fn_save_contract_signer(UUID, UUID, TEXT, TEXT, TEXT, BOOLEAN, UUID),
  public.fn_contract_signature(UUID), public.fn_esign_prepare(UUID, UUID, UUID, UUID, UUID),
  public.fn_esign_record(UUID, UUID, UUID, UUID, TEXT, TEXT, TEXT, UUID), public.fn_esign_active(UUID),
  public.fn_esign_update(TEXT, TEXT, TIMESTAMPTZ, JSONB), public.fn_esign_complete(TEXT, TEXT, TEXT, BIGINT, TIMESTAMPTZ),
  public.fn_esign_cancel(UUID, UUID, UUID, TEXT, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_contract_signers(UUID),
  public.fn_save_contract_signer(UUID, UUID, TEXT, TEXT, TEXT, BOOLEAN, UUID),
  public.fn_esign_prepare(UUID, UUID, UUID, UUID, UUID),
  public.fn_esign_record(UUID, UUID, UUID, UUID, TEXT, TEXT, TEXT, UUID), public.fn_esign_active(UUID),
  public.fn_esign_update(TEXT, TEXT, TIMESTAMPTZ, JSONB), public.fn_esign_complete(TEXT, TEXT, TEXT, BIGINT, TIMESTAMPTZ),
  public.fn_esign_cancel(UUID, UUID, UUID, TEXT, UUID)
  TO service_role;

COMMIT;
