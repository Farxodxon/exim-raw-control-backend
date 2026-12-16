-- ============================================================
-- 018: Customs posts reference table (bojxona postlari)
-- ============================================================
-- Idempotent: CREATE TABLE IF NOT EXISTS + seed ON CONFLICT DO NOTHING.
-- ============================================================

BEGIN;

SET LOCAL search_path TO public;

CREATE TABLE IF NOT EXISTS public.customs_posts (
  code           TEXT PRIMARY KEY CHECK (code ~ '^[0-9]{5}$'),
  name           TEXT NOT NULL,
  department     TEXT,
  transport      TEXT,
  specialization TEXT,
  address        TEXT,
  note           TEXT,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO public.customs_posts
  (code, name, department, transport, specialization, address, note)
VALUES
  ('26002', 'Toshkent-tovar TIF bojxona posti', 'Toshkent shahar bojxona boshqarmasi', 'Temir yo''l / Avto', 'Temir yo''l orqali keladigan konteyner va vagon yuklarini, shuningdek avtotransport yuklarini rasmiylashtirish', 'Toshkent sh., Yashnobod tumani, Ma''rifat MFY (Toshkent vokzali yuk stansiyasi hududi)', 'Ichki TIF posti'),
  ('26003', 'Ark buloq TIF bojxona posti', 'Toshkent shahar bojxona boshqarmasi', 'Avtotransport (Fura)', 'Xalqaro avtomobil tashuvlarida keladigan tijorat yuklari va bojxona omborlariga xizmat ko''rsatish', 'Toshkent vil., Zangiota tumani, Tariqteshar MFY, M-39 trassasi, 54-uy (Ark buloq logistika markazi)', 'Ichki TIF posti'),
  ('26004', 'Chuqursoy TIF bojxona posti', 'Toshkent shahar bojxona boshqarmasi', 'Temir yo''l / Avto', 'Shimoliy temir yo''l tuguniga keluvchi yirik hajmdagi vagon va konteyner yuklarini rasmiylashtirish', 'Toshkent sh., Olmazor tumani, Chuqursoy ko''chasi, 92B-uy (Chuqursoy stansiyasi hududi)', 'Ichki TIF posti'),
  ('26013', 'Chuqursoy texnik idora chegara bojxona posti', 'Toshkent shahar bojxona boshqarmasi', 'Temir yo''l (Chegara)', 'Temir yo''l chegarasini kesib o''tuvchi yuk poyezdlarini birlamchi bojxona nazoratidan o''tkazish', 'Toshkent sh., Olmazor tumani (Chuqursoy stansiyasi hududi)', 'Chegara posti'),
  ('27001', 'Avia yuklar TIF bojxona posti', 'Toshkent-AERO ixtisoslashtirilgan bojxona kompleksi', 'Aviatsiya (Aeroport)', 'Toshkent xalqaro aeroporti orqali havo yo''li bilan keladigan tijorat yuklarini rasmiylashtirish', 'Toshkent sh., Sirg''ali tumani, Toshkent xalqaro aeroporti yuk terminali', 'Avia yuklar (BYuD)'),
  ('27002', 'Islom Karimov nomidagi Toshkent xalqaro aeroporti chegara posti', 'Toshkent-AERO ixtisoslashtirilgan bojxona kompleksi', 'Aviatsiya (Yo''lovchi/Bagaj)', 'Xalqaro reyslar yo''lovchilari va ularning qo''l yuki/bagajini bojxona nazoratidan o''tkazish', 'Toshkent sh., Sirg''ali tumani, Toshkent xalqaro aeroporti', 'Chegara posti')
ON CONFLICT (code) DO NOTHING;

COMMIT;
