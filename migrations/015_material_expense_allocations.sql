-- ============================================================
-- 015: Rasxodni deklaratsiya (kirim) lotlariga FIFO taqsimlash
-- ============================================================
-- Schema: public
-- Manba: RASXOD_DEKLARATSIYA_DIZAYN.md, 2.3 va 2.4.
--
-- Maqsad:
--   * material_expense_allocations jadvalini qo'shish
--   * FIFO va qoldiq hisoblari uchun indekslar
--   * material_expenses.quantity_kg ni mg aniqligi uchun kengaytirish
--
-- IDEMPOTENT: bir necha marta ishga tushirsa ham xato bermaydi.
-- Legacy income_id/quantity_kg sxemasi quantity_mg ga mos kelmasa, faqat
-- bo'sh jadval tashlanadi; bo'sh bo'lmasa qo'lda ko'rib chiqish kerak.
-- Legacy viewlar va trigger/funksiya bo'sh jadval bilan birga tashlanadi.
-- Ular yangi sxema uchun quyida qayta yaratiladi.
--
-- TAXMIN: hujjatning 2.4-bandidagi to'liq 015 variantida bazaviy
--   jadvallarni (raw_materials, material_incomes, product_materials,
--   material_expenses) IF NOT EXISTS bilan yaratish ham bor. Bu faylda
--   ular qayta yaratilmaydi; faqat mavjudligi tekshiriladi va legacy
--   setup (orders + /api/setup-materials) allaqachon bajarilgan deb
--   qabul qilinadi. material_expenses.quantity_kg ni
--   DECIMAL(12,3) -> DECIMAL(15,6) kengaytirish endi kiritilgan.
-- ============================================================

BEGIN;

-- Barcha jadvallar public sxemada (fh emas)
SET LOCAL search_path TO public;

-- ------------------------------------------------------------
-- 0) Old shart: legacy jadvallar mavjud bo'lishi kerak
-- ------------------------------------------------------------
DO $$
BEGIN
  IF to_regclass('public.orders') IS NULL THEN
    RAISE EXCEPTION
      'public.orders topilmadi. Avval legacy setup bajarilishi kerak.';
  END IF;

  IF to_regclass('public.material_expenses') IS NULL THEN
    RAISE EXCEPTION
      'public.material_expenses topilmadi. Avval /api/setup-materials bajarilishi kerak.';
  END IF;

  IF to_regclass('public.material_incomes') IS NULL THEN
    RAISE EXCEPTION
      'public.material_incomes topilmadi. Avval /api/setup-materials bajarilishi kerak.';
  END IF;
END $$;

-- ------------------------------------------------------------
-- Eski allocation sxemasini faqat bo'sh bo'lsa olib tashlash
-- ------------------------------------------------------------
DO $$
DECLARE
  allocation_count BIGINT;
BEGIN
  IF to_regclass('public.material_expense_allocations') IS NOT NULL
     AND NOT EXISTS (
       SELECT 1
       FROM information_schema.columns
       WHERE table_schema = 'public'
         AND table_name = 'material_expense_allocations'
         AND column_name = 'quantity_mg'
     ) THEN
    EXECUTE 'SELECT count(*) FROM public.material_expense_allocations'
      INTO allocation_count;

    IF allocation_count = 0 THEN
      DROP VIEW IF EXISTS public.v_expense_alloc_mismatch;
      DROP VIEW IF EXISTS public.v_income_balances;
      DROP TRIGGER IF EXISTS trg_alloc_not_overdrawn ON public.material_expense_allocations;
      DROP FUNCTION IF EXISTS public.trg_check_income_not_overdrawn();
      DROP TABLE public.material_expense_allocations;
    ELSE
      RAISE EXCEPTION
        'Eski material_expense_allocations bo''sh emas, qo''lda ko''rib chiq.';
    END IF;
  END IF;
END $$;

-- ------------------------------------------------------------
-- 1) Allocation jadvali (2.3)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS material_expense_allocations (
  id                  SERIAL PRIMARY KEY,
  expense_id          INTEGER NOT NULL
                        REFERENCES material_expenses(id) ON DELETE CASCADE,
  material_income_id  INTEGER NOT NULL
                        REFERENCES material_incomes(id) ON DELETE RESTRICT,
  quantity_mg         BIGINT NOT NULL CHECK (quantity_mg > 0),
  created_at          TIMESTAMP NOT NULL DEFAULT NOW()
);

-- Bir rasxod bir kirimdan faqat bitta bo'lak olishi mumkin.
-- (FIFO bir o'tishda har lotdan bir marta oladi.)
CREATE UNIQUE INDEX IF NOT EXISTS uq_mea_expense_income
  ON material_expense_allocations(expense_id, material_income_id);

CREATE INDEX IF NOT EXISTS idx_mea_material_income
  ON material_expense_allocations(material_income_id);

-- FIFO uchun: material + sana + yaratilish tartibi
CREATE INDEX IF NOT EXISTS idx_material_incomes_fifo
  ON material_incomes(raw_material_id, income_date, created_at, id);

-- Qayta hisoblash / hisobot uchun
CREATE INDEX IF NOT EXISTS idx_material_expenses_order
  ON material_expenses(order_id);

-- ------------------------------------------------------------
-- 1a) Allocation views va overdrawn trigger
-- ------------------------------------------------------------
CREATE OR REPLACE VIEW public.v_expense_alloc_mismatch AS
SELECT e.id AS expense_id,
       e.order_id,
       e.raw_material_id,
       e.quantity_kg,
       COALESCE(sum(a.quantity_mg), 0)::numeric / 1000000 AS allocated_kg
FROM public.material_expenses e
LEFT JOIN public.material_expense_allocations a ON a.expense_id = e.id
GROUP BY e.id
HAVING e.quantity_kg <> COALESCE(sum(a.quantity_mg), 0)::numeric / 1000000;

CREATE OR REPLACE VIEW public.v_income_balances AS
SELECT i.id AS income_id,
       i.raw_material_id,
       i.doc_number,
       COALESCE(i.income_date, i.created_at::date) AS income_date,
       i.netto_kg,
       COALESCE(sum(a.quantity_mg), 0)::numeric / 1000000 AS spent_kg,
       i.netto_kg - COALESCE(sum(a.quantity_mg), 0)::numeric / 1000000 AS remaining_kg
FROM public.material_incomes i
LEFT JOIN public.material_expense_allocations a
  ON a.material_income_id = i.id
GROUP BY i.id;

CREATE OR REPLACE FUNCTION public.trg_check_income_not_overdrawn()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  v_netto_kg NUMERIC;
  v_spent_mg NUMERIC;
BEGIN
  SELECT i.netto_kg
    INTO v_netto_kg
  FROM public.material_incomes i
  WHERE i.id = NEW.material_income_id;

  IF v_netto_kg IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT COALESCE(sum(a.quantity_mg), 0)
    INTO v_spent_mg
  FROM public.material_expense_allocations a
  WHERE a.material_income_id = NEW.material_income_id;

  IF v_spent_mg > round(v_netto_kg * 1000000) THEN
    RAISE EXCEPTION
      'Deklaratsiya % qoldig''i yetmaydi: kirim %, sarf %',
      NEW.material_income_id,
      round(v_netto_kg * 1000000) / 1000000,
      v_spent_mg / 1000000
      USING ERRCODE = '23514';
  END IF;

  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_alloc_not_overdrawn ON material_expense_allocations;
CREATE CONSTRAINT TRIGGER trg_alloc_not_overdrawn
AFTER INSERT OR UPDATE ON material_expense_allocations
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW
EXECUTE FUNCTION public.trg_check_income_not_overdrawn();

-- ------------------------------------------------------------
-- 2) material_expenses.quantity_kg kengaytirish
-- ------------------------------------------------------------
-- 12,3 -> 15,6: mavjud qiymatlar aniq o'tadi, yangi rasxodlar mg aniqligida
-- ALTER COLUMN katta jadvalda qisqa ACCESS EXCLUSIVE lock oladi.
-- 18 520 qator uchun odatda tez, lekin baribir past trafik oynasida
-- bajarilishi kerak (hujjat 2.4).
DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'material_expenses'
      AND column_name = 'quantity_kg'
      AND numeric_precision = 12
      AND numeric_scale = 3
  ) THEN
    ALTER TABLE material_expenses
      ALTER COLUMN quantity_kg TYPE DECIMAL(15,6);
  END IF;
END $$;

COMMIT;
