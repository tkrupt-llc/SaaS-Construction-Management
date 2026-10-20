-- Organization profile fields required by the Phase 1 API.
-- Safe to apply to an existing v4.6 database.
ALTER TABLE public.organizations
  ADD COLUMN IF NOT EXISTS legal_name VARCHAR(255),
  ADD COLUMN IF NOT EXISTS fiscal_year_start_month SMALLINT NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS locale VARCHAR(35) NOT NULL DEFAULT 'en-US';

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conname = 'organizations_fiscal_year_start_month_check'
       AND conrelid = 'public.organizations'::regclass
  ) THEN
    ALTER TABLE public.organizations
      ADD CONSTRAINT organizations_fiscal_year_start_month_check
      CHECK (fiscal_year_start_month BETWEEN 1 AND 12);
  END IF;
END;
$$;
