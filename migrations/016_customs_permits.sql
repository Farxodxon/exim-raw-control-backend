-- ============================================================
-- 016: Customs permits (ruxsatnoma modeli)
-- ============================================================
-- Manba: RASXOD_DEKLARATSIYA_DIZAYN.md, Variant B / 2A.2.
-- Idempotent: CREATE TABLE / ADD COLUMN / CREATE INDEX IF NOT EXISTS
-- va DO-blok orqali FK faqat mavjud bo'lmasa qo'shiladi.
-- ============================================================

BEGIN;

SET LOCAL search_path TO public;

-- ------------------------------------------------------------
-- 0) Old shart: legacy xom-ashyo va kirim jadvallari mavjud bo'lishi kerak
-- ------------------------------------------------------------
DO $$
BEGIN
  IF to_regclass('public.raw_materials') IS NULL THEN
    RAISE EXCEPTION
      'public.raw_materials topilmadi. Avval legacy setup bajarilishi kerak.';
  END IF;

  IF to_regclass('public.material_incomes') IS NULL THEN
    RAISE EXCEPTION
      'public.material_incomes topilmadi. Avval legacy setup bajarilishi kerak.';
  END IF;
END $$;

-- ------------------------------------------------------------
-- 1) Ruxsatnoma sarlavhalari
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS customs_permits (
  id            SERIAL PRIMARY KEY,
  permit_number TEXT NOT NULL UNIQUE,
  permit_date   DATE,
  valid_until   DATE,
  contract_ids  TEXT[] NOT NULL DEFAULT '{}',
  notes         TEXT,
  created_at    TIMESTAMPTZ DEFAULT now()
);

-- ------------------------------------------------------------
-- 2) Ruxsatnoma xom-ashyo qatorlari
-- raw_materials.id SERIAL -> INTEGER; o'chirilganda mapping saqlanadi.
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS permit_materials (
  id              SERIAL PRIMARY KEY,
  permit_id       INTEGER NOT NULL
                    REFERENCES customs_permits(id) ON DELETE CASCADE,
  line_no         INT,
  name            TEXT NOT NULL,
  tnved           TEXT,
  net_kg          NUMERIC(14,6),
  value_usd       NUMERIC(14,2),
  section         TEXT CHECK (section IN ('import', 'local')),
  raw_material_id INT REFERENCES raw_materials(id) ON DELETE SET NULL,
  UNIQUE (permit_id, line_no)
);

-- ------------------------------------------------------------
-- 3) Ruxsatnoma mahsulotlari
-- Repositoryda public.products.barcode ustunining DDL turi hamda UNIQUE
-- cheklovi topilmadi. TEXT spetsifikatsiya bo'yicha qoldirildi; FK yo'q.
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS permit_products (
  id              SERIAL PRIMARY KEY,
  permit_id       INTEGER NOT NULL
                    REFERENCES customs_permits(id) ON DELETE CASCADE,
  product_barcode TEXT NOT NULL,
  UNIQUE (permit_id, product_barcode)
);

-- ------------------------------------------------------------
-- 4) Kirim lotini ruxsatnomaga bog'lash
-- ------------------------------------------------------------
ALTER TABLE material_incomes
  ADD COLUMN IF NOT EXISTS permit_id INT NULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.material_incomes'::regclass
      AND conname = 'fk_material_incomes_permit'
      AND contype = 'f'
  ) THEN
    ALTER TABLE public.material_incomes
      ADD CONSTRAINT fk_material_incomes_permit
      FOREIGN KEY (permit_id)
      REFERENCES public.customs_permits(id)
      ON DELETE RESTRICT;
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_material_incomes_permit
  ON material_incomes(permit_id);

COMMIT;

-- ============================================================
-- Neon tekshiruv so'rovi (kutilgan: jadvallar=3, ustunlar=20,
-- belgilangan indekslar=7; qo'shimcha mavjud indekslar sanalmaydi).
-- ============================================================
-- SELECT
--   (SELECT count(*)
--      FROM information_schema.tables
--     WHERE table_schema = 'public'
--       AND table_name IN ('customs_permits', 'permit_materials', 'permit_products')
--   ) AS permit_tables,
--   (SELECT count(*)
--      FROM information_schema.columns
--     WHERE table_schema = 'public'
--       AND ((table_name = 'customs_permits' AND column_name IN
--               ('id', 'permit_number', 'permit_date', 'valid_until', 'contract_ids', 'notes', 'created_at'))
--         OR (table_name = 'permit_materials' AND column_name IN
--               ('id', 'permit_id', 'line_no', 'name', 'tnved', 'net_kg', 'value_usd', 'section', 'raw_material_id'))
--         OR (table_name = 'permit_products' AND column_name IN
--               ('id', 'permit_id', 'product_barcode'))
--         OR (table_name = 'material_incomes' AND column_name = 'permit_id'))
--   ) AS permit_columns,
--   (SELECT count(*)
--      FROM pg_indexes
--     WHERE schemaname = 'public'
--       AND indexname IN (
--         'customs_permits_pkey', 'customs_permits_permit_number_key',
--         'permit_materials_pkey', 'permit_materials_permit_id_line_no_key',
--         'permit_products_pkey', 'permit_products_permit_id_product_barcode_key',
--         'idx_material_incomes_permit')
--   ) AS permit_indexes;
