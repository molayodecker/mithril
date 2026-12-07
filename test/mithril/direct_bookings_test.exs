defmodule Mithril.DirectBookingsTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Mithril.DirectBookingCancels
  alias Mithril.DirectBookings
  alias Mithril.FamilyCareVisits
  alias Mithril.Repo
  alias Mithril.Stripe.Webhook

  setup do
    :ok = Sandbox.checkout(Repo)
    create_booking_tables!()
    Application.delete_env(:mithril, :paystack_test_refund_result)

    on_exit(fn ->
      Application.delete_env(:mithril, :paystack_test_refund_result)
    end)

    :ok
  end

  test "client self-serve booking is disabled unless the flag is on" do
    customer_id = Ecto.UUID.generate()

    assert {:error, :client_bookings_disabled} =
             DirectBookings.create_customer_booking(customer_id, %{})

    previous = Application.get_env(:mithril, :direct_client_bookings, false)
    Application.put_env(:mithril, :direct_client_bookings, true)

    on_exit(fn ->
      Application.put_env(:mithril, :direct_client_bookings, previous)
    end)

    assert {:error, :invalid_user} = DirectBookings.create_customer_booking("not-a-uuid", %{})
  end

  test "repricing keeps the promotional discount and never charges a negative total" do
    assert DirectBookings.preserve_promotion_charge(10_000, 3_600) == 6_400
    assert DirectBookings.preserve_promotion_charge(2_000, 3_600) == 0
    assert DirectBookings.preserve_promotion_charge(10_000, 0) == 10_000
    assert DirectBookings.preserve_promotion_charge(nil, nil) == 0
  end

  test "client booking create is idempotent for the same customer and intent key" do
    previous = Application.get_env(:mithril, :direct_client_bookings, false)
    Application.put_env(:mithril, :direct_client_bookings, true)

    on_exit(fn ->
      Application.put_env(:mithril, :direct_client_bookings, previous)
    end)

    customer_id = Ecto.UUID.generate()
    cleaner_id = Ecto.UUID.generate()
    idempotency_key = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO public.users (id, email, status)
      VALUES ($1, 'customer@example.com', 'active'),
             ($2, 'cleaner@example.com', 'active')
      """,
      [Ecto.UUID.dump!(customer_id), Ecto.UUID.dump!(cleaner_id)]
    )

    Repo.query!(
      """
      INSERT INTO public.cleaner_data (
        user_id, verified, status, hourly_rate, specialties
      ) VALUES ($1, true, 'active', 50, ARRAY['regular_cleaning'])
      """,
      [Ecto.UUID.dump!(cleaner_id)]
    )

    params = %{
      "serviceId" => 1,
      "cleanerId" => cleaner_id,
      "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 3)),
      "scheduledTime" => "10:00",
      "durationHours" => 3,
      "address" => "Labone, Accra",
      "timezone" => "Africa/Accra",
      "idempotencyKey" => idempotency_key
    }

    assert {:ok, first} = DirectBookings.create_customer_booking(customer_id, params)
    assert {:ok, second} = DirectBookings.create_customer_booking(customer_id, params)
    assert first.id == second.id
    refute Map.has_key?(first, :subscriptionId)
    assert first.amountMinor == second.amountMinor

    assert [[1]] =
             Repo.query!(
               "SELECT count(*) FROM public.bookings WHERE customer_id = $1 AND idempotency_key = $2",
               [Ecto.UUID.dump!(customer_id), idempotency_key]
             ).rows
  end

  test "a future morning start is checked against the on-site visit, not billable crew hours" do
    previous = Application.get_env(:mithril, :direct_client_bookings, false)
    Application.put_env(:mithril, :direct_client_bookings, true)

    on_exit(fn ->
      Application.put_env(:mithril, :direct_client_bookings, previous)
    end)

    Repo.query!(
      "DROP FUNCTION IF EXISTS public.validate_booking_timeslot_24h(text, numeric, date, text)"
    )

    Repo.query!("""
    CREATE FUNCTION public.validate_booking_timeslot_24h(
      text, numeric, date, text
    ) RETURNS boolean
    LANGUAGE sql AS $$ SELECT $2 <= 8 $$
    """)

    customer_id = Ecto.UUID.generate()
    cleaner_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO public.users (id, email, status)
      VALUES ($1, 'customer@example.com', 'active'),
             ($2, 'cleaner@example.com', 'active')
      """,
      [Ecto.UUID.dump!(customer_id), Ecto.UUID.dump!(cleaner_id)]
    )

    Repo.query!(
      """
      INSERT INTO public.cleaner_data (
        user_id, verified, status, hourly_rate, specialties
      ) VALUES ($1, true, 'active', 50, ARRAY['regular_cleaning'])
      """,
      [Ecto.UUID.dump!(cleaner_id)]
    )

    future_date = Date.to_iso8601(Date.add(Date.utc_today(), 7))

    assert {:ok, created} =
             DirectBookings.create_customer_booking(customer_id, %{
               "serviceId" => 1,
               "cleanerId" => cleaner_id,
               "scheduledDate" => future_date,
               "scheduledTime" => "08:00",
               "durationHours" => 8.5,
               "visitDurationHours" => 4,
               "address" => "Labone, Accra",
               "timezone" => "Africa/Accra",
               "idempotencyKey" => Ecto.UUID.generate()
             })

    moved_date = Date.to_iso8601(Date.add(Date.utc_today(), 8))

    assert {:ok, moved} =
             DirectBookings.reschedule(customer_id, created.id, %{
               "scheduledDate" => moved_date,
               "scheduledTime" => "08:00"
             })

    assert moved["scheduledDate"] == moved_date
    assert moved["durationHours"] == 8.5

    assert {:error,
            {:invalid_timeslot,
             "This visit would run past the end of the work day. Choose an earlier start time."}} =
             DirectBookings.create_customer_booking(customer_id, %{
               "serviceId" => 1,
               "cleanerId" => cleaner_id,
               "scheduledDate" => future_date,
               "scheduledTime" => "08:00",
               "durationHours" => 9,
               "address" => "Labone, Accra",
               "timezone" => "Africa/Accra",
               "idempotencyKey" => Ecto.UUID.generate()
             })
  end

  test "a chosen worker is stored as a direct assignment so payment can ask them to accept" do
    previous = Application.get_env(:mithril, :direct_client_bookings, false)
    Application.put_env(:mithril, :direct_client_bookings, true)

    on_exit(fn ->
      Application.put_env(:mithril, :direct_client_bookings, previous)
    end)

    customer_id = Ecto.UUID.generate()
    cleaner_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO public.users (id, email, status)
      VALUES ($1, 'customer@example.com', 'active'),
             ($2, 'cleaner@example.com', 'active')
      """,
      [Ecto.UUID.dump!(customer_id), Ecto.UUID.dump!(cleaner_id)]
    )

    Repo.query!(
      """
      INSERT INTO public.cleaner_data (
        user_id, verified, status, hourly_rate, specialties
      ) VALUES ($1, true, 'active', 50, ARRAY['regular_cleaning'])
      """,
      [Ecto.UUID.dump!(cleaner_id)]
    )

    params = %{
      "serviceId" => 1,
      "cleanerId" => cleaner_id,
      "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 3)),
      "scheduledTime" => "10:00",
      "durationHours" => 3,
      "address" => "Labone, Accra",
      "timezone" => "Africa/Accra",
      "directAssignment" => true
    }

    assert {:ok, created} = DirectBookings.create_customer_booking(customer_id, params)

    assert [[assigned_cleaner]] =
             Repo.query!(
               "SELECT direct_assigned_cleaner_id FROM public.bookings WHERE id = $1",
               [Ecto.UUID.dump!(created.id)]
             ).rows

    assert Ecto.UUID.load!(assigned_cleaner) == cleaner_id

    platform_params =
      params
      |> Map.delete("directAssignment")
      |> Map.put("scheduledTime", "14:00")

    assert {:ok, platform} = DirectBookings.create_customer_booking(customer_id, platform_params)

    assert [[nil]] =
             Repo.query!(
               "SELECT direct_assigned_cleaner_id FROM public.bookings WHERE id = $1",
               [Ecto.UUID.dump!(platform.id)]
             ).rows
  end

  test "turning booking cover off omits the cover charge from the saved price" do
    previous = Application.get_env(:mithril, :direct_client_bookings, false)
    Application.put_env(:mithril, :direct_client_bookings, true)

    on_exit(fn ->
      Application.put_env(:mithril, :direct_client_bookings, previous)
    end)

    customer_id = Ecto.UUID.generate()
    cleaner_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO public.users (id, email, status)
      VALUES ($1, 'customer@example.com', 'active'),
             ($2, 'cleaner@example.com', 'active')
      """,
      [Ecto.UUID.dump!(customer_id), Ecto.UUID.dump!(cleaner_id)]
    )

    Repo.query!(
      """
      INSERT INTO public.cleaner_data (
        user_id, verified, status, hourly_rate, specialties
      ) VALUES ($1, true, 'active', 50, ARRAY['regular_cleaning'])
      """,
      [Ecto.UUID.dump!(cleaner_id)]
    )

    params = %{
      "serviceId" => 1,
      "cleanerId" => cleaner_id,
      "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 3)),
      "scheduledTime" => "10:00",
      "durationHours" => 3,
      "address" => "Labone, Accra",
      "timezone" => "Africa/Accra",
      "includeBookingCover" => false
    }

    assert {:ok, quoted} = DirectBookings.preview_price(params)
    assert quoted["finalAmountMinor"] == 18_850
    assert quoted["bookingCoverMajor"] == 0
    refute Map.has_key?(quoted, "includeBookingCover")

    assert {:ok, created} = DirectBookings.create_customer_booking(customer_id, params)
    assert created.amountMinor == 18_850

    assert [[false, cover_amount]] =
             Repo.query!(
               "SELECT booking_cover, booking_cover_amount FROM public.bookings WHERE id = $1",
               [Ecto.UUID.dump!(created.id)]
             ).rows

    assert Decimal.compare(cover_amount, 0) == :eq

    assert {:error, :invalid_request} =
             DirectBookings.preview_price(Map.put(params, "includeBookingCover", "no"))
  end

  test "family care checkout accepts an afternoon full day when the cleaning workday would reject it" do
    previous = Application.get_env(:mithril, :direct_client_bookings, false)
    Application.put_env(:mithril, :direct_client_bookings, true)

    on_exit(fn ->
      Application.put_env(:mithril, :direct_client_bookings, previous)
    end)

    Repo.query!(
      "DROP FUNCTION IF EXISTS public.validate_booking_timeslot_24h(text, numeric, date, text)"
    )

    Repo.query!("""
    CREATE FUNCTION public.validate_booking_timeslot_24h(
      text, numeric, date, text
    ) RETURNS boolean
    LANGUAGE sql AS $$ SELECT false $$
    """)

    customer_id = Ecto.UUID.generate()
    cleaner_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO public.users (id, email, status)
      VALUES ($1, 'customer@example.com', 'active'),
             ($2, 'cleaner@example.com', 'active')
      """,
      [Ecto.UUID.dump!(customer_id), Ecto.UUID.dump!(cleaner_id)]
    )

    Repo.query!(
      """
      INSERT INTO public.cleaner_data (
        user_id, verified, status, hourly_rate, specialties
      ) VALUES ($1, true, 'active', 50, ARRAY['child_care', 'regular_cleaning'])
      """,
      [Ecto.UUID.dump!(cleaner_id)]
    )

    care_params = %{
      "serviceId" => 2,
      "cleanerId" => cleaner_id,
      "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 3)),
      "scheduledTime" => "12:00",
      "durationHours" => 8,
      "address" => "Labone, Accra",
      "timezone" => "Africa/Accra",
      "includeBookingCover" => false,
      "recurrenceInterval" => "weekly",
      "familyCare" => %{
        "carePackage" => "full_day",
        "childCount" => 1,
        "frequency" => "weekly",
        "selectedDayCount" => 3,
        "weekdays" => ["mon", "tue", "wed"]
      }
    }

    assert {:ok, created} = DirectBookings.create_customer_booking(customer_id, care_params)
    assert created.subscriptionId

    cleaning_params = %{
      "serviceId" => 1,
      "cleanerId" => cleaner_id,
      "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 4)),
      "scheduledTime" => "12:00",
      "durationHours" => 8,
      "address" => "Labone, Accra",
      "timezone" => "Africa/Accra"
    }

    assert {:error, {:invalid_timeslot, message}} =
             DirectBookings.create_customer_booking(customer_id, cleaning_params)

    assert message =~ "past the end of the work day"
  end

  test "one-time pet sitting checkout stores the list price when the cleaning workday would reject it" do
    previous = Application.get_env(:mithril, :direct_client_bookings, false)
    Application.put_env(:mithril, :direct_client_bookings, true)

    on_exit(fn ->
      Application.put_env(:mithril, :direct_client_bookings, previous)
    end)

    Repo.query!(
      "DROP FUNCTION IF EXISTS public.validate_booking_timeslot_24h(text, numeric, date, text)"
    )

    Repo.query!("""
    CREATE FUNCTION public.validate_booking_timeslot_24h(
      text, numeric, date, text
    ) RETURNS boolean
    LANGUAGE sql AS $$ SELECT false $$
    """)

    Repo.query!("""
    CREATE FUNCTION public.compute_pet_care_pricing(
      p_service_id integer,
      p_care_package text,
      p_pet_count integer,
      p_scheduled_date date,
      p_frequency text,
      p_custom_visit_major numeric DEFAULT NULL,
      p_selected_day_count integer DEFAULT NULL,
      p_extra_attention boolean DEFAULT false,
      p_medication_required boolean DEFAULT false
    ) RETURNS TABLE (
      pricing_version text,
      currency text,
      care_package text,
      pet_count integer,
      duration_hours numeric,
      work_rate_ghs_per_hour numeric,
      base_visit_major numeric,
      extras_surcharge_visit_major numeric,
      visit_major numeric,
      billable_days integer,
      subtotal_major numeric,
      frequency_discount_bps integer,
      frequency_discount_major numeric,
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
      cleaner_earnings_minor integer
    )
    LANGUAGE sql AS $$
      SELECT
        'pet_care_v1',
        'GHS',
        p_care_package,
        p_pet_count,
        12::numeric,
        16.67::numeric,
        200::numeric,
        0::numeric,
        200::numeric,
        1,
        200::numeric,
        0,
        0::numeric,
        200::numeric,
        30::numeric,
        0::numeric,
        20000,
        0,
        0,
        500,
        1000,
        0,
        0,
        0,
        20000,
        20000,
        20000,
        0,
        false,
        false,
        12::numeric,
        17000
    $$
    """)

    customer_id = Ecto.UUID.generate()
    cleaner_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO public.users (id, email, status)
      VALUES ($1, 'pet-customer@example.com', 'active'),
             ($2, 'pet-cleaner@example.com', 'active')
      """,
      [Ecto.UUID.dump!(customer_id), Ecto.UUID.dump!(cleaner_id)]
    )

    Repo.query!(
      "INSERT INTO public.service_types (id, name, specialty_slug) VALUES (4, 'Pet Sitting', 'pet_sitting')"
    )

    Repo.query!(
      """
      INSERT INTO public.cleaner_data (
        user_id, verified, status, hourly_rate, specialties
      ) VALUES ($1, true, 'active', 50, ARRAY['pet_sitting', 'regular_cleaning'])
      """,
      [Ecto.UUID.dump!(cleaner_id)]
    )

    params = %{
      "serviceId" => 4,
      "cleanerId" => cleaner_id,
      "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 3)),
      "scheduledTime" => "12:00",
      "durationHours" => 12,
      "address" => "Teshie, Accra",
      "timezone" => "Africa/Accra",
      "includeBookingCover" => false,
      "idempotencyKey" => "pet-sitting-once-1",
      "petCare" => %{
        "carePackage" => "overnight",
        "petCount" => 1,
        "frequency" => "once",
        "selectedDayCount" => 1,
        "extraAttention" => false,
        "medicationRequired" => false
      }
    }

    assert {:ok, created} = DirectBookings.create_customer_booking(customer_id, params)
    assert created.amountMinor == 20_000
    refute Map.has_key?(created, :subscriptionId)

    assert [[duration, version]] =
             Repo.query!(
               "SELECT duration_hours, pricing_version FROM public.bookings WHERE id = $1",
               [Ecto.UUID.dump!(created.id)]
             ).rows

    assert Decimal.compare(duration, 12) == :eq
    assert version == "pet_care_v1"
  end

  test "one-time housekeeper checkout stores the customer budget and visit length" do
    previous = Application.get_env(:mithril, :direct_client_bookings, false)
    Application.put_env(:mithril, :direct_client_bookings, true)

    on_exit(fn ->
      Application.put_env(:mithril, :direct_client_bookings, previous)
    end)

    assert {:error,
            {:invalid_request, "Recurring Housekeeper is not available yet. Choose Just once."}} =
             DirectBookings.create_customer_booking(Ecto.UUID.generate(), %{
               "serviceId" => 34,
               "cleanerId" => Ecto.UUID.generate(),
               "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 3)),
               "scheduledTime" => "09:00",
               "durationHours" => 8,
               "address" => "East Legon, Accra",
               "timezone" => "Africa/Accra",
               "recurrenceInterval" => "weekly",
               "housekeeper" => %{
                 "budgetMajor" => 150,
                 "frequency" => "once",
                 "visitLength" => "full_day"
               }
             })

    Repo.query!(
      "DROP FUNCTION IF EXISTS public.validate_booking_timeslot_24h(text, numeric, date, text)"
    )

    Repo.query!("""
    CREATE FUNCTION public.validate_booking_timeslot_24h(
      text, numeric, date, text
    ) RETURNS boolean
    LANGUAGE sql AS $$ SELECT false $$
    """)

    Repo.query!("""
    DROP FUNCTION IF EXISTS public.compute_housekeeper_pricing(
      integer, numeric, date, text, integer, text, numeric
    )
    """)

    Repo.query!("""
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
      same_day_surcharge_minor integer,
      weekend_surcharge_minor integer,
      recurring_discount_minor integer,
      final_amount_minor integer,
      recurring_amount_minor integer,
      first_charge_amount_minor integer,
      discount_rate_bps integer,
      is_same_day boolean,
      is_weekend boolean,
      supplies_option text,
      supplies_allowance_minor integer,
      cleaner_earnings_minor integer
    )
    LANGUAGE sql AS $$
      SELECT
        'housekeeper_v1',
        'GHS',
        p_visit_length,
        150::numeric,
        8::numeric,
        18.75::numeric,
        1,
        150::numeric,
        150::numeric,
        22.5::numeric,
        0::numeric,
        15000,
        0,
        0,
        0,
        15000,
        15000,
        15000,
        0,
        false,
        false,
        'customer_provided',
        0,
        12750
    $$
    """)

    customer_id = Ecto.UUID.generate()
    cleaner_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO public.users (id, email, status)
      VALUES ($1, 'housekeeper-customer@example.com', 'active'),
             ($2, 'housekeeper-cleaner@example.com', 'active')
      """,
      [Ecto.UUID.dump!(customer_id), Ecto.UUID.dump!(cleaner_id)]
    )

    Repo.query!(
      "INSERT INTO public.service_types (id, name, specialty_slug) VALUES (34, 'Housekeeper', 'housekeeper')"
    )

    Repo.query!(
      """
      INSERT INTO public.cleaner_data (
        user_id, verified, status, hourly_rate, specialties
      ) VALUES ($1, true, 'active', 50, ARRAY['housekeeper'])
      """,
      [Ecto.UUID.dump!(cleaner_id)]
    )

    params = %{
      "serviceId" => 34,
      "cleanerId" => cleaner_id,
      "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 3)),
      "scheduledTime" => "09:00",
      "durationHours" => 8,
      "address" => "East Legon, Accra",
      "timezone" => "Africa/Accra",
      "includeBookingCover" => false,
      "idempotencyKey" => "housekeeper-once-1",
      "specialInstructions" => "Budget: GH₵150\nVisit: Full day",
      "housekeeper" => %{
        "budgetMajor" => 150,
        "frequency" => "once",
        "visitLength" => "full_day",
        "selectedDayCount" => nil,
        "durationHours" => nil
      }
    }

    assert {:ok, created} = DirectBookings.create_customer_booking(customer_id, params)
    assert created.amountMinor == 15_000
    refute Map.has_key?(created, :subscriptionId)

    assert [[duration, version, amount, instructions]] =
             Repo.query!(
               """
               SELECT duration_hours, pricing_version, final_amount_minor, special_instructions
               FROM public.bookings
               WHERE id = $1
               """,
               [Ecto.UUID.dump!(created.id)]
             ).rows

    assert Decimal.compare(duration, 8) == :eq
    assert version == "housekeeper_v1"
    assert amount == 15_000
    assert instructions =~ "Budget: GH₵150"
  end

  test "family care checkout stores the day-rate price and the visit notes" do
    previous = Application.get_env(:mithril, :direct_client_bookings, false)
    Application.put_env(:mithril, :direct_client_bookings, true)

    on_exit(fn ->
      Application.put_env(:mithril, :direct_client_bookings, previous)
    end)

    customer_id = Ecto.UUID.generate()
    cleaner_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO public.users (id, email, status)
      VALUES ($1, 'customer@example.com', 'active'),
             ($2, 'cleaner@example.com', 'active')
      """,
      [Ecto.UUID.dump!(customer_id), Ecto.UUID.dump!(cleaner_id)]
    )

    Repo.query!(
      """
      INSERT INTO public.cleaner_data (
        user_id, verified, status, hourly_rate, specialties
      ) VALUES ($1, true, 'active', 50, ARRAY['child_care', 'regular_cleaning'])
      """,
      [Ecto.UUID.dump!(cleaner_id)]
    )

    params = %{
      "serviceId" => 2,
      "cleanerId" => cleaner_id,
      "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 3)),
      "scheduledTime" => "14:00",
      "durationHours" => 3,
      "address" => "Labone, Accra",
      "specialInstructions" => "Care recipients: 1 child\nArrangement: Live-out",
      "timezone" => "Africa/Accra",
      "includeBookingCover" => false,
      "familyCare" => %{
        "carePackage" => "half_day",
        "childCount" => 1,
        "frequency" => "once"
      }
    }

    assert {:error, :invalid_request} =
             DirectBookings.preview_price(Map.delete(params, "familyCare"))

    assert {:error, :invalid_request} =
             DirectBookings.create_customer_booking(customer_id, Map.delete(params, "familyCare"))

    assert {:error, :invalid_request} =
             DirectBookings.preview_price(Map.put(params, "serviceId", 1))

    assert {:ok, preview} = DirectBookings.preview_price(params)
    assert preview["pricingVersion"] == "family_care_v1"
    assert preview["durationHours"] == 4

    assert {:ok, created} = DirectBookings.create_customer_booking(customer_id, params)
    assert created.amountMinor == 10_000
    assert created.amountMinor == preview["finalAmountMinor"]

    assert [[false, cover_amount, duration_hours, notes, "family_care_v1"]] =
             Repo.query!(
               """
               SELECT booking_cover, booking_cover_amount, duration_hours,
                      special_instructions, pricing_version
               FROM public.bookings WHERE id = $1
               """,
               [Ecto.UUID.dump!(created.id)]
             ).rows

    assert Decimal.compare(cover_amount, 0) == :eq
    assert Decimal.compare(duration_hours, 4) == :eq
    assert notes =~ "1 child"
    assert notes =~ "Live-out"

    assert {:ok, rescheduled} =
             DirectBookings.reschedule(customer_id, created.id, %{
               "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 5)),
               "scheduledTime" => "14:00",
               "durationHours" => 8
             })

    assert rescheduled["amountMinor"] == 10_000

    assert [[duration_hours, duration_final]] =
             Repo.query!(
               "SELECT duration_hours, duration_final FROM public.bookings WHERE id = $1",
               [Ecto.UUID.dump!(created.id)]
             ).rows

    assert Decimal.compare(duration_hours, 4) == :eq
    assert Decimal.compare(duration_final, 4) == :eq

    one_day_week =
      params
      |> Map.put("scheduledDate", Date.to_iso8601(Date.add(Date.utc_today(), 10)))
      |> put_in(["familyCare", "frequency"], "weekly")
      |> put_in(["familyCare", "selectedDayCount"], 1)
      |> Map.put("recurrenceInterval", "weekly")

    assert {:ok, one_day} = DirectBookings.create_customer_booking(customer_id, one_day_week)
    assert one_day.amountMinor == 10_000
    assert one_day.subscriptionId

    assert [[1]] =
             Repo.query!(
               "SELECT count(*) FROM public.bookings WHERE subscription_id = $1",
               [Ecto.UUID.dump!(one_day.subscriptionId)]
             ).rows

    zero_days =
      params
      |> Map.put("scheduledDate", Date.to_iso8601(Date.add(Date.utc_today(), 11)))
      |> put_in(["familyCare", "selectedDayCount"], 0)

    assert {:ok, zero_day_visit} = DirectBookings.create_customer_booking(customer_id, zero_days)
    assert zero_day_visit.amountMinor == 10_000

    for invalid <- [
          put_in(params, ["familyCare", "frequency"], "weekly"),
          put_in(params, ["familyCare", "frequency"], "monthly"),
          put_in(params, ["familyCare"], %{
            "carePackage" => "half_day",
            "childCount" => 1,
            "frequency" => "custom",
            "selectedDayCount" => 2
          }),
          Map.put(params, "recurrenceInterval", "weekly")
        ] do
      assert {:error, {:invalid_request, message}} = DirectBookings.preview_price(invalid)
      assert message =~ "Choose one visit"

      assert {:error, {:invalid_request, message}} =
               DirectBookings.create_customer_booking(customer_id, invalid)

      assert message =~ "Choose one visit"
    end

    assert {:error, :invalid_request} =
             DirectBookings.create_customer_booking(
               customer_id,
               Map.put(params, "familyCare", %{"carePackage" => "overnight"})
             )
  end

  test "monthly family care charges the package fee and creates one visit per weekday" do
    previous = Application.get_env(:mithril, :direct_client_bookings, false)
    Application.put_env(:mithril, :direct_client_bookings, true)

    on_exit(fn ->
      Application.put_env(:mithril, :direct_client_bookings, previous)
    end)

    customer_id = Ecto.UUID.generate()
    cleaner_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO public.users (id, email, status)
      VALUES ($1, 'customer@example.com', 'active'),
             ($2, 'cleaner@example.com', 'active')
      """,
      [Ecto.UUID.dump!(customer_id), Ecto.UUID.dump!(cleaner_id)]
    )

    Repo.query!(
      """
      INSERT INTO public.cleaner_data (
        user_id, verified, status, hourly_rate, specialties
      ) VALUES ($1, true, 'active', 50, ARRAY['child_care', 'senior_care'])
      """,
      [Ecto.UUID.dump!(cleaner_id)]
    )

    for {service_id, package, amount_minor} <- [
          {2, "half_day", 170_000},
          {2, "full_day", 250_000},
          {2, "experienced", 300_000},
          {3, "half_day", 200_000},
          {3, "full_day", 300_000}
        ] do
      assert {:ok, quoted} =
               DirectBookings.preview_price(
                 monthly_family_care_params(cleaner_id, service_id, package, ~D[2027-02-01])
               )

      assert quoted["finalAmountMinor"] == amount_minor
      assert quoted["recurringAmountMinor"] == amount_minor
      assert quoted["firstChargeAmountMinor"] == amount_minor
      assert quoted["billableDays"] == 20
      assert quoted["discountRateBps"] == 0
    end

    full_day = monthly_family_care_params(cleaner_id, 2, "full_day", ~D[2027-02-01])
    assert {:ok, february} = DirectBookings.create_customer_booking(customer_id, full_day)
    assert february.amountMinor == 250_000

    assert {:ok, replayed} = DirectBookings.create_customer_booking(customer_id, full_day)
    assert replayed.id == february.id
    assert visit_count(february.subscriptionId) == 1

    assert :ok = FamilyCareVisits.settle(february.id)
    assert visit_count(february.subscriptionId) == 20
    assert charged_visit_count(february.subscriptionId, 250_000) == 1
    assert :ok = FamilyCareVisits.settle(february.id)
    assert visit_count(february.subscriptionId) == 20

    march = monthly_family_care_params(cleaner_id, 2, "full_day", ~D[2027-03-01])
    assert {:ok, quoted_march} = DirectBookings.preview_price(march)
    assert quoted_march["finalAmountMinor"] == 250_000
    assert quoted_march["billableDays"] == 23
    assert {:ok, march_booking} = DirectBookings.create_customer_booking(customer_id, march)
    assert :ok = FamilyCareVisits.settle(march_booking.id)
    assert visit_count(march_booking.subscriptionId) == 23
    assert charged_visit_count(march_booking.subscriptionId, 250_000) == 1

    experienced = monthly_family_care_params(cleaner_id, 2, "experienced", ~D[2027-02-01])

    assert {:ok, experienced_booking} =
             DirectBookings.create_customer_booking(customer_id, experienced)

    assert experienced_booking.amountMinor == 300_000

    assert [[300_000, 300_000, "monthly"]] =
             Repo.query!(
               """
               SELECT recurring_amount_minor, first_charge_amount_minor,
                      family_care_schedule->>'frequency'
               FROM public.subscriptions
               WHERE id = $1
               """,
               [Ecto.UUID.dump!(experienced_booking.subscriptionId)]
             ).rows

    assert :ok = FamilyCareVisits.settle(experienced_booking.id)
    assert visit_count(experienced_booking.subscriptionId) == 20

    %{rows: [[renewal_id]]} =
      Repo.query!(
        """
        INSERT INTO public.bookings (
          customer_id, cleaner_id, service_id, title, scheduled_date, scheduled_time,
          duration_hours, address, total_price, final_amount_minor, core_amount_minor,
          currency, status, payment_status, reference, subscription_id, pricing_version,
          timezone, idempotency_key, recurrence_interval
        )
        SELECT customer_id, cleaner_id, service_id, title, '2027-03-01'::date, scheduled_time,
               duration_hours, address, final_amount_minor, final_amount_minor, final_amount_minor,
               currency, 'confirmed', 'paid', 'MGR-experienced-20270301', subscription_id,
               pricing_version, timezone, 'MGR-experienced-20270301', recurrence_interval
        FROM public.bookings
        WHERE id = $1
        RETURNING id::text
        """,
        [Ecto.UUID.dump!(experienced_booking.id)]
      )

    assert :ok = FamilyCareVisits.settle(renewal_id)
    assert period_visit_count(experienced_booking.subscriptionId, ~D[2027-03-01]) == 23
    assert :ok = FamilyCareVisits.settle(renewal_id)
    assert period_visit_count(experienced_booking.subscriptionId, ~D[2027-03-01]) == 23
    assert charged_visit_count(experienced_booking.subscriptionId, 300_000) == 2
    assert visit_count(experienced_booking.subscriptionId) == 43
  end

  defp monthly_family_care_params(cleaner_id, service_id, package, date) do
    %{
      "serviceId" => service_id,
      "cleanerId" => cleaner_id,
      "scheduledDate" => Date.to_iso8601(date),
      "scheduledTime" => "14:00",
      "durationHours" => 8,
      "address" => "Labone, Accra",
      "timezone" => "Africa/Accra",
      "includeBookingCover" => false,
      "recurrenceInterval" => "monthly",
      "idempotencyKey" => "family-care-#{service_id}-#{package}-#{Date.to_iso8601(date)}",
      "familyCare" => %{
        "carePackage" => package,
        "childCount" => 1,
        "frequency" => "monthly",
        "weekdays" => []
      }
    }
  end

  defp visit_count(subscription_id) do
    [[count]] =
      Repo.query!(
        "SELECT count(*) FROM public.bookings WHERE subscription_id = $1 AND status <> 'cancelled'",
        [Ecto.UUID.dump!(subscription_id)]
      ).rows

    count
  end

  defp period_visit_count(subscription_id, period_start) do
    [[count]] =
      Repo.query!(
        """
        SELECT count(*)
        FROM public.bookings
        WHERE subscription_id = $1
          AND billing_period_start = $2
          AND status <> 'cancelled'
        """,
        [Ecto.UUID.dump!(subscription_id), period_start]
      ).rows

    count
  end

  defp charged_visit_count(subscription_id, amount_minor) do
    [[count]] =
      Repo.query!(
        """
        SELECT count(*)
        FROM public.bookings
        WHERE subscription_id = $1
          AND final_amount_minor = $2
          AND covered_by_booking_id IS NULL
        """,
        [Ecto.UUID.dump!(subscription_id), amount_minor]
      ).rows

    count
  end

  test "recurring checkout creates one pending subscription for each Paystack interval" do
    previous = Application.get_env(:mithril, :direct_client_bookings, false)
    Application.put_env(:mithril, :direct_client_bookings, true)

    on_exit(fn ->
      Application.put_env(:mithril, :direct_client_bookings, previous)
    end)

    customer_id = Ecto.UUID.generate()
    cleaner_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO public.users (id, email, status)
      VALUES ($1, 'customer@example.com', 'active'),
             ($2, 'cleaner@example.com', 'active')
      """,
      [Ecto.UUID.dump!(customer_id), Ecto.UUID.dump!(cleaner_id)]
    )

    Repo.query!(
      """
      INSERT INTO public.cleaner_data (
        user_id, verified, status, hourly_rate, specialties
      ) VALUES ($1, true, 'active', 50, ARRAY['regular_cleaning'])
      """,
      [Ecto.UUID.dump!(cleaner_id)]
    )

    for interval <- ~w(daily weekly monthly quarterly annually) do
      params = %{
        "serviceId" => 1,
        "cleanerId" => cleaner_id,
        "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 4)),
        "scheduledTime" => "10:00",
        "durationHours" => 3,
        "address" => "Labone, Accra",
        "timezone" => "Africa/Accra",
        "idempotencyKey" => "recurring-#{interval}-#{Ecto.UUID.generate()}",
        "recurrenceInterval" => interval
      }

      assert {:ok, created} = DirectBookings.create_customer_booking(customer_id, params)
      assert created.subscriptionId =~ ~r/^[0-9a-f-]{36}$/

      assert {:ok, retried} = DirectBookings.create_customer_booking(customer_id, params)
      assert retried.id == created.id
      assert retried.subscriptionId == created.subscriptionId

      assert [[^interval, "pending", "paystack_plan", ^interval, scheduled_date, scheduled_date]] =
               Repo.query!(
                 """
                 SELECT recurrence_interval, status, billing_mode, paystack_plan_interval,
                        next_occurrence_date, recurrence_anchor_date
                 FROM public.subscriptions
                 WHERE id = $1::uuid
                 """,
                 [Ecto.UUID.dump!(created.subscriptionId)]
               ).rows

      assert scheduled_date == Date.add(Date.utc_today(), 4)

      assert [[booking_interval, booking_subscription_id]] =
               Repo.query!(
                 """
                 SELECT recurrence_interval, subscription_id::text
                 FROM public.bookings
                 WHERE id = $1::uuid
                 """,
                 [Ecto.UUID.dump!(created.id)]
               ).rows

      assert booking_interval == interval
      assert booking_subscription_id == created.subscriptionId
    end

    assert [[5]] =
             Repo.query!("SELECT count(*) FROM public.subscriptions", []).rows

    for rejected <- ["hourly", "bi-weekly", "bi_weekly"] do
      assert {:error, :invalid_request} =
               DirectBookings.create_customer_booking(customer_id, %{
                 "serviceId" => 1,
                 "cleanerId" => cleaner_id,
                 "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 4)),
                 "scheduledTime" => "10:00",
                 "durationHours" => 3,
                 "address" => "Labone, Accra",
                 "recurrenceInterval" => rejected
               })
    end
  end

  test "stores third-party contact, property, and access details on the booking" do
    previous = Application.get_env(:mithril, :direct_client_bookings, false)
    Application.put_env(:mithril, :direct_client_bookings, true)

    on_exit(fn ->
      Application.put_env(:mithril, :direct_client_bookings, previous)
    end)

    customer_id = Ecto.UUID.generate()
    cleaner_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO public.users (id, email, status)
      VALUES ($1, 'customer-visit@example.com', 'active'),
             ($2, 'cleaner-visit@example.com', 'active')
      """,
      [Ecto.UUID.dump!(customer_id), Ecto.UUID.dump!(cleaner_id)]
    )

    Repo.query!(
      """
      INSERT INTO public.cleaner_data (
        user_id, verified, status, hourly_rate, specialties
      ) VALUES ($1, true, 'active', 50, ARRAY['regular_cleaning'])
      """,
      [Ecto.UUID.dump!(cleaner_id)]
    )

    property_id = Ecto.UUID.generate()
    visit_date = Date.add(Date.utc_today(), 5)
    checkout_at = "#{Date.to_iso8601(visit_date)}T08:00:00Z"
    checkin_at = "#{Date.to_iso8601(visit_date)}T15:00:00Z"

    Repo.query!(
      "INSERT INTO public.properties (id, customer_id) VALUES ($1, $2)",
      [Ecto.UUID.dump!(property_id), Ecto.UUID.dump!(customer_id)]
    )

    assert {:ok, with_access} =
             DirectBookings.create_customer_booking(customer_id, %{
               "serviceId" => 1,
               "cleanerId" => cleaner_id,
               "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 5)),
               "scheduledTime" => "11:00",
               "durationHours" => 3,
               "address" => "Labone, Accra",
               "timezone" => "Africa/Accra",
               "idempotencyKey" => "visit-details-#{Ecto.UUID.generate()}",
               "bookingForSelf" => false,
               "siteContactName" => "Ama Mensah",
               "siteContactPhone" => "+233200000001",
               "siteContactRelationship" => "Tenant",
               "propertyType" => "residential",
               "occupantPresent" => true,
               "requiresKeyOrAccessCode" => true,
               "accessInstructions" => "Lockbox by the gate",
               "customerContactPhone" => "+233200000002",
               "turnoverGuestCheckoutAt" => checkout_at,
               "turnoverNextCheckInAt" => checkin_at,
               "turnoverLinenHandling" => "replace_no_wash",
               "turnoverRestockingNotes" => "Coffee and towels",
               "turnoverSource" => "airbnb_ical",
               "propertyId" => property_id
             })

    refute Map.has_key?(with_access, :subscriptionId)

    assert [
             [
               false,
               "Ama Mensah",
               "+233200000001",
               "Tenant",
               "residential",
               true,
               true,
               "Lockbox by the gate",
               "+233200000002",
               ^checkout_at,
               ^checkin_at,
               "replace_no_wash",
               "Coffee and towels",
               "airbnb_ical",
               ^property_id
             ]
           ] =
             Repo.query!(
               """
               SELECT booking_for_self, site_contact_name, site_contact_phone,
                      site_contact_relationship, property_type, occupant_present,
                      requires_key_or_access_code, access_instructions, customer_contact_phone,
                      to_char(turnover_guest_checkout_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
                      to_char(turnover_next_checkin_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
                      turnover_linen_handling, turnover_restocking_notes, turnover_source,
                      property_id::text
               FROM public.bookings
               WHERE id = $1::uuid
               """,
               [Ecto.UUID.dump!(with_access.id)]
             ).rows
  end

  test "lists only the signed-in customer's bookings, newest first" do
    customer_id = Ecto.UUID.generate()
    other_id = Ecto.UUID.generate()
    older = insert_booking!(customer_id, ~D[2026-09-10], ~T[09:00:00], "scheduled")
    newer = insert_booking!(customer_id, ~D[2026-09-20], ~T[14:00:00], "pending")
    _other = insert_booking!(other_id, ~D[2026-09-22], ~T[08:00:00], "scheduled")

    assert {:ok, bookings} = DirectBookings.list_bookings(customer_id)
    assert Enum.map(bookings, & &1["id"]) == [newer, older]
    assert hd(bookings)["serviceName"] == "Regular Cleaning"
    assert hd(bookings)["amountMinor"] == 19_350
    assert hd(bookings)["currency"] == "GHS"
  end

  test "returns an empty list when the customer has no bookings" do
    assert {:ok, []} = DirectBookings.list_bookings(Ecto.UUID.generate())
  end

  describe "replace_unpaid_booking/3" do
    setup do
      previous = Application.get_env(:mithril, :direct_client_bookings, false)
      Application.put_env(:mithril, :direct_client_bookings, true)

      on_exit(fn ->
        Application.put_env(:mithril, :direct_client_bookings, previous)
      end)

      :ok
    end

    test "is disabled unless the direct client bookings flag is on" do
      Application.put_env(:mithril, :direct_client_bookings, false)

      customer_id = Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending")

      assert {:error, :client_bookings_disabled} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(Ecto.UUID.generate())
               )
    end

    test "returns not_found for an invalid customer id" do
      booking_id = Ecto.UUID.generate()

      assert {:error, :not_found} =
               DirectBookings.replace_unpaid_booking(
                 "not-a-uuid",
                 booking_id,
                 replacement_params(Ecto.UUID.generate())
               )
    end

    test "returns not_found for an invalid booking id" do
      customer_id = Ecto.UUID.generate()

      assert {:error, :not_found} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 "not-a-uuid",
                 replacement_params(Ecto.UUID.generate())
               )
    end

    test "returns not_found when the booking belongs to another customer" do
      owner_id = Ecto.UUID.generate()
      other_id = Ecto.UUID.generate()

      booking_id =
        insert_booking!(owner_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending")

      assert {:error, :not_found} =
               DirectBookings.replace_unpaid_booking(
                 other_id,
                 booking_id,
                 replacement_params(Ecto.UUID.generate())
               )
    end

    test "returns not_found when the booking id does not exist" do
      customer_id = Ecto.UUID.generate()

      assert {:error, :not_found} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 Ecto.UUID.generate(),
                 replacement_params(Ecto.UUID.generate())
               )
    end

    test "requires a non-empty idempotency key" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending")

      insert_cleaner!(cleaner_id)

      params =
        replacement_params(cleaner_id)
        |> Map.delete("idempotencyKey")

      assert {:error, :invalid_idempotency_key} =
               DirectBookings.replace_unpaid_booking(customer_id, booking_id, params)
    end

    test "returns invalid_request for malformed replacement input" do
      customer_id = Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending")

      assert {:error, :invalid_request} =
               DirectBookings.replace_unpaid_booking(customer_id, booking_id, %{
                 "idempotencyKey" => "edit-" <> Ecto.UUID.generate()
               })
    end

    test "atomically replaces an unpaid one-off booking and recovers the same result" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()
      key = "edit-" <> Ecto.UUID.generate()

      old_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending")

      insert_cleaner!(cleaner_id)

      params =
        replacement_params(cleaner_id,
          scheduledDate: Date.to_iso8601(Date.add(Date.utc_today(), 4)),
          scheduledTime: "11:00",
          address: "Airport Residential, Accra",
          specialInstructions: "Bring shoe covers",
          idempotencyKey: key
        )

      assert {:ok, first} = DirectBookings.replace_unpaid_booking(customer_id, old_id, params)
      refute first.id == old_id

      assert [["cancelled", "pending"]] =
               Repo.query!(
                 "SELECT status, payment_status FROM public.bookings WHERE id = $1",
                 [Ecto.UUID.dump!(old_id)]
               ).rows

      assert [["pending", "pending", "Airport Residential, Accra"]] =
               Repo.query!(
                 "SELECT status, payment_status, address FROM public.bookings WHERE id = $1",
                 [Ecto.UUID.dump!(first.id)]
               ).rows

      assert {:ok, retry} = DirectBookings.replace_unpaid_booking(customer_id, old_id, params)
      assert retry.id == first.id

      Repo.query!(
        "UPDATE public.bookings SET payment_status = 'paid', status = 'confirmed' WHERE id = $1",
        [Ecto.UUID.dump!(first.id)]
      )

      assert {:ok, paid_retry} =
               DirectBookings.replace_unpaid_booking(customer_id, old_id, params)

      assert paid_retry.id == first.id
      assert paid_retry.paymentStatus == "paid"
    end

    test "persists legacy booking metadata on replacement" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()

      old_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending")

      Repo.query!(
        """
        UPDATE public.bookings
        SET home_size = '2 bed, 1 bath',
            extra_task_ids = ARRAY['oven']::text[],
            duration_adjustment = 1,
            booking_source = 'cleaner_direct_link'
        WHERE id = $1
        """,
        [Ecto.UUID.dump!(old_id)]
      )

      insert_cleaner!(cleaner_id)

      params =
        replacement_params(cleaner_id,
          homeSize: "3 bed, 2 bath",
          extraTaskIds: ["fridge"],
          durationAdjustment: 1.5,
          bookingSource: "cleaner_direct_link"
        )

      assert {:ok, replacement} =
               DirectBookings.replace_unpaid_booking(customer_id, old_id, params)

      assert [["3 bed, 2 bath", ["fridge"], adjustment, "cleaner_direct_link"]] =
               Repo.query!(
                 """
                 SELECT home_size, extra_task_ids, duration_adjustment, booking_source
                 FROM public.bookings
                 WHERE id = $1
                 """,
                 [Ecto.UUID.dump!(replacement.id)]
               ).rows

      assert Decimal.equal?(adjustment, Decimal.new("1.5"))
    end

    test "replaces a confirmed but still unpaid booking" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()

      old_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "confirmed")

      insert_cleaner!(cleaner_id)

      assert {:ok, replacement} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 old_id,
                 replacement_params(cleaner_id)
               )

      assert replacement.status == "pending"
      assert replacement.paymentStatus == "pending"

      assert [["cancelled"]] =
               Repo.query!(
                 "SELECT status FROM public.bookings WHERE id = $1",
                 [Ecto.UUID.dump!(old_id)]
               ).rows
    end

    test "atomic unpaid replacement refuses a paid original without side effects" do
      customer_id = Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending",
          payment_status: "paid",
          reference: "T_replace_guard_paid"
        )

      assert {:error, :already_paid} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(Ecto.UUID.generate())
               )

      assert [["pending", "paid", "T_replace_guard_paid"]] =
               Repo.query!(
                 "SELECT status, payment_status, reference FROM public.bookings WHERE id = $1",
                 [Ecto.UUID.dump!(booking_id)]
               ).rows

      assert [[1]] =
               Repo.query!(
                 "SELECT count(*) FROM public.bookings WHERE customer_id = $1",
                 [Ecto.UUID.dump!(customer_id)]
               ).rows
    end

    for payment_status <- ["succeeded", "refunded", "partially_refunded"] do
      test "refuses replacement when the original payment status is #{payment_status}" do
        customer_id = Ecto.UUID.generate()

        booking_id =
          insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending",
            payment_status: unquote(payment_status)
          )

        assert {:error, :already_paid} =
                 DirectBookings.replace_unpaid_booking(
                   customer_id,
                   booking_id,
                   replacement_params(Ecto.UUID.generate())
                 )
      end
    end

    test "refuses subscription bookings" do
      customer_id = Ecto.UUID.generate()
      subscription_id = Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending",
          subscription_id: subscription_id
        )

      assert {:error, :not_cancellable} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(Ecto.UUID.generate())
               )
    end

    test "refuses completed bookings" do
      customer_id = Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "completed")

      assert {:error, :not_cancellable} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(Ecto.UUID.generate())
               )
    end

    test "refuses scheduled bookings that are no longer editable" do
      customer_id = Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled")

      assert {:error, :not_cancellable} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(Ecto.UUID.generate())
               )
    end

    test "refuses when the idempotency key already belongs to the same booking" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()
      idempotency_key = "edit-" <> Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending")

      Repo.query!(
        "UPDATE public.bookings SET idempotency_key = $2 WHERE id = $1",
        [Ecto.UUID.dump!(booking_id), replacement_storage_key(booking_id, idempotency_key)]
      )

      insert_cleaner!(cleaner_id)

      assert {:error, :payment_conflict} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(cleaner_id, idempotencyKey: idempotency_key)
               )
    end

    test "refuses when the idempotency key points at a cancelled booking" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()
      idempotency_key = "edit-" <> Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending")

      _cancelled =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 2), ~T[09:00:00], "cancelled",
          idempotency_key: replacement_storage_key(booking_id, idempotency_key)
        )

      insert_cleaner!(cleaner_id)

      assert {:error, :payment_conflict} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(cleaner_id, idempotencyKey: idempotency_key)
               )
    end

    test "refuses when the idempotency key points at a completed booking" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()
      idempotency_key = "edit-" <> Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending")

      _completed =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 2), ~T[09:00:00], "completed",
          idempotency_key: replacement_storage_key(booking_id, idempotency_key)
        )

      insert_cleaner!(cleaner_id)

      assert {:error, :payment_conflict} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(cleaner_id, idempotencyKey: idempotency_key)
               )
    end

    test "reuses a pending replacement scoped to the original booking" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()
      idempotency_key = "edit-" <> Ecto.UUID.generate()

      original_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending")

      existing_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 4), ~T[11:00:00], "pending",
          idempotency_key: replacement_storage_key(original_id, idempotency_key)
        )

      insert_cleaner!(cleaner_id)

      assert {:ok, replacement} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 original_id,
                 replacement_params(cleaner_id, idempotencyKey: idempotency_key)
               )

      assert replacement.id == existing_id

      assert [["cancelled"]] =
               Repo.query!(
                 "SELECT status FROM public.bookings WHERE id = $1",
                 [Ecto.UUID.dump!(original_id)]
               ).rows

      assert [[2]] =
               Repo.query!(
                 "SELECT count(*) FROM public.bookings WHERE customer_id = $1",
                 [Ecto.UUID.dump!(customer_id)]
               ).rows
    end

    test "cancels an open checkout and replaces the unpaid booking" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending",
          reference: "T_replace_active"
        )

      Repo.query!(
        """
        INSERT INTO public.payment_attempts
          (booking_id, reference, status, amount_minor, currency, expires_at)
        VALUES ($1, 'T_replace_active', 'ready', 19350, 'GHS', now() + interval '5 minutes')
        """,
        [Ecto.UUID.dump!(booking_id)]
      )

      insert_cleaner!(cleaner_id)

      assert {:ok, replacement} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(cleaner_id)
               )

      assert replacement.id != booking_id

      assert [["cancelled"]] =
               Repo.query!(
                 "SELECT status FROM public.bookings WHERE id = $1",
                 [Ecto.UUID.dump!(booking_id)]
               ).rows

      assert [["failed", "Replaced by a new checkout"]] =
               Repo.query!(
                 "SELECT status, failure_reason FROM public.payment_attempts WHERE booking_id = $1",
                 [Ecto.UUID.dump!(booking_id)]
               ).rows
    end

    test "cancels a checkout that is still initializing and replaces the booking" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending",
          reference: "T_replace_init"
        )

      Repo.query!(
        """
        INSERT INTO public.payment_attempts
          (booking_id, reference, status, amount_minor, currency)
        VALUES ($1, 'T_replace_init', 'initializing', 19350, 'GHS')
        """,
        [Ecto.UUID.dump!(booking_id)]
      )

      insert_cleaner!(cleaner_id)

      assert {:ok, replacement} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(cleaner_id)
               )

      assert replacement.id != booking_id

      assert [["failed"]] =
               Repo.query!(
                 "SELECT status FROM public.payment_attempts WHERE booking_id = $1",
                 [Ecto.UUID.dump!(booking_id)]
               ).rows
    end

    test "cancels a past checkout and replaces the unpaid booking" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending",
          reference: "T_replace_expired"
        )

      Repo.query!(
        """
        INSERT INTO public.payment_attempts
          (booking_id, reference, status, amount_minor, currency, expires_at)
        VALUES ($1, 'T_replace_expired', 'ready', 19350, 'GHS', now() - interval '1 minute')
        """,
        [Ecto.UUID.dump!(booking_id)]
      )

      insert_cleaner!(cleaner_id)

      assert {:ok, replacement} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(cleaner_id)
               )

      assert replacement.id != booking_id

      assert [["cancelled"]] =
               Repo.query!(
                 "SELECT status FROM public.bookings WHERE id = $1",
                 [Ecto.UUID.dump!(booking_id)]
               ).rows

      assert [["failed", "Replaced by a new checkout"]] =
               Repo.query!(
                 "SELECT status, failure_reason FROM public.payment_attempts WHERE booking_id = $1",
                 [Ecto.UUID.dump!(booking_id)]
               ).rows
    end

    test "keeps the open checkout when the booking is unchanged" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()
      scheduled_date = Date.add(Date.utc_today(), 4)

      booking_id =
        insert_booking!(customer_id, scheduled_date, ~T[11:00:00], "pending",
          reference: "T_same_checkout"
        )

      Repo.query!(
        "UPDATE public.bookings SET cleaner_id = $2 WHERE id = $1",
        [Ecto.UUID.dump!(booking_id), Ecto.UUID.dump!(cleaner_id)]
      )

      Repo.query!(
        """
        INSERT INTO public.payment_attempts
          (booking_id, reference, status, amount_minor, currency, expires_at)
        VALUES ($1, 'T_same_checkout', 'ready', 19350, 'GHS', now() + interval '5 minutes')
        """,
        [Ecto.UUID.dump!(booking_id)]
      )

      insert_cleaner!(cleaner_id)

      assert {:ok, result} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(cleaner_id,
                   scheduledDate: Date.to_iso8601(scheduled_date),
                   scheduledTime: "11:00"
                 )
               )

      assert result.id == booking_id

      assert [["pending", "pending"]] =
               Repo.query!(
                 "SELECT status, payment_status FROM public.bookings WHERE id = $1",
                 [Ecto.UUID.dump!(booking_id)]
               ).rows

      assert [["ready", nil]] =
               Repo.query!(
                 "SELECT status, failure_reason FROM public.payment_attempts WHERE booking_id = $1",
                 [Ecto.UUID.dump!(booking_id)]
               ).rows
    end

    test "leaves the checkout open when Paystack has not finished the charge" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()
      reference = "T_replace_pending"

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending",
          reference: reference
        )

      Repo.query!(
        """
        INSERT INTO public.payment_attempts
          (booking_id, reference, status, amount_minor, currency, expires_at)
        VALUES ($1, $2, 'ready', 19350, 'GHS', now() + interval '5 minutes')
        """,
        [Ecto.UUID.dump!(booking_id), reference]
      )

      Mithril.Paystack.Test.put_attempt(reference, %{
        status: "pending",
        reference: reference,
        amount: 19350,
        currency: "GHS"
      })

      insert_cleaner!(cleaner_id)

      try do
        assert {:error, :payment_in_progress} =
                 DirectBookings.replace_unpaid_booking(
                   customer_id,
                   booking_id,
                   replacement_params(cleaner_id)
                 )

        assert [["pending", "pending"]] =
                 Repo.query!(
                   "SELECT status, payment_status FROM public.bookings WHERE id = $1",
                   [Ecto.UUID.dump!(booking_id)]
                 ).rows

        assert [["ready", nil]] =
                 Repo.query!(
                   "SELECT status, failure_reason FROM public.payment_attempts WHERE booking_id = $1",
                   [Ecto.UUID.dump!(booking_id)]
                 ).rows
      after
        Mithril.Paystack.Test.forget_attempt(reference)
      end
    end

    test "refunds a captured Paystack charge before replacing the booking" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()
      reference = "T_replace_charged"

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending",
          reference: reference
        )

      Repo.query!(
        """
        INSERT INTO public.payment_attempts
          (booking_id, reference, status, amount_minor, currency, expires_at)
        VALUES ($1, $2, 'ready', 19350, 'GHS', now() + interval '5 minutes')
        """,
        [Ecto.UUID.dump!(booking_id), reference]
      )

      Mithril.Paystack.Test.put_attempt(reference, %{
        status: "success",
        reference: reference,
        amount: 19350,
        currency: "GHS"
      })

      Application.put_env(:mithril, :paystack_test_refund_result, :ok)
      insert_cleaner!(cleaner_id)

      try do
        assert {:ok, replacement} =
                 DirectBookings.replace_unpaid_booking(
                   customer_id,
                   booking_id,
                   replacement_params(cleaner_id)
                 )

        assert replacement.id != booking_id

        assert [["cancelled"]] =
                 Repo.query!(
                   "SELECT status FROM public.bookings WHERE id = $1",
                   [Ecto.UUID.dump!(booking_id)]
                 ).rows

        assert [["failed", "Replaced by a new checkout"]] =
                 Repo.query!(
                   "SELECT status, failure_reason FROM public.payment_attempts WHERE booking_id = $1",
                   [Ecto.UUID.dump!(booking_id)]
                 ).rows
      after
        Application.delete_env(:mithril, :paystack_test_refund_result)
        Mithril.Paystack.Test.forget_attempt(reference)
      end
    end

    test "keeps the checkout when a captured Paystack charge cannot be refunded" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()
      reference = "T_replace_refund_down"

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending",
          reference: reference
        )

      Repo.query!(
        """
        INSERT INTO public.payment_attempts
          (booking_id, reference, status, amount_minor, currency, expires_at)
        VALUES ($1, $2, 'ready', 19350, 'GHS', now() + interval '5 minutes')
        """,
        [Ecto.UUID.dump!(booking_id), reference]
      )

      Mithril.Paystack.Test.put_attempt(reference, %{
        status: "success",
        reference: reference,
        amount: 19350,
        currency: "GHS"
      })

      Application.put_env(:mithril, :paystack_test_refund_result, {:error, :provider_unavailable})
      insert_cleaner!(cleaner_id)

      try do
        assert {:error, :payment_in_progress} =
                 DirectBookings.replace_unpaid_booking(
                   customer_id,
                   booking_id,
                   replacement_params(cleaner_id)
                 )

        assert [["pending", "pending"]] =
                 Repo.query!(
                   "SELECT status, payment_status FROM public.bookings WHERE id = $1",
                   [Ecto.UUID.dump!(booking_id)]
                 ).rows

        assert [["ready", nil]] =
                 Repo.query!(
                   "SELECT status, failure_reason FROM public.payment_attempts WHERE booking_id = $1",
                   [Ecto.UUID.dump!(booking_id)]
                 ).rows
      after
        Application.delete_env(:mithril, :paystack_test_refund_result)
        Mithril.Paystack.Test.forget_attempt(reference)
      end
    end

    test "replaces a changed booking when the open checkout is Stripe" do
      customer_id = Ecto.UUID.generate()
      cleaner_id = Ecto.UUID.generate()
      reference = "T_replace_stripe"

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending",
          reference: reference
        )

      Repo.query!(
        """
        INSERT INTO public.payment_attempts (
          booking_id, reference, status, amount_minor, currency, expires_at,
          provider, stripe_payment_intent_id
        )
        VALUES (
          $1, $2, 'ready', 19350, 'GHS', now() + interval '5 minutes',
          'stripe', 'pi_test_replace'
        )
        """,
        [Ecto.UUID.dump!(booking_id), reference]
      )

      Mithril.Paystack.Test.put_attempt(reference, %{
        status: "pending",
        reference: reference,
        amount: 19350,
        currency: "GHS"
      })

      insert_cleaner!(cleaner_id)

      try do
        assert {:ok, replacement} =
                 DirectBookings.replace_unpaid_booking(
                   customer_id,
                   booking_id,
                   replacement_params(cleaner_id)
                 )

        assert replacement.id != booking_id

        assert [["failed", "Replaced by a new checkout"]] =
                 Repo.query!(
                   "SELECT status, failure_reason FROM public.payment_attempts WHERE booking_id = $1",
                   [Ecto.UUID.dump!(booking_id)]
                 ).rows
      after
        Mithril.Paystack.Test.forget_attempt(reference)
      end
    end

    test "returns cancel_conflict when the booking payment state cannot be released" do
      customer_id = Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending",
          payment_status: "processing"
        )

      assert {:error, :cancel_conflict} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(Ecto.UUID.generate())
               )

      assert [["pending", "processing"]] =
               Repo.query!(
                 "SELECT status, payment_status FROM public.bookings WHERE id = $1",
                 [Ecto.UUID.dump!(booking_id)]
               ).rows
    end

    test "atomic replacement rolls back the original when replacement creation fails" do
      customer_id = Ecto.UUID.generate()

      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending")

      assert {:error, :cleaner_unavailable} =
               DirectBookings.replace_unpaid_booking(
                 customer_id,
                 booking_id,
                 replacement_params(Ecto.UUID.generate())
               )

      assert [["pending", "pending"]] =
               Repo.query!(
                 "SELECT status, payment_status FROM public.bookings WHERE id = $1",
                 [Ecto.UUID.dump!(booking_id)]
               ).rows
    end
  end

  test "cancels an unpaid booking without calling Paystack" do
    customer_id = Ecto.UUID.generate()

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending")

    assert {:ok, result} = DirectBookingCancels.cancel(customer_id, booking_id, %{})
    assert result.status == "cancelled"
    assert result.paymentStatus == "pending"
    assert result.refundStatus == "skipped"
    assert result.refundPercent == 0
    assert result.successMessage == "Your booking has been cancelled."

    assert [["cancelled", "pending"]] =
             Repo.query!(
               "SELECT status, payment_status FROM public.bookings WHERE id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows
  end

  test "records staff as the actor when ops cancel a customer booking" do
    customer_id = Ecto.UUID.generate()
    admin_id = Ecto.UUID.generate()

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "pending")

    assert {:ok, result} =
             DirectBookingCancels.cancel(customer_id, booking_id, %{}, {:admin, admin_id})

    assert result.status == "cancelled"

    assert [["admin", "admin_cancelled", dumped_admin]] =
             Repo.query!(
               """
               SELECT cancelled_by_role, cancellation_reason_code, cancelled_by
               FROM public.bookings WHERE id = $1
               """,
               [Ecto.UUID.dump!(booking_id)]
             ).rows

    assert dumped_admin == Ecto.UUID.dump!(admin_id)

    assert [["admin", "admin_cancelled"]] =
             Repo.query!(
               """
               SELECT refund_attribution_role, refund_reason_code
               FROM public.booking_refunds WHERE booking_id = $1
               """,
               [Ecto.UUID.dump!(booking_id)]
             ).rows
  end

  test "queues a full Paystack refund for a paid booking more than 24 hours away" do
    customer_id = Ecto.UUID.generate()

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid",
        reference: "T_direct_full"
      )

    assert {:ok, result} = DirectBookingCancels.cancel(customer_id, booking_id, %{})
    assert result.status == "cancelled"
    assert result.paymentStatus == "paid"
    assert result.tier == "full_refund"
    assert result.refundPercent == 100
    assert result.refundAmountMinor == 19_350
    assert result.refundStatus == "pending"
    assert result.successMessage =~ "full refund"

    assert [["pending", "T_direct_full", "rf_T_direct_full"]] =
             Repo.query!(
               """
               SELECT status, paystack_transaction_reference, paystack_refund_reference
               FROM public.booking_refunds WHERE booking_id = $1
               """,
               [Ecto.UUID.dump!(booking_id)]
             ).rows
  end

  test "rejects automatic cancellation while a direct refund request is actionable" do
    customer_id = Ecto.UUID.generate()

    for status <- ["requested", "reviewing", "approved", "processing"] do
      booking_id =
        insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
          payment_status: "paid",
          reference: "T_direct_queued_request_#{status}"
        )

      Repo.query!(
        """
        INSERT INTO public.direct_refund_requests (booking_id, status)
        VALUES ($1, $2)
        """,
        [Ecto.UUID.dump!(booking_id), status]
      )

      assert {:error, {:refund_request_conflict, message}} =
               DirectBookingCancels.cancel(customer_id, booking_id, %{})

      assert message =~ "refund request in progress"

      assert [["scheduled"]] =
               Repo.query!(
                 "SELECT status FROM public.bookings WHERE id = $1",
                 [Ecto.UUID.dump!(booking_id)]
               ).rows

      assert [[0]] =
               Repo.query!(
                 "SELECT count(*) FROM public.booking_refunds WHERE booking_id = $1",
                 [Ecto.UUID.dump!(booking_id)]
               ).rows
    end
  end

  test "blocks automatic cancellation while a processed direct refund is unreconciled" do
    customer_id = Ecto.UUID.generate()

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid",
        reference: "T_direct_unreconciled_processed"
      )

    Repo.query!(
      """
      INSERT INTO public.direct_refund_requests (
        booking_id, status, proposed_refund_amount_minor,
        canonical_refunded_amount_minor_at_request
      ) VALUES ($1, 'processed', 19350, 0)
      """,
      [Ecto.UUID.dump!(booking_id)]
    )

    assert {:error, {:refund_reconciliation_pending, message}} =
             DirectBookingCancels.cancel(customer_id, booking_id, %{})

    assert message =~ "still being reconciled"

    assert [["scheduled"]] =
             Repo.query!(
               "SELECT status FROM public.bookings WHERE id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows

    assert [[0]] =
             Repo.query!(
               "SELECT count(*) FROM public.booking_refunds WHERE booking_id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows
  end

  test "allows same-day cancellation when an actionable refund request has zero value" do
    customer_id = Ecto.UUID.generate()
    [[local_today]] = Repo.query!("SELECT (now() AT TIME ZONE 'Africa/Accra')::date").rows

    booking_id =
      insert_booking!(customer_id, local_today, ~T[23:59:00], "scheduled",
        payment_status: "paid",
        reference: "T_direct_zero_value_request"
      )

    Repo.query!(
      """
      INSERT INTO public.direct_refund_requests (booking_id, status)
      VALUES ($1, 'requested')
      """,
      [Ecto.UUID.dump!(booking_id)]
    )

    assert {:ok, result} = DirectBookingCancels.cancel(customer_id, booking_id, %{})
    assert result.status == "cancelled"
    assert result.tier == "no_refund"
    assert result.refundAmountMinor == 0
    assert result.refundStatus == "skipped"

    assert [["cancelled"]] =
             Repo.query!(
               "SELECT status FROM public.bookings WHERE id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows

    assert [["skipped", 0]] =
             Repo.query!(
               "SELECT status, refund_amount_minor FROM public.booking_refunds WHERE booking_id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows

    assert [[1]] =
             Repo.query!(
               """
               SELECT count(*)
               FROM public.direct_refund_requests
               WHERE booking_id = $1
                 AND status = 'requested'
               """,
               [Ecto.UUID.dump!(booking_id)]
             ).rows
  end

  test "is idempotent once a refund row exists" do
    customer_id = Ecto.UUID.generate()

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid",
        reference: "T_direct_once"
      )

    assert {:ok, first} = DirectBookingCancels.cancel(customer_id, booking_id, %{})

    Repo.query!(
      """
      INSERT INTO public.direct_refund_requests (booking_id, status)
      VALUES ($1, 'requested')
      """,
      [Ecto.UUID.dump!(booking_id)]
    )

    assert {:ok, second} = DirectBookingCancels.cancel(customer_id, booking_id, %{})
    assert second.refundStatus == first.refundStatus
    assert second.refundAmountMinor == first.refundAmountMinor

    assert [[1]] =
             Repo.query!(
               "SELECT count(*) FROM public.booking_refunds WHERE booking_id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows
  end

  test "rejects completed bookings" do
    customer_id = Ecto.UUID.generate()
    booking_id = insert_booking!(customer_id, Date.utc_today(), ~T[10:00:00], "completed")

    assert {:error, {:not_cancellable, message}} =
             DirectBookingCancels.cancel(customer_id, booking_id, %{})

    assert message == "Completed bookings cannot be cancelled."
  end

  test "does not cancel another customer's booking" do
    owner_id = Ecto.UUID.generate()
    other_id = Ecto.UUID.generate()

    booking_id =
      insert_booking!(owner_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled")

    assert {:error, :not_found} = DirectBookingCancels.cancel(other_id, booking_id, %{})
  end

  test "holds an ambiguous Paystack refund for manual review without rolling back the cancel" do
    Application.put_env(:mithril, :paystack_test_refund_result, {:error, :provider_unavailable})

    customer_id = Ecto.UUID.generate()

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid",
        reference: "T_direct_unknown_refund"
      )

    assert {:ok, result} = DirectBookingCancels.cancel(customer_id, booking_id, %{})
    assert result.status == "cancelled"
    assert result.refundStatus == "manual_review"
    assert result.successMessage =~ "process your refund manually"

    assert [["manual_review", reason]] =
             Repo.query!(
               "SELECT status, failure_reason FROM public.booking_refunds WHERE booking_id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows

    assert reason =~ "verify provider state before retrying"
  end

  test "holds Paystack 5xx refund responses for manual review" do
    Application.put_env(
      :mithril,
      :paystack_test_refund_result,
      {:error, {:provider, 503, "provider unavailable"}}
    )

    customer_id = Ecto.UUID.generate()

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid",
        reference: "T_direct_5xx_refund"
      )

    assert {:ok, result} = DirectBookingCancels.cancel(customer_id, booking_id, %{})
    assert result.status == "cancelled"
    assert result.refundStatus == "manual_review"
    assert result.successMessage =~ "process your refund manually"

    assert [["manual_review", reason]] =
             Repo.query!(
               "SELECT status, failure_reason FROM public.booking_refunds WHERE booking_id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows

    assert reason =~ "verify provider state before retrying"
    assert reason =~ "provider unavailable"
  end

  test "records a definite Paystack refund rejection as failed" do
    Application.put_env(
      :mithril,
      :paystack_test_refund_result,
      {:error, {:provider, 400, "refund rejected"}}
    )

    customer_id = Ecto.UUID.generate()

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid",
        reference: "T_direct_rejected_refund"
      )

    assert {:ok, result} = DirectBookingCancels.cancel(customer_id, booking_id, %{})
    assert result.status == "cancelled"
    assert result.refundStatus == "failed"
    assert result.successMessage =~ "could not process your refund automatically"

    assert [["failed"]] =
             Repo.query!(
               "SELECT status FROM public.booking_refunds WHERE booking_id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows
  end

  test "refund percents apply to the captured Stripe charge" do
    assert DirectBookingCancels.stripe_refund_amount_minor(2_500, 100) == 2_500
    assert DirectBookingCancels.stripe_refund_amount_minor(2_500, 50) == 1_250
    assert DirectBookingCancels.stripe_refund_amount_minor(2_500, 25) == 0
  end

  test "refunds an Apple Pay booking through Stripe for the captured dollars" do
    customer_id = Ecto.UUID.generate()
    payment_intent_id = "pi_apple_full"

    put_stripe_charge!(payment_intent_id, 2_500)

    Application.put_env(
      :mithril,
      :paystack_test_refund_result,
      {:error, {:provider, 400, "should not be called"}}
    )

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid",
        payment_method: "stripe",
        reference: "T_stripe_full"
      )

    insert_stripe_attempt!(booking_id, "T_stripe_full", payment_intent_id)

    assert {:ok, result} = DirectBookingCancels.cancel(customer_id, booking_id, %{})
    assert result.status == "cancelled"
    assert result.paymentStatus == "refunded"
    assert result.refundPercent == 100
    assert result.refundAmountMinor == 19_350
    assert result.refundStatus == "processed"
    assert result.successMessage =~ "card you paid with"

    assert [%{amount: 2_500, payment_intent: ^payment_intent_id}] =
             Application.get_env(:mithril, :stripe_test_refunds)

    assert [["processed", nil, refund_reference]] =
             Repo.query!(
               """
               SELECT status, paystack_transaction_reference, paystack_refund_reference
               FROM public.booking_refunds WHERE booking_id = $1
               """,
               [Ecto.UUID.dump!(booking_id)]
             ).rows

    assert refund_reference =~ "booking-refund-"

    assert [["refunded"]] =
             Repo.query!(
               "SELECT payment_status FROM public.bookings WHERE id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows

    assert {:ok, %{already_processed: true, refund_status: "processed"}} =
             Webhook.reconcile_refund(%{
               "id" => refund_reference,
               "object" => "refund",
               "payment_intent" => payment_intent_id,
               "amount" => 2_500,
               "currency" => "usd",
               "status" => "succeeded"
             })
  end

  test "keeps a Stripe refund pending until the webhook confirms it" do
    customer_id = Ecto.UUID.generate()
    payment_intent_id = "pi_apple_pending"
    put_stripe_charge!(payment_intent_id, 2_500)
    put_stripe_charge!("pi_old_attempt", 2_500)
    Application.put_env(:mithril, :stripe_test_refund_status, "pending")

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid",
        payment_method: "stripe",
        reference: "T_stripe_pending"
      )

    insert_stripe_attempt!(booking_id, "T_stripe_pending", payment_intent_id)
    insert_stripe_attempt!(booking_id, "T_stripe_old", "pi_old_attempt")

    assert {:ok, result} = DirectBookingCancels.cancel(customer_id, booking_id, %{})
    assert result.refundStatus == "pending"
    assert result.paymentStatus == "paid"
    assert result.successMessage =~ "currency you were charged"

    assert [%{id: refund_id, payment_intent: ^payment_intent_id}] =
             Application.get_env(:mithril, :stripe_test_refunds)

    event = %{
      "id" => refund_id,
      "object" => "refund",
      "payment_intent" => payment_intent_id,
      "amount" => 2_500,
      "currency" => "usd",
      "status" => "succeeded"
    }

    assert {:ok, %{ignored: true}} =
             Webhook.reconcile_refund(%{event | "id" => "re_unrelated"})

    assert {:ok, %{ignored: true}} =
             Webhook.reconcile_refund(%{event | "payment_intent" => "pi_old_attempt"})

    assert {:ok, %{ignored: true}} =
             Webhook.reconcile_refund(%{event | "status" => "requires_action"})

    assert {:error, :amount_mismatch} =
             Webhook.reconcile_refund(%{event | "amount" => 19_350})

    assert {:ok, %{refund_status: "processed", payment_status: "refunded"}} =
             Webhook.reconcile_refund(event)

    assert [["refunded"]] =
             Repo.query!(
               "SELECT payment_status FROM public.bookings WHERE id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows
  end

  test "rolls back Stripe settlement when the booking payment update fails" do
    customer_id = Ecto.UUID.generate()
    payment_intent_id = "pi_atomic_refund"
    put_stripe_charge!(payment_intent_id, 2_500)

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid",
        payment_method: "stripe",
        reference: "T_stripe_atomic"
      )

    insert_stripe_attempt!(booking_id, "T_stripe_atomic", payment_intent_id)

    Repo.query!("""
    ALTER TABLE public.bookings ADD CHECK (payment_status <> 'refunded')
    """)

    assert {:ok, %{refundStatus: "manual_review", paymentStatus: "paid"}} =
             DirectBookingCancels.cancel(customer_id, booking_id, %{})

    assert [["manual_review", "paid"]] =
             Repo.query!(
               """
               SELECT br.status, b.payment_status
               FROM public.booking_refunds br
               JOIN public.bookings b ON b.id = br.booking_id
               WHERE b.id = $1
               """,
               [Ecto.UUID.dump!(booking_id)]
             ).rows
  end

  test "a canceled Stripe refund leaves the booking payment paid" do
    customer_id = Ecto.UUID.generate()
    payment_intent_id = "pi_canceled_refund"
    put_stripe_charge!(payment_intent_id, 2_500)
    Application.put_env(:mithril, :stripe_test_refund_status, "canceled")

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid",
        payment_method: "stripe",
        reference: "T_stripe_canceled"
      )

    insert_stripe_attempt!(booking_id, "T_stripe_canceled", payment_intent_id)

    assert {:ok, %{refundStatus: "failed", paymentStatus: "paid"}} =
             DirectBookingCancels.cancel(customer_id, booking_id, %{})

    assert [["failed", "paid"]] =
             Repo.query!(
               """
               SELECT br.status, b.payment_status
               FROM public.booking_refunds br
               JOIN public.bookings b ON b.id = br.booking_id
               WHERE b.id = $1
               """,
               [Ecto.UUID.dump!(booking_id)]
             ).rows
  end

  test "holds an unreachable Stripe refund for manual review" do
    customer_id = Ecto.UUID.generate()
    payment_intent_id = "pi_apple_unknown"
    put_stripe_charge!(payment_intent_id, 2_500)
    Application.put_env(:mithril, :stripe_test_refund_result, {:error, :provider_unavailable})

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid",
        payment_method: "stripe",
        reference: "T_stripe_unknown"
      )

    insert_stripe_attempt!(booking_id, "T_stripe_unknown", payment_intent_id)

    assert {:ok, result} = DirectBookingCancels.cancel(customer_id, booking_id, %{})
    assert result.status == "cancelled"
    assert result.paymentStatus == "paid"
    assert result.refundStatus == "manual_review"
    assert result.successMessage =~ "process your refund manually"

    assert [["manual_review", reason]] =
             Repo.query!(
               "SELECT status, failure_reason FROM public.booking_refunds WHERE booking_id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows

    assert reason =~ "Stripe"
  end

  test "records a definite Stripe refund rejection as failed" do
    customer_id = Ecto.UUID.generate()
    payment_intent_id = "pi_apple_rejected"
    put_stripe_charge!(payment_intent_id, 2_500)

    Application.put_env(
      :mithril,
      :stripe_test_refund_result,
      {:error, {:provider, 400, "charge already refunded"}}
    )

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid",
        payment_method: "stripe",
        reference: "T_stripe_rejected"
      )

    insert_stripe_attempt!(booking_id, "T_stripe_rejected", payment_intent_id)

    assert {:ok, result} = DirectBookingCancels.cancel(customer_id, booking_id, %{})
    assert result.refundStatus == "failed"
    assert result.paymentStatus == "paid"
    assert result.successMessage =~ "could not process your refund automatically"

    assert [["failed", reason]] =
             Repo.query!(
               "SELECT status, failure_reason FROM public.booking_refunds WHERE booking_id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows

    assert reason =~ "charge already refunded"
  end

  test "reschedules a paid booking without changing its paid duration or amount" do
    customer_id = Ecto.UUID.generate()
    new_date = Date.add(Date.utc_today(), 5)

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid"
      )

    assert {:ok, booking} =
             DirectBookings.reschedule(customer_id, booking_id, %{
               "scheduledDate" => Date.to_iso8601(new_date),
               "scheduledTime" => "14:00",
               "durationHours" => 8
             })

    assert booking["id"] == booking_id
    assert booking["status"] == "scheduled"
    assert booking["paymentStatus"] == "paid"
    assert booking["scheduledDate"] == Date.to_iso8601(new_date)
    assert booking["amountMinor"] == 19_350

    assert [[duration_hours, duration_final]] =
             Repo.query!(
               "SELECT duration_hours, duration_final FROM public.bookings WHERE id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows

    assert Decimal.equal?(duration_hours, Decimal.new(3))
    assert Decimal.equal?(duration_final, Decimal.new(3))
  end

  test "clears every reminder stamp when the visit moves" do
    customer_id = Ecto.UUID.generate()
    new_date = Date.add(Date.utc_today(), 5)

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid"
      )

    Repo.query!(
      """
      UPDATE public.bookings SET
        customer_reminder_sent_at = now(),
        customer_reminder_claimed_at = now(),
        customer_reminder_7d_sent_at = now(),
        customer_reminder_7d_claimed_at = now(),
        customer_reminder_5d_sent_at = now(),
        customer_reminder_5d_claimed_at = now(),
        customer_reminder_48h_sent_at = now(),
        customer_reminder_48h_claimed_at = now(),
        customer_reminder_morning_sent_at = now(),
        customer_reminder_morning_claimed_at = now(),
        cleaner_reminder_sent_at = now(),
        cleaner_reminder_claimed_at = now()
      WHERE id = $1
      """,
      [Ecto.UUID.dump!(booking_id)]
    )

    assert {:ok, _} =
             DirectBookings.reschedule(customer_id, booking_id, %{
               "scheduledDate" => Date.to_iso8601(new_date),
               "scheduledTime" => "14:00"
             })

    [[stamps]] =
      Repo.query!(
        """
        SELECT ARRAY[
          customer_reminder_sent_at,
          customer_reminder_claimed_at,
          customer_reminder_7d_sent_at,
          customer_reminder_7d_claimed_at,
          customer_reminder_5d_sent_at,
          customer_reminder_5d_claimed_at,
          customer_reminder_48h_sent_at,
          customer_reminder_48h_claimed_at,
          customer_reminder_morning_sent_at,
          customer_reminder_morning_claimed_at,
          cleaner_reminder_sent_at,
          cleaner_reminder_claimed_at
        ]
        FROM public.bookings WHERE id = $1
        """,
        [Ecto.UUID.dump!(booking_id)]
      ).rows

    assert Enum.all?(stamps, &is_nil/1)
  end

  test "clears every reminder stamp when only the timezone changes" do
    customer_id = Ecto.UUID.generate()
    scheduled_date = Date.add(Date.utc_today(), 5)

    booking_id =
      insert_booking!(customer_id, scheduled_date, ~T[10:00:00], "scheduled",
        payment_status: "paid"
      )

    Repo.query!(
      """
      UPDATE public.bookings SET
        customer_reminder_sent_at = now(),
        customer_reminder_claimed_at = now(),
        customer_reminder_7d_sent_at = now(),
        customer_reminder_7d_claimed_at = now(),
        customer_reminder_5d_sent_at = now(),
        customer_reminder_5d_claimed_at = now(),
        customer_reminder_48h_sent_at = now(),
        customer_reminder_48h_claimed_at = now(),
        customer_reminder_morning_sent_at = now(),
        customer_reminder_morning_claimed_at = now(),
        cleaner_reminder_sent_at = now(),
        cleaner_reminder_claimed_at = now()
      WHERE id = $1
      """,
      [Ecto.UUID.dump!(booking_id)]
    )

    assert {:ok, _} =
             DirectBookings.reschedule(customer_id, booking_id, %{
               "scheduledDate" => Date.to_iso8601(scheduled_date),
               "scheduledTime" => "10:00",
               "timezone" => "America/New_York"
             })

    [[timezone, timezone_name, stamps]] =
      Repo.query!(
        """
        SELECT
          timezone,
          timezone_name,
          ARRAY[
            customer_reminder_sent_at,
            customer_reminder_claimed_at,
            customer_reminder_7d_sent_at,
            customer_reminder_7d_claimed_at,
            customer_reminder_48h_sent_at,
            customer_reminder_48h_claimed_at,
            customer_reminder_morning_sent_at,
            customer_reminder_morning_claimed_at,
            cleaner_reminder_sent_at,
            cleaner_reminder_claimed_at
          ]
        FROM public.bookings WHERE id = $1
        """,
        [Ecto.UUID.dump!(booking_id)]
      ).rows

    assert timezone == "America/New_York"
    assert timezone_name == "America/New_York"
    assert Enum.all?(stamps, &is_nil/1)
  end

  test "reprices an unpaid pending booking when the schedule changes" do
    customer_id = Ecto.UUID.generate()
    new_date = Date.add(Date.utc_today(), 6)

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[09:00:00], "pending")

    assert {:ok, booking} =
             DirectBookings.reschedule(customer_id, booking_id, %{
               "scheduledDate" => Date.to_iso8601(new_date),
               "scheduledTime" => "11:30"
             })

    assert booking["paymentStatus"] == "pending"
    assert booking["scheduledDate"] == Date.to_iso8601(new_date)
    assert booking["amountMinor"] == 19_350
  end

  test "invalidates an active checkout when unpaid rescheduling changes the price" do
    customer_id = Ecto.UUID.generate()
    new_date = Date.add(Date.utc_today(), 6)
    reference = "BK-stale-reschedule"

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[09:00:00], "pending")

    Repo.query!(
      """
      UPDATE public.bookings
      SET final_amount_minor = 10000,
          total_price = 10000,
          reference = $2
      WHERE id = $1
      """,
      [Ecto.UUID.dump!(booking_id), reference]
    )

    Repo.query!(
      """
      INSERT INTO public.payment_attempts (
        booking_id, reference, status, amount_minor, currency
      ) VALUES ($1, $2, 'ready', 10000, 'GHS')
      """,
      [Ecto.UUID.dump!(booking_id), reference]
    )

    assert {:ok, booking} =
             DirectBookings.reschedule(customer_id, booking_id, %{
               "scheduledDate" => Date.to_iso8601(new_date),
               "scheduledTime" => "11:30"
             })

    assert booking["amountMinor"] == 19_350

    assert [[nil]] =
             Repo.query!(
               "SELECT reference FROM public.bookings WHERE id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows

    assert [["failed", "Booking price changed"]] =
             Repo.query!(
               "SELECT status, failure_reason FROM public.payment_attempts WHERE booking_id = $1",
               [Ecto.UUID.dump!(booking_id)]
             ).rows
  end

  test "rejects rescheduling to a past time" do
    customer_id = Ecto.UUID.generate()

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid"
      )

    assert {:error, {:past_schedule, message}} =
             DirectBookings.reschedule(customer_id, booking_id, %{
               "scheduledDate" => Date.to_iso8601(Date.utc_today()),
               "scheduledTime" => "00:00"
             })

    assert message =~ "past time"
  end

  test "rejects rescheduling a completed booking" do
    customer_id = Ecto.UUID.generate()

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "completed")

    assert {:error, {:not_reschedulable, message}} =
             DirectBookings.reschedule(customer_id, booking_id, %{
               "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 5)),
               "scheduledTime" => "10:00"
             })

    assert message =~ "current status"
  end

  test "rejects rescheduling a subscription visit" do
    customer_id = Ecto.UUID.generate()
    subscription_id = Ecto.UUID.generate()

    booking_id =
      insert_booking!(customer_id, Date.add(Date.utc_today(), 3), ~T[10:00:00], "scheduled",
        payment_status: "paid",
        subscription_id: subscription_id
      )

    assert {:error, {:not_reschedulable, message}} =
             DirectBookings.reschedule(customer_id, booking_id, %{
               "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 5)),
               "scheduledTime" => "10:00"
             })

    assert message =~ "subscription"
  end

  defp replacement_params(cleaner_id, overrides \\ []) do
    base = %{
      "serviceId" => 1,
      "cleanerId" => cleaner_id,
      "scheduledDate" => Date.to_iso8601(Date.add(Date.utc_today(), 4)),
      "scheduledTime" => "11:00",
      "durationHours" => 3,
      "address" => "Labone, Accra",
      "timezone" => "Africa/Accra",
      "idempotencyKey" => "edit-" <> Ecto.UUID.generate()
    }

    Enum.reduce(overrides, base, fn {key, value}, params ->
      Map.put(params, Atom.to_string(key), value)
    end)
  end

  defp insert_cleaner!(cleaner_id) do
    Repo.query!(
      """
      INSERT INTO public.users (id, email, status)
      VALUES ($1, 'cleaner@example.com', 'active')
      ON CONFLICT (id) DO NOTHING
      """,
      [Ecto.UUID.dump!(cleaner_id)]
    )

    Repo.query!(
      """
      INSERT INTO public.cleaner_data (user_id, verified, status, hourly_rate, specialties)
      VALUES ($1, true, 'active', 50, ARRAY['regular_cleaning'])
      """,
      [Ecto.UUID.dump!(cleaner_id)]
    )

    :ok
  end

  defp replacement_storage_key(booking_id, key) do
    booking_scope =
      booking_id
      |> Ecto.UUID.dump!()
      |> Base.encode16(case: :lower)

    digest = key |> then(&:crypto.hash(:sha256, &1)) |> Base.url_encode64(padding: false)
    "replace:#{booking_scope}:#{digest}"
  end

  defp insert_booking!(customer_id, scheduled_date, scheduled_time, status, opts \\ []) do
    booking_id = Ecto.UUID.generate()
    payment_status = Keyword.get(opts, :payment_status, "pending")
    reference = Keyword.get(opts, :reference)
    subscription_id = Keyword.get(opts, :subscription_id)
    idempotency_key = Keyword.get(opts, :idempotency_key)

    Repo.query!(
      """
      INSERT INTO public.users (id, email, status)
      VALUES ($1, 'customer@example.com', 'active')
      ON CONFLICT (id) DO NOTHING
      """,
      [Ecto.UUID.dump!(customer_id)]
    )

    Repo.query!(
      """
      INSERT INTO public.bookings (
        id, customer_id, service_id, status, payment_status, reference,
        scheduled_date, scheduled_time, duration_hours, duration_final, address,
        final_amount_minor, total_price, currency, timezone, timezone_name,
        subscription_id, idempotency_key, payment_method
      ) VALUES (
        $1, $2, 1, $3, $4, $5, $6, $7, 3, 3, 'Labone, Accra',
        19350, 19350, 'GHS', 'Africa/Accra', 'Africa/Accra', $8, $9, $10
      )
      """,
      [
        Ecto.UUID.dump!(booking_id),
        Ecto.UUID.dump!(customer_id),
        status,
        payment_status,
        reference,
        scheduled_date,
        scheduled_time,
        subscription_id && Ecto.UUID.dump!(subscription_id),
        idempotency_key,
        Keyword.get(opts, :payment_method)
      ]
    )

    booking_id
  end

  defp put_stripe_charge!(payment_intent_id, amount_received) do
    Application.delete_env(:mithril, :stripe_test_refund_result)
    Application.delete_env(:mithril, :stripe_test_refund_status)
    Application.delete_env(:mithril, :stripe_test_refunds)

    intents = Application.get_env(:mithril, :stripe_test_intents, %{})

    Application.put_env(
      :mithril,
      :stripe_test_intents,
      Map.put(intents, payment_intent_id, %{
        id: payment_intent_id,
        amount: amount_received,
        amount_received: amount_received,
        currency: "usd",
        status: "succeeded"
      })
    )

    on_exit(fn ->
      intents = Application.get_env(:mithril, :stripe_test_intents, %{})
      Application.put_env(:mithril, :stripe_test_intents, Map.delete(intents, payment_intent_id))
      Application.delete_env(:mithril, :stripe_test_refund_result)
      Application.delete_env(:mithril, :stripe_test_refund_status)
      Application.delete_env(:mithril, :stripe_test_refunds)
      Application.delete_env(:mithril, :paystack_test_refund_result)
    end)
  end

  defp insert_stripe_attempt!(booking_id, reference, payment_intent_id) do
    Repo.query!(
      """
      INSERT INTO public.payment_attempts (
        booking_id, reference, status, amount_minor, currency, provider,
        stripe_payment_intent_id, paid_at
      ) VALUES ($1, $2, 'paid', 19350, 'GHS', 'stripe', $3, now())
      """,
      [Ecto.UUID.dump!(booking_id), reference, payment_intent_id]
    )
  end

  defp create_booking_tables! do
    [[database]] = Repo.query!("SELECT current_database()").rows

    unless database == "mithril_test" do
      raise "Refusing to recreate booking fixtures; expected mithril_test, got #{inspect(database)}"
    end

    Repo.query!("DROP TABLE IF EXISTS public.direct_refund_requests CASCADE")
    Repo.query!("DROP TABLE IF EXISTS public.booking_refunds CASCADE")
    Repo.query!("DROP TABLE IF EXISTS public.payment_attempts CASCADE")
    Repo.query!("DROP TABLE IF EXISTS public.bookings CASCADE")
    Repo.query!("DROP TABLE IF EXISTS public.turnover_opportunities CASCADE")
    Repo.query!("DROP TABLE IF EXISTS public.properties CASCADE")
    Repo.query!("DROP TABLE IF EXISTS public.subscriptions CASCADE")
    Repo.query!("DROP TABLE IF EXISTS public.cleaner_weekday_blocks CASCADE")
    Repo.query!("DROP TABLE IF EXISTS public.cleaner_availability_exceptions CASCADE")
    Repo.query!("DROP TABLE IF EXISTS public.cleaner_data CASCADE")
    Repo.query!("DROP TABLE IF EXISTS public.service_types CASCADE")
    Repo.query!("DROP TABLE IF EXISTS public.profiles CASCADE")
    Repo.query!("DROP TABLE IF EXISTS public.users CASCADE")

    Repo.query!(
      "DROP FUNCTION IF EXISTS public.validate_booking_timeslot_24h(text, numeric, date, text)"
    )

    Repo.query!(
      "DROP FUNCTION IF EXISTS public.cleaner_has_booking_conflict(uuid, timestamptz, timestamptz, uuid)"
    )

    Repo.query!("DROP FUNCTION IF EXISTS public.compute_booking_pricing")

    Repo.query!("""
    CREATE TABLE public.users (
      id uuid PRIMARY KEY,
      email text,
      phone text,
      status text NOT NULL DEFAULT 'active'
    )
    """)

    Repo.query!("""
    CREATE TABLE public.properties (
      id uuid PRIMARY KEY,
      customer_id uuid NOT NULL
    )
    """)

    Repo.query!("""
    CREATE TABLE public.turnover_opportunities (
      id uuid PRIMARY KEY,
      property_id uuid NOT NULL REFERENCES public.properties(id),
      checkout_at timestamptz,
      next_checkin_at timestamptz,
      booking_id uuid,
      status text NOT NULL DEFAULT 'ready_to_book',
      updated_at timestamptz DEFAULT now()
    )
    """)

    Repo.query!("""
    CREATE TABLE public.profiles (
      id uuid PRIMARY KEY,
      user_id uuid,
      fullname text,
      firstname text,
      lastname text,
      avatar_url text
    )
    """)

    Repo.query!("DROP TABLE IF EXISTS public.service_categories CASCADE")

    Repo.query!("""
    CREATE TABLE public.service_categories (id integer PRIMARY KEY, slug text)
    """)

    Repo.query!("INSERT INTO public.service_categories (id, slug) VALUES (2, 'caregiving')")

    Repo.query!("""
    CREATE TABLE public.service_types (
      id integer PRIMARY KEY,
      name text NOT NULL,
      price numeric,
      active boolean NOT NULL DEFAULT true,
      specialty_slug text,
      category_id integer
    )
    """)

    Repo.query!(
      "INSERT INTO public.service_types (id, name, specialty_slug) VALUES (1, 'Regular Cleaning', 'regular_cleaning')"
    )

    Repo.query!(
      "INSERT INTO public.service_types (id, name, specialty_slug, category_id) VALUES (2, 'Child Care', 'child_care', 2)"
    )

    Repo.query!(
      "INSERT INTO public.service_types (id, name, specialty_slug, category_id) VALUES (3, 'Senior Care', 'senior_care', 2)"
    )

    Repo.query!("""
    CREATE TABLE public.cleaner_data (
      user_id uuid PRIMARY KEY,
      verified boolean NOT NULL DEFAULT false,
      status text NOT NULL DEFAULT 'pending',
      hourly_rate numeric,
      specialties text[],
      rating numeric,
      completed_jobs integer
    )
    """)

    Repo.query!("""
    CREATE TABLE public.bookings (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      customer_id uuid NOT NULL,
      cleaner_id uuid,
      direct_assigned_cleaner_id uuid,
      service_id integer NOT NULL,
      title text,
      status text NOT NULL DEFAULT 'pending',
      payment_status text NOT NULL DEFAULT 'pending',
      payment_method text,
      reference text,
      scheduled_date date,
      scheduled_time time,
      duration_hours numeric,
      visit_duration_hours numeric,
      duration_final numeric,
      address text,
      special_instructions text,
      final_amount_minor bigint,
      promotion_discount_minor integer DEFAULT 0,
      total_price numeric,
      currency text NOT NULL DEFAULT 'GHS',
      timezone text,
      timezone_name text,
      subscription_id uuid,
      customer_reminder_sent_at timestamptz,
      customer_reminder_claimed_at timestamptz,
      customer_reminder_7d_sent_at timestamptz,
      customer_reminder_7d_claimed_at timestamptz,
      customer_reminder_5d_sent_at timestamptz,
      customer_reminder_5d_claimed_at timestamptz,
      customer_reminder_48h_sent_at timestamptz,
      customer_reminder_48h_claimed_at timestamptz,
      customer_reminder_morning_sent_at timestamptz,
      customer_reminder_morning_claimed_at timestamptz,
      cleaner_reminder_sent_at timestamptz,
      cleaner_reminder_claimed_at timestamptz,
      core_amount_minor integer,
      same_day_surcharge_minor integer,
      weekend_surcharge_minor integer,
      recurring_discount_minor integer,
      is_same_day boolean,
      is_weekend boolean,
      pricing_version text,
      platform_fee numeric,
      tax_amount numeric,
      booking_cover boolean,
      booking_cover_amount numeric,
      work_rate_ghs_per_hour numeric,
      supplies_option text,
      supplies_allowance_minor integer,
      cleaner_earnings_minor integer,
      idempotency_key text,
      recurrence_interval text,
      booking_for_self boolean NOT NULL DEFAULT true,
      requires_key_or_access_code boolean NOT NULL DEFAULT false,
      site_contact_name text,
      site_contact_phone text,
      site_contact_relationship text,
      property_type text,
      occupant_present boolean,
      access_instructions text,
      customer_contact_phone text,
      turnover_guest_checkout_at timestamptz,
      turnover_next_checkin_at timestamptz,
      turnover_linen_handling text CHECK (
        turnover_linen_handling IS NULL
        OR turnover_linen_handling IN (
          'clean_linen_provided',
          'launder_on_site',
          'no_linen_change',
          'replace_no_wash',
          'wash_hang_dry',
          'wash_dry_repack_onsite',
          'no_bedding_replace'
        )
      ),
      turnover_restocking_notes text,
      turnover_source text,
      turnover_opportunity_id uuid,
      property_id uuid,
      home_size text,
      extra_task_ids text[],
      duration_adjustment numeric DEFAULT 0,
      service_duration_option_id uuid,
      booking_source text,
      created_at timestamptz NOT NULL DEFAULT now(),
      cancelled_at timestamptz,
      cancelled_by uuid,
      cancelled_by_role text,
      cancellation_tier text,
      cancellation_reason text,
      cancellation_reason_code text,
      updated_at timestamptz NOT NULL DEFAULT now(),
      billing_period_start date,
      covered_by_booking_id uuid
    )
    """)

    Repo.query!("""
    CREATE TABLE public.subscriptions (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      customer_id uuid NOT NULL,
      cleaner_id uuid,
      service_id integer NOT NULL,
      address text NOT NULL,
      duration_hours numeric NOT NULL,
      recurrence_interval text NOT NULL,
      amount integer NOT NULL,
      recurring_amount_minor integer,
      first_charge_amount_minor integer,
      pricing_version text,
      currency text,
      discount_type text,
      discount_rate_bps integer,
      status text NOT NULL DEFAULT 'pending',
      next_occurrence_date date,
      recurrence_anchor_date date,
      scheduled_time time,
      special_instructions text,
      paystack_plan_interval text,
      billing_mode text,
      home_size text,
      extra_task_ids text[],
      family_care_schedule jsonb
    )
    """)

    Repo.query!("""
    CREATE UNIQUE INDEX bookings_customer_idempotency_key_uidx
    ON public.bookings (customer_id, idempotency_key)
    WHERE idempotency_key IS NOT NULL
    """)

    Repo.query!("""
    CREATE UNIQUE INDEX bookings_family_care_period_visit_uidx
    ON public.bookings (subscription_id, billing_period_start, scheduled_date)
    WHERE billing_period_start IS NOT NULL
      AND status <> 'cancelled'
    """)

    Repo.query!("""
    CREATE TABLE public.payment_attempts (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      booking_id uuid NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
      reference text NOT NULL UNIQUE,
      status text NOT NULL DEFAULT 'initializing',
      amount_minor bigint NOT NULL,
      currency text NOT NULL DEFAULT 'GHS',
      failure_reason text,
      failed_at timestamptz,
      paid_at timestamptz,
      expires_at timestamptz,
      provider text NOT NULL DEFAULT 'paystack',
      stripe_payment_intent_id text,
      updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    Repo.query!("""
    CREATE TABLE public.cleaner_availability_exceptions (
      cleaner_id uuid NOT NULL,
      exception_date date NOT NULL
    )
    """)

    Repo.query!("""
    CREATE TABLE public.cleaner_weekday_blocks (
      cleaner_id uuid NOT NULL,
      day_of_week smallint NOT NULL CHECK (day_of_week BETWEEN 0 AND 6),
      PRIMARY KEY (cleaner_id, day_of_week)
    )
    """)

    Repo.query!("""
    CREATE FUNCTION public.validate_booking_timeslot_24h(
      text, numeric, date, text
    ) RETURNS boolean
    LANGUAGE sql AS $$ SELECT true $$
    """)

    Repo.query!("""
    CREATE FUNCTION public.cleaner_has_booking_conflict(
      uuid, timestamptz, timestamptz, uuid
    ) RETURNS boolean
    LANGUAGE sql AS $$ SELECT false $$
    """)

    Repo.query!("""
    CREATE FUNCTION public.compute_booking_pricing(
      p_service_id integer,
      p_duration_hours_raw numeric,
      p_scheduled_date date,
      p_service_timezone text,
      p_recurrence_interval text DEFAULT NULL,
      p_is_recurring boolean DEFAULT false,
      p_include_booking_cover boolean DEFAULT true,
      p_supplies_option text DEFAULT NULL,
      p_cleaner_id uuid DEFAULT NULL,
      p_extra_task_ids text[] DEFAULT NULL,
      p_service_duration_option_id uuid DEFAULT NULL,
      p_visit_duration_hours numeric DEFAULT NULL,
      p_cleaning_scan_id uuid DEFAULT NULL
    ) RETURNS TABLE (
      currency text,
      pricing_version text,
      duration_hours numeric,
      work_rate_ghs_per_hour numeric,
      subtotal_labor_major numeric,
      platform_fee_major numeric,
      booking_cover_major numeric,
      core_amount_minor integer,
      same_day_surcharge_minor integer,
      weekend_surcharge_minor integer,
      recurring_discount_minor integer,
      final_amount_minor integer,
      is_same_day boolean,
      is_weekend boolean,
      supplies_option text,
      supplies_allowance_minor integer,
      cleaner_earnings_minor integer,
      recurring_amount_minor integer,
      first_charge_amount_minor integer,
      discount_rate_bps integer
    )
    LANGUAGE sql AS $$
      SELECT
        'GHS',
        'test',
        p_duration_hours_raw,
        50::numeric,
        100::numeric,
        10::numeric,
        CASE WHEN COALESCE(p_include_booking_cover, true) THEN 5::numeric ELSE 0::numeric END,
        CASE WHEN COALESCE(p_include_booking_cover, true) THEN 19350 ELSE 18850 END,
        0,
        0,
        CASE WHEN p_is_recurring THEN 1500 ELSE 0 END,
        CASE WHEN COALESCE(p_include_booking_cover, true) THEN 19350 ELSE 18850 END,
        false,
        false,
        'customer_provided',
        0,
        15000,
        CASE WHEN p_is_recurring THEN 16448 ELSE NULL END,
        CASE WHEN p_is_recurring THEN 19350 ELSE NULL END,
        CASE WHEN p_is_recurring THEN 1500 ELSE NULL END
    $$
    """)

    Repo.query!("""
    CREATE FUNCTION public.compute_family_care_pricing(
      p_service_id integer,
      p_care_package text,
      p_child_count integer,
      p_scheduled_date date,
      p_frequency text,
      p_custom_daily_major numeric DEFAULT NULL,
      p_selected_day_count integer DEFAULT NULL,
      p_mobility boolean DEFAULT false,
      p_errands boolean DEFAULT false,
      p_appointments boolean DEFAULT false,
      p_weekdays text[] DEFAULT NULL
    ) RETURNS TABLE (
      pricing_version text,
      currency text,
      care_package text,
      child_count integer,
      duration_hours numeric,
      work_rate_ghs_per_hour numeric,
      base_daily_major numeric,
      children_surcharge_daily_major numeric,
      extras_surcharge_daily_major numeric,
      daily_major numeric,
      billable_days integer,
      subtotal_major numeric,
      frequency_discount_bps integer,
      frequency_discount_major numeric,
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
      cleaner_earnings_minor integer
    )
    LANGUAGE sql AS $$
      WITH quote AS (
        SELECT
          CASE
            WHEN p_frequency <> 'monthly' THEN 10000
            WHEN p_service_id = 3 AND p_care_package = 'half_day' THEN 200000
            WHEN p_service_id = 3 THEN 300000
            WHEN p_care_package = 'half_day' THEN 170000
            WHEN p_care_package = 'experienced' THEN 300000
            ELSE 250000
          END AS amount_minor,
          CASE
            WHEN p_frequency = 'monthly' THEN
              (
                SELECT count(*)::int
                FROM generate_series(
                  p_scheduled_date,
                  (date_trunc('month', p_scheduled_date) + interval '1 month - 1 day')::date,
                  '1 day'
                ) AS visit_day
                WHERE EXTRACT(ISODOW FROM visit_day) BETWEEN 1 AND 5
                   OR (
                     EXTRACT(ISODOW FROM visit_day) = 6
                     AND 'sat' = ANY (COALESCE(p_weekdays, ARRAY[]::text[]))
                   )
                   OR (
                     EXTRACT(ISODOW FROM visit_day) = 7
                     AND 'sun' = ANY (COALESCE(p_weekdays, ARRAY[]::text[]))
                   )
              )
            WHEN p_frequency IN ('weekly', 'custom') THEN
              GREATEST(
                1,
                LEAST(
                  7,
                  COALESCE(
                    NULLIF(p_selected_day_count, 0),
                    CASE WHEN p_frequency = 'weekly' THEN 7 ELSE 1 END
                  )
                )
              )
            ELSE 1
          END AS visit_count,
          CASE WHEN p_care_package = 'half_day' THEN 4 ELSE 8 END AS duration_hours
      )
      SELECT
        'family_care_v1',
        'GHS',
        p_care_package,
        p_child_count,
        quote.duration_hours::numeric,
        25::numeric,
        100::numeric,
        0::numeric,
        0::numeric,
        100::numeric,
        quote.visit_count,
        CASE WHEN p_frequency = 'monthly' THEN quote.amount_minor / 100.0 ELSE 100::numeric END,
        0,
        0::numeric,
        CASE WHEN p_frequency = 'monthly' THEN quote.amount_minor / 100.0 ELSE 100::numeric END,
        15::numeric,
        0::numeric,
        quote.amount_minor,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        quote.amount_minor,
        quote.amount_minor,
        quote.amount_minor,
        0,
        false,
        false,
        quote.duration_hours::numeric,
        8500
      FROM quote
    $$
    """)

    Repo.query!("""
    CREATE TABLE public.booking_refunds (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      booking_id uuid NOT NULL UNIQUE REFERENCES public.bookings(id) ON DELETE CASCADE,
      customer_id uuid NOT NULL,
      tier text NOT NULL,
      refund_percent integer NOT NULL,
      refund_amount_minor integer NOT NULL DEFAULT 0,
      paystack_transaction_reference text,
      paystack_refund_reference text,
      status text NOT NULL DEFAULT 'pending',
      failure_reason text,
      refund_attribution_role text,
      refund_reason_code text,
      created_at timestamptz NOT NULL DEFAULT now(),
      updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    Repo.query!("""
    CREATE TABLE public.direct_refund_requests (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      booking_id uuid NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
      status text NOT NULL DEFAULT 'requested',
      proposed_refund_amount_minor bigint,
      canonical_refunded_amount_minor_at_request bigint,
      created_at timestamptz NOT NULL DEFAULT now()
    )
    """)
  end
end
