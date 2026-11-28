-- One-time Housekeeper checkout.
-- The customer's budget is the payable package. The platform fee is an earnings
-- split of that budget, not an amount added on top. Cover stays off.
-- Recurring Housekeeper stays rejected until each selected visit can be scheduled.

BEGIN;

INSERT INTO public.booking_settings (key, value_numeric, description)
VALUES
  (
    'housekeeper_min_visit_major',
    100,
    'Minimum one-time Housekeeper budget, major GHS'
  )
ON CONFLICT (key) DO UPDATE
SET
  description = EXCLUDED.description;

DROP FUNCTION IF EXISTS public.compute_housekeeper_pricing(
  integer, numeric, date, text, integer, text, numeric
);

CREATE FUNCTION public.compute_housekeeper_pricing(
  p_service_id integer,
  p_budget_major numeric,
  p_scheduled_date date,
  p_frequency text,
  p_selected_day_count integer,
  p_visit_length text,
  p_duration_hours numeric
) RETURNS TABLE (
  pricing_version text,
  currency text,
  visit_length text,
  budget_major numeric,
  duration_hours numeric,
  work_rate_ghs_per_hour numeric,
  billable_days integer,
  subtotal_major numeric,
  subtotal_labor_major numeric,
  platform_fee_major numeric,
  booking_cover_major numeric,
  core_amount_minor integer,
  same_day_surcharge_bps integer,
  weekend_surcharge_bps integer,
  recurring_weekly_discount_bps integer,
  recurring_monthly_discount_bps integer,
  same_day_surcharge_minor integer,
  weekend_surcharge_minor integer,
  recurring_discount_minor integer,
  final_amount_minor integer,
  recurring_amount_minor integer,
  first_charge_amount_minor integer,
  discount_rate_bps integer,
  is_same_day boolean,
  is_weekend boolean,
  minimum_duration_hours numeric,
  supplies_option text,
  supplies_allowance_minor integer,
  cleaner_earnings_minor integer
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  c_default_platform_fee_bps constant integer := 1500;
  v_specialty text;
  v_service_active boolean;
  v_frequency text;
  v_visit text;
  v_duration numeric;
  v_min_major numeric;
  v_budget numeric;
  v_payable_minor integer;
  v_platform_bps integer;
  v_platform_fee_major numeric;
  v_settings_platform_raw numeric;
  v_cleaner_earnings_minor integer;
BEGIN
  IF p_scheduled_date IS NULL THEN
    RAISE EXCEPTION 'Choose a start date.';
  END IF;

  SELECT st.specialty_slug, COALESCE(st.active, true)
  INTO v_specialty, v_service_active
  FROM public.service_types st
  WHERE st.id = p_service_id;

  IF NOT FOUND OR v_service_active IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Invalid or inactive service';
  END IF;

  IF v_specialty IS DISTINCT FROM 'housekeeper' THEN
    RAISE EXCEPTION 'Housekeeper checkout applies to Housekeeper only.';
  END IF;

  v_frequency := lower(btrim(COALESCE(p_frequency, '')));
  IF v_frequency <> 'once' THEN
    RAISE EXCEPTION 'Recurring Housekeeper is not available yet. Choose Just once.';
  END IF;

  v_visit := lower(btrim(COALESCE(p_visit_length, '')));
  IF v_visit = 'half_day' THEN
    v_duration := 4;
  ELSIF v_visit IN ('full_day', 'live_in') THEN
    v_duration := 8;
  ELSIF v_visit = 'custom' THEN
    IF p_duration_hours IS NULL
      OR p_duration_hours <> p_duration_hours
      OR p_duration_hours < 1
      OR p_duration_hours > 24 THEN
      RAISE EXCEPTION 'Choose how long you need the housekeeper.';
    END IF;
    v_duration := round(p_duration_hours::numeric, 2);
  ELSE
    RAISE EXCEPTION 'Choose how long you need the housekeeper.';
  END IF;

  SELECT bs.value_numeric INTO v_min_major
  FROM public.booking_settings bs
  WHERE bs.key = 'housekeeper_min_visit_major';
  v_min_major := GREATEST(0, COALESCE(v_min_major, 100));

  IF p_budget_major IS NULL
    OR p_budget_major <> p_budget_major
    OR p_budget_major < v_min_major THEN
    RAISE EXCEPTION 'Enter a budget of at least GH₵%.', v_min_major::integer;
  END IF;

  v_budget := round(p_budget_major::numeric, 2);
  v_payable_minor := round(v_budget * 100)::integer;

  SELECT bs.value_numeric INTO v_settings_platform_raw
  FROM public.booking_settings bs
  WHERE bs.key = 'platform_fee_percentage';

  IF v_settings_platform_raw IS NULL OR v_settings_platform_raw < 0 THEN
    v_platform_bps := c_default_platform_fee_bps;
  ELSIF v_settings_platform_raw <= 100 THEN
    v_platform_bps := round(v_settings_platform_raw * 100)::integer;
  ELSE
    v_platform_bps := round(v_settings_platform_raw)::integer;
  END IF;
  v_platform_bps := GREATEST(0, LEAST(10000, v_platform_bps));

  IF v_platform_bps <= 0 OR v_payable_minor <= 0 THEN
    v_platform_fee_major := 0;
  ELSE
    v_platform_fee_major := (round(v_payable_minor * v_platform_bps / 10000.0) / 100.0)::numeric;
  END IF;

  v_cleaner_earnings_minor := public.cleaner_earnings_subunit_from_booking(
    v_payable_minor,
    v_budget,
    v_platform_fee_major,
    false,
    0,
    v_payable_minor
  );

  RETURN QUERY
  SELECT
    'housekeeper_v1'::text,
    'GHS'::text,
    v_visit,
    v_budget,
    v_duration,
    CASE WHEN v_duration > 0 THEN round((v_budget / v_duration)::numeric, 2) ELSE 0 END,
    1,
    v_budget,
    v_budget,
    v_platform_fee_major,
    0::numeric,
    v_payable_minor,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    v_payable_minor,
    v_payable_minor,
    v_payable_minor,
    0,
    false,
    false,
    v_duration,
    'customer_provided'::text,
    0,
    v_cleaner_earnings_minor;
END;
$$;

COMMENT ON FUNCTION public.compute_housekeeper_pricing(
  integer, numeric, date, text, integer, text, numeric
) IS
  'Authoritative one-time Housekeeper checkout. The customer budget is the payable package. Platform fee is an earnings split, not an add-on.';

DO $$
BEGIN
  EXECUTE 'REVOKE ALL ON FUNCTION public.compute_housekeeper_pricing(integer, numeric, date, text, integer, text, numeric) FROM PUBLIC';
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.compute_housekeeper_pricing(integer, numeric, date, text, integer, text, numeric) TO authenticated';
EXCEPTION
  WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%MPG system roles%' THEN
      RAISE;
    END IF;
    RAISE NOTICE 'skipping housekeeper pricing grants: %', SQLERRM;
END $$;

COMMIT;
