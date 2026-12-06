-- Migration: Dọn dẹp 5 index trùng lặp/tiền tố dư thừa và 2 đối tượng legacy không còn tham chiếu

-- 1. Index trùng 100% với unique index uq_payment_transactions_idempotency_key
DROP INDEX IF EXISTS public.idx_payment_transactions_idempotency_key;

-- 2. Các index đơn cột bị bao phủ hoàn toàn bởi composite/unique index có cùng tiền tố
DROP INDEX IF EXISTS public.idx_invoices_status;
DROP INDEX IF EXISTS public.idx_mft_building;
DROP INDEX IF EXISTS public.idx_parking_slots_building;
DROP INDEX IF EXISTS public.idx_resident_activations_phone;

-- 3. Bảng/View legacy không còn tham chiếu ở app, Edge Functions hay RPC
DROP VIEW IF EXISTS public.v_parcels_secure;
DROP TABLE IF EXISTS public._applied_migrations;
