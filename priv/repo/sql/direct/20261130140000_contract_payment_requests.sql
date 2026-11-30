-- Applied by scripts/apply_direct_schema.sh with the rest of priv/repo/sql/direct.
-- One billing payment request per contract month. Reminders use the existing unpaid sequence.

ALTER TABLE public.direct_payment_requests
  ADD COLUMN IF NOT EXISTS contract_id uuid;

ALTER TABLE public.direct_payment_requests
  ADD COLUMN IF NOT EXISTS period_month date;

CREATE UNIQUE INDEX IF NOT EXISTS direct_payment_requests_contract_month_idx
  ON public.direct_payment_requests (contract_id, period_month)
  WHERE contract_id IS NOT NULL;
