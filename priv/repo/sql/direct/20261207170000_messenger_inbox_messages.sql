CREATE TABLE IF NOT EXISTS public.messenger_inbox_messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  direction text NOT NULL,
  psid text NOT NULL,
  body text NOT NULL,
  external_id text,
  page_id text,
  sender_name text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS messenger_inbox_messages_external_id_idx
  ON public.messenger_inbox_messages (external_id)
  WHERE external_id IS NOT NULL;

ALTER TABLE public.messenger_inbox_messages
  ADD COLUMN IF NOT EXISTS event_at timestamptz;
