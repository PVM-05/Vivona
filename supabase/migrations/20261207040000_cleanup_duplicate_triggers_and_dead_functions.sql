-- ==============================================================================
-- Migration #59: Cleanup Duplicate BEFORE UPDATE Triggers & Dead Legacy Functions
-- ==============================================================================

-- 1. Drop 4 duplicate updated_at triggers (each table already has *_modtime -> update_modified_column())
DROP TRIGGER IF EXISTS trigger_set_updated_at_amenity_bookings ON public.amenity_bookings;
DROP TRIGGER IF EXISTS trigger_set_updated_at_amenities ON public.building_amenities;
DROP TRIGGER IF EXISTS trigger_set_updated_at_invoices ON public.invoices;
DROP TRIGGER IF EXISTS trigger_set_updated_at_users ON public.users;

-- 2. Drop duplicate user security trigger superseded by trg_enforce_user_security_immutability
DROP TRIGGER IF EXISTS trg_protect_user_sensitive_fields ON public.users;

-- 3. Drop the 2 now-unreferenced duplicate trigger functions
DROP FUNCTION IF EXISTS public.set_updated_at();
DROP FUNCTION IF EXISTS public.protect_user_sensitive_fields();

-- 4. Drop 15 dead/legacy public functions (0 references in Flutter app, Edge Functions, triggers, RLS policies, or other RPCs)
DROP FUNCTION IF EXISTS public.simulate_unified_payment(uuid, text, text, text, text);
DROP FUNCTION IF EXISTS public.get_current_user_role();
DROP FUNCTION IF EXISTS public.is_accountant();
DROP FUNCTION IF EXISTS public.is_admin_or_accountant();
DROP FUNCTION IF EXISTS public.is_staff();
DROP FUNCTION IF EXISTS public.is_technician();
DROP FUNCTION IF EXISTS public.check_user_active_and_unlocked();
DROP FUNCTION IF EXISTS public.prevent_role_self_escalation();
DROP FUNCTION IF EXISTS public.trigger_notify_on_new_invoice();
DROP FUNCTION IF EXISTS public.generate_bulk_resident_activations(uuid);
DROP FUNCTION IF EXISTS public.charge_issue_materials_to_invoice(uuid, uuid);
DROP FUNCTION IF EXISTS public.generate_receipt_number(uuid);
DROP FUNCTION IF EXISTS public.get_effective_fee_schedule(text, date);
DROP FUNCTION IF EXISTS public.import_apartments_batch(uuid, jsonb);
DROP FUNCTION IF EXISTS public.import_residents_batch(jsonb);
