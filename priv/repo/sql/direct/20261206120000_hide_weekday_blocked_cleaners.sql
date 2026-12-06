-- Discovery listed workers who had turned off the booking weekday. The save
-- already refuses those rows (cleaner_weekday_blocks). Keep the existing
-- discovery function and drop those workers from its result.

DO $rename$
BEGIN
  IF to_regprocedure(
    'public.get_available_cleaners_for_booking_core(uuid,date,time without time zone,numeric,double precision,double precision,integer,public.service_category,text[],uuid,uuid,text)'
  ) IS NULL THEN
    ALTER FUNCTION public.get_available_cleaners_for_booking(
      uuid,
      date,
      time without time zone,
      numeric,
      double precision,
      double precision,
      integer,
      public.service_category,
      text[],
      uuid,
      uuid,
      text
    ) RENAME TO get_available_cleaners_for_booking_core;
  END IF;
END
$rename$;

CREATE OR REPLACE FUNCTION public.get_available_cleaners_for_booking(
  p_customer_id uuid,
  p_booking_date date,
  p_start_time time without time zone,
  p_duration_hours numeric,
  p_latitude double precision,
  p_longitude double precision,
  p_max_distance_meters integer,
  p_requested_category public.service_category DEFAULT NULL,
  p_requested_specialty_slugs text[] DEFAULT '{}'::text[],
  p_exclude_booking_id uuid DEFAULT NULL,
  p_selected_cleaner_id uuid DEFAULT NULL,
  p_search_query text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_result jsonb;
  v_day integer;
  v_available jsonb;
  v_selected jsonb;
  v_selected_id uuid;
  v_blocked boolean;
BEGIN
  v_result := public.get_available_cleaners_for_booking_core(
    p_customer_id,
    p_booking_date,
    p_start_time,
    p_duration_hours,
    p_latitude,
    p_longitude,
    p_max_distance_meters,
    p_requested_category,
    p_requested_specialty_slugs,
    p_exclude_booking_id,
    p_selected_cleaner_id,
    p_search_query
  );

  v_day := EXTRACT(DOW FROM p_booking_date)::integer;

  SELECT COALESCE(
    jsonb_agg(listed.elem ORDER BY listed.ordinality),
    '[]'::jsonb
  )
  INTO v_available
  FROM jsonb_array_elements(COALESCE(v_result -> 'available_cleaners', '[]'::jsonb))
    WITH ORDINALITY AS listed(elem, ordinality)
  WHERE (listed.elem ->> 'cleaner_id') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    AND NOT EXISTS (
      SELECT 1
      FROM public.cleaner_weekday_blocks block
      WHERE block.cleaner_id = (listed.elem ->> 'cleaner_id')::uuid
        AND block.day_of_week = v_day
    );

  v_selected := v_result -> 'selected_cleaner';
  IF v_selected IS NOT NULL AND v_selected <> 'null'::jsonb THEN
    v_selected_id := NULLIF(v_selected ->> 'cleaner_id', '')::uuid;
    IF v_selected_id IS NOT NULL THEN
      SELECT EXISTS (
        SELECT 1
        FROM public.cleaner_weekday_blocks block
        WHERE block.cleaner_id = v_selected_id
          AND block.day_of_week = v_day
      )
      INTO v_blocked;

      IF v_blocked THEN
        v_selected := jsonb_set(v_selected, '{available}', 'false'::jsonb, true);
        v_selected := jsonb_set(v_selected, '{reason}', to_jsonb('not_available'::text), true);
      END IF;
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'available_cleaners', COALESCE(v_available, '[]'::jsonb),
    'selected_cleaner', v_selected
  );
END;
$function$;

COMMENT ON FUNCTION public.get_available_cleaners_for_booking(
  uuid,
  date,
  time without time zone,
  numeric,
  double precision,
  double precision,
  integer,
  public.service_category,
  text[],
  uuid,
  uuid,
  text
) IS
  'Booking cleaner search. Workers who turned off the booking weekday are omitted. The inner discovery function is get_available_cleaners_for_booking_core.';

DO $$
BEGIN
  EXECUTE 'REVOKE ALL ON FUNCTION public.get_available_cleaners_for_booking_core(uuid,date,time without time zone,numeric,double precision,double precision,integer,public.service_category,text[],uuid,uuid,text) FROM PUBLIC';
  EXECUTE 'REVOKE ALL ON FUNCTION public.get_available_cleaners_for_booking_core(uuid,date,time without time zone,numeric,double precision,double precision,integer,public.service_category,text[],uuid,uuid,text) FROM authenticated';
  EXECUTE 'REVOKE ALL ON FUNCTION public.get_available_cleaners_for_booking(uuid,date,time without time zone,numeric,double precision,double precision,integer,public.service_category,text[],uuid,uuid,text) FROM PUBLIC';
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.get_available_cleaners_for_booking(uuid,date,time without time zone,numeric,double precision,double precision,integer,public.service_category,text[],uuid,uuid,text) TO authenticated';
EXCEPTION
  WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%MPG system roles%' THEN
      RAISE;
    END IF;
    RAISE NOTICE 'skipping weekday-blocked cleaner grants: %', SQLERRM;
END $$;
