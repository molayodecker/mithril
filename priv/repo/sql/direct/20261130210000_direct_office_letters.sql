-- Each office letter is its own draft. The older single letter is kept as the first draft.
CREATE TABLE IF NOT EXISTS public.direct_office_letters (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  letterhead text,
  from_name text,
  from_address text,
  client_name text,
  client_address text,
  body text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.direct_office_letters
  DROP CONSTRAINT IF EXISTS direct_office_letters_letterhead_length;

ALTER TABLE public.direct_office_letters
  ADD CONSTRAINT direct_office_letters_letterhead_length
  CHECK (letterhead IS NULL OR char_length(letterhead) <= 180);

ALTER TABLE public.direct_office_letters
  DROP CONSTRAINT IF EXISTS direct_office_letters_from_name_length;

ALTER TABLE public.direct_office_letters
  ADD CONSTRAINT direct_office_letters_from_name_length
  CHECK (from_name IS NULL OR char_length(from_name) <= 120);

ALTER TABLE public.direct_office_letters
  DROP CONSTRAINT IF EXISTS direct_office_letters_from_address_length;

ALTER TABLE public.direct_office_letters
  ADD CONSTRAINT direct_office_letters_from_address_length
  CHECK (from_address IS NULL OR char_length(from_address) <= 500);

ALTER TABLE public.direct_office_letters
  DROP CONSTRAINT IF EXISTS direct_office_letters_client_name_length;

ALTER TABLE public.direct_office_letters
  ADD CONSTRAINT direct_office_letters_client_name_length
  CHECK (client_name IS NULL OR char_length(client_name) <= 120);

ALTER TABLE public.direct_office_letters
  DROP CONSTRAINT IF EXISTS direct_office_letters_client_address_length;

ALTER TABLE public.direct_office_letters
  ADD CONSTRAINT direct_office_letters_client_address_length
  CHECK (client_address IS NULL OR char_length(client_address) <= 500);

ALTER TABLE public.direct_office_letters
  DROP CONSTRAINT IF EXISTS direct_office_letters_body_length;

ALTER TABLE public.direct_office_letters
  ADD CONSTRAINT direct_office_letters_body_length
  CHECK (body IS NULL OR char_length(body) <= 4000);

INSERT INTO public.direct_office_letters (
  letterhead, from_name, from_address, client_name, client_address, body, updated_at
)
SELECT letterhead, from_name, from_address, client_name, client_address, body, updated_at
FROM public.direct_letter_settings
WHERE id IS TRUE
  AND NOT EXISTS (SELECT 1 FROM public.direct_office_letters)
  AND (
    nullif(btrim(coalesce(letterhead, '')), '') IS NOT NULL
    OR nullif(btrim(coalesce(from_name, '')), '') IS NOT NULL
    OR nullif(btrim(coalesce(from_address, '')), '') IS NOT NULL
    OR nullif(btrim(coalesce(client_name, '')), '') IS NOT NULL
    OR nullif(btrim(coalesce(client_address, '')), '') IS NOT NULL
    OR nullif(btrim(coalesce(body, '')), '') IS NOT NULL
  );
