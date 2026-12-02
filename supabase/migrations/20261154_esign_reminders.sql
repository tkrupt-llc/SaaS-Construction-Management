-- E-signature reminders and expiry, set in Contract defaults and sent with each envelope
-- (DocuSign's own reminders: remind every N days, expire after N days).
BEGIN;

ALTER TABLE public.organization_settings
  ADD COLUMN esign_reminder_days INTEGER NOT NULL DEFAULT 3 CHECK (esign_reminder_days BETWEEN 0 AND 30),
  ADD COLUMN esign_expire_days   INTEGER NOT NULL DEFAULT 120 CHECK (esign_expire_days BETWEEN 1 AND 365);
COMMENT ON COLUMN public.organization_settings.esign_reminder_days IS 'Days between e-signature reminders to whoever has not signed yet; 0 = no reminders.';
COMMENT ON COLUMN public.organization_settings.esign_expire_days IS 'Days after sending when an unsigned envelope expires.';

ALTER TABLE public.docusign_envelopes
  ADD COLUMN reminder_days INTEGER,
  ADD COLUMN expire_days   INTEGER;

DROP FUNCTION public.fn_save_contract_defaults(UUID, NUMERIC, INTEGER, UUID);
CREATE FUNCTION public.fn_save_contract_defaults(
  p_organization_id UUID, p_retention_rate NUMERIC, p_payment_terms_days INTEGER,
  p_reminder_days INTEGER, p_expire_days INTEGER, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'organization.manage');
  UPDATE public.organization_settings
     SET default_retention_rate = p_retention_rate, payment_terms_days = p_payment_terms_days,
         esign_reminder_days = p_reminder_days, esign_expire_days = p_expire_days, updated_by = p_actor
   WHERE organization_id = p_organization_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_contract_signature(p_contract_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object('id', e.id, 'status', e.status, 'provider', e.provider, 'signer_name', e.signer_name,
                            'signer_email', e.signer_email, 'vendor_name', e.vendor_name, 'vendor_email', e.vendor_email,
                            'document_name', e.document_name, 'sent_at', e.sent_at, 'vendor_signed_at', e.vendor_signed_at,
                            'completed_at', e.completed_at, 'void_reason', e.void_reason,
                            'reminder_days', e.reminder_days, 'expire_days', e.expire_days)
    FROM public.docusign_envelopes e WHERE e.contract_id = p_contract_id
   ORDER BY e.created_at DESC LIMIT 1;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_save_contract_defaults(UUID, NUMERIC, INTEGER, INTEGER, INTEGER, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_save_contract_defaults(UUID, NUMERIC, INTEGER, INTEGER, INTEGER, UUID) TO service_role;

COMMIT;
