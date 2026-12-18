-- ============================================================
-- 020: Xom-ashyo o'chirishini FK RESTRICT ga o'tkazish
-- ============================================================
-- material_incomes, material_expenses, product_materials jadvallaridagi
-- raw_material_id -> raw_materials(id) cheklovini ON DELETE CASCADE dan
-- ON DELETE RESTRICT ga o'zgartir. Idempotent: ikkinta marta ishga
-- tushirsa ham xato bermaydi; allaqachon RESTRICT bo'lsa o'tkazib yuboradi.
-- permit_materials va permit_material_alerts FK'lariga tegmaslikda.
-- ============================================================

BEGIN;

SET LOCAL search_path TO public;

-- ------------------------------------------------------------
-- material_incomes.raw_material_id FK -> RESTRICT
-- OLDIN tekshiruv:
--   SELECT con.conname, pg_get_constraintdef(con.oid)
--     FROM pg_constraint con
--     WHERE con.conrelid = 'public.material_incomes'::regclass
--       AND con.contype = 'f'
--       AND con.conname LIKE '%raw_material_id_fkey';
-- KEYIN tekshiruv (constraint allaqachon ON DELETE RESTRICT):
--   SELECT pg_get_constraintdef(...) LIKE '%ON DELETE RESTRICT%'
-- ------------------------------------------------------------
DO $$
DECLARE
  v_conname text;
  v_def     text;
BEGIN
  SELECT con.conname, pg_get_constraintdef(con.oid)
    INTO v_conname, v_def
    FROM pg_constraint con
    WHERE con.conrelid = 'public.material_incomes'::regclass
      AND con.contype = 'f'
      AND con.conname LIKE '%raw_material_id_fkey'
    LIMIT 1;

  IF v_conname IS NOT NULL AND v_def NOT LIKE '%ON DELETE RESTRICT%' THEN
    EXECUTE format(
      'ALTER TABLE public.material_incomes DROP CONSTRAINT %I,'
      'ADD CONSTRAINT %I FOREIGN KEY (raw_material_id) '
      'REFERENCES public.raw_materials(id) ON DELETE RESTRICT',
      v_conname, v_conname
    );
  ELSIF v_conname IS NULL THEN
    RAISE EXCEPTION 'FK topilmadi: material_incomes';
  END IF;
END $$;

-- ------------------------------------------------------------
-- material_expenses.raw_material_id FK -> RESTRICT
-- ------------------------------------------------------------
DO $$
DECLARE
  v_conname text;
  v_def     text;
BEGIN
  SELECT con.conname, pg_get_constraintdef(con.oid)
    INTO v_conname, v_def
    FROM pg_constraint con
    WHERE con.conrelid = 'public.material_expenses'::regclass
      AND con.contype = 'f'
      AND con.conname LIKE '%raw_material_id_fkey'
    LIMIT 1;

  IF v_conname IS NOT NULL AND v_def NOT LIKE '%ON DELETE RESTRICT%' THEN
    EXECUTE format(
      'ALTER TABLE public.material_expenses DROP CONSTRAINT %I,'
      'ADD CONSTRAINT %I FOREIGN KEY (raw_material_id) '
      'REFERENCES public.raw_materials(id) ON DELETE RESTRICT',
      v_conname, v_conname
    );
  ELSIF v_conname IS NULL THEN
    RAISE EXCEPTION 'FK topilmadi: material_expenses';
  END IF;
END $$;

-- ------------------------------------------------------------
-- product_materials.raw_material_id FK -> RESTRICT
-- ------------------------------------------------------------
DO $$
DECLARE
  v_conname text;
  v_def     text;
BEGIN
  SELECT con.conname, pg_get_constraintdef(con.oid)
    INTO v_conname, v_def
    FROM pg_constraint con
    WHERE con.conrelid = 'public.product_materials'::regclass
      AND con.contype = 'f'
      AND con.conname LIKE '%raw_material_id_fkey'
    LIMIT 1;

  IF v_conname IS NOT NULL AND v_def NOT LIKE '%ON DELETE RESTRICT%' THEN
    EXECUTE format(
      'ALTER TABLE public.product_materials DROP CONSTRAINT %I,'
      'ADD CONSTRAINT %I FOREIGN KEY (raw_material_id) '
      'REFERENCES public.raw_materials(id) ON DELETE RESTRICT',
      v_conname, v_conname
    );
  ELSIF v_conname IS NULL THEN
    RAISE EXCEPTION 'FK topilmadi: product_materials';
  END IF;
END $$;

COMMIT;
