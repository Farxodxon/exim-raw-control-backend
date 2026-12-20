-- ============================================================
-- 021: Drop unused tables
-- ============================================================
-- Reason: consumption_history and product_raw_mapping are not used in code,
-- contain 0 rows in production, and have no incoming foreign keys.
-- Idempotent: DROP TABLE IF EXISTS is safe to run multiple times.
-- Does not touch v_income_balances or v_expense_alloc_mismatch.
-- ============================================================

BEGIN;

SET LOCAL search_path TO public;

DROP TABLE IF EXISTS public.consumption_history;
DROP TABLE IF EXISTS public.product_raw_mapping;

COMMIT;
