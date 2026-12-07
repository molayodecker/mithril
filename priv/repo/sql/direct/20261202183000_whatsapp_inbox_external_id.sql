-- Cloud API coexistence echoes and history webhooks retry. The provider
-- message id keeps those retries from landing twice in the staff inbox.

ALTER TABLE public.whatsapp_inbox_messages
  ADD COLUMN IF NOT EXISTS external_id text;

CREATE UNIQUE INDEX IF NOT EXISTS whatsapp_inbox_messages_external_id_idx
  ON public.whatsapp_inbox_messages (external_id)
  WHERE external_id IS NOT NULL;
