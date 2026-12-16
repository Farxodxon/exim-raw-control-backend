-- ============================================================
-- 019: Material income source (import/local)
-- ============================================================
-- Adds material_incomes.source with default 'import'.
-- Idempotent: ADD COLUMN IF NOT EXISTS and a guarded CHECK constraint.
-- Existing rows and columns are preserved.
-- ============================================================

BEGIN;

SET LOCAL search_path TO public;

-- ------------------------------------------------------------
-- 1) Source column
-- ------------------------------------------------------------
ALTER TABLE public.material_incomes
  ADD COLUMN IF NOT EXISTS source TEXT NOT NULL DEFAULT 'import';

-- ------------------------------------------------------------
-- 2) Allowed values
-- ------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.material_incomes'::regclass
      AND conname = 'material_incomes_source_check'
      AND contype = 'c'
  ) THEN
    ALTER TABLE public.material_incomes
      ADD CONSTRAINT material_incomes_source_check
      CHECK (source IN ('import', 'local'));
  END IF;
END $$;

COMMIT;
