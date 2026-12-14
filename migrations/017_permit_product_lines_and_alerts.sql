-- ============================================================
-- 017: Permit product lines and material exhaustion alerts
-- ============================================================
-- Depends on migrations/016_customs_permits.sql.
-- Idempotent: CREATE TABLE / ADD COLUMN / CREATE INDEX IF NOT EXISTS;
-- foreign keys are guarded by constraint name in DO blocks.
-- Existing rows and columns are preserved.
-- ============================================================

BEGIN;

SET LOCAL search_path TO public;

-- ------------------------------------------------------------
-- 1) Product limits/metadata for each customs permit
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS permit_product_lines (
  id          SERIAL PRIMARY KEY,
  permit_id   INTEGER NOT NULL
                REFERENCES customs_permits(id) ON DELETE CASCADE,
  line_name   TEXT NOT NULL,
  tnved       TEXT,
  qty_pcs     BIGINT CHECK (qty_pcs >= 0),
  net_kg      NUMERIC(14,6) CHECK (net_kg >= 0),
  value_usd   NUMERIC(14,2) CHECK (value_usd >= 0),
  CONSTRAINT uq_permit_product_lines_permit_name
    UNIQUE (permit_id, line_name),
  -- Required as the referenced key for the permit-scoped composite FK below.
  CONSTRAINT uq_permit_product_lines_permit_id
    UNIQUE (permit_id, id)
);

-- ------------------------------------------------------------
-- 2) Optionally attach a permit product barcode to its declared line.
-- The composite FK prevents linking to a line belonging to another permit.
-- ------------------------------------------------------------
ALTER TABLE public.permit_products
  ADD COLUMN IF NOT EXISTS line_id INTEGER NULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.permit_products'::regclass
      AND conname = 'fk_permit_products_permit_line'
      AND contype = 'f'
  ) THEN
    ALTER TABLE public.permit_products
      ADD CONSTRAINT fk_permit_products_permit_line
      FOREIGN KEY (permit_id, line_id)
      REFERENCES public.permit_product_lines(permit_id, id)
      ON DELETE CASCADE;
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_permit_products_permit_line
  ON public.permit_products(permit_id, line_id);

-- ------------------------------------------------------------
-- 3) Material exhaustion alerts
-- raw_materials.id is SERIAL (INTEGER); delete dependent alerts with material.
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS permit_material_alerts (
  id               SERIAL PRIMARY KEY,
  permit_id        INTEGER NOT NULL
                     REFERENCES customs_permits(id) ON DELETE CASCADE,
  raw_material_id  INTEGER NOT NULL
                     REFERENCES raw_materials(id) ON DELETE CASCADE,
  exhausted_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  acknowledged_at  TIMESTAMPTZ NULL,
  UNIQUE (permit_id, raw_material_id)
);

COMMIT;
