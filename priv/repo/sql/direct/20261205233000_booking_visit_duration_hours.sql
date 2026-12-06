ALTER TABLE public.bookings
  ADD COLUMN IF NOT EXISTS visit_duration_hours numeric;
