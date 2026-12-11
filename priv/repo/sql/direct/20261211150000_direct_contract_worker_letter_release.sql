-- Applied by scripts/apply_direct_schema.sh with the rest of priv/repo/sql/direct.
-- A sent engagement letter stays after the worker row is removed. The public
-- letter remains, and the assignment link is cleared so Remove can delete the row.

ALTER TABLE public.direct_contract_worker_letters
  DROP CONSTRAINT IF EXISTS direct_contract_worker_letters_assignment_id_fkey;

ALTER TABLE public.direct_contract_worker_letters
  ALTER COLUMN assignment_id DROP NOT NULL;

ALTER TABLE public.direct_contract_worker_letters
  ADD CONSTRAINT direct_contract_worker_letters_assignment_id_fkey
  FOREIGN KEY (assignment_id)
  REFERENCES public.direct_contract_assignments(id)
  ON DELETE SET NULL;
