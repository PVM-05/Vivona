-- Migration: Trigger tự động gọi Edge Function send-fcm-notification qua pg_net khi có thông báo mới
-- Đọc URL & x-webhook-secret từ Supabase Vault (không hardcode secret/URL trong SQL)

CREATE OR REPLACE FUNCTION public.dispatch_fcm_notification_webhook()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_webhook_url text;
  v_webhook_secret text;
BEGIN
  IF NEW.user_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT decrypted_secret
    INTO v_webhook_url
    FROM vault.decrypted_secrets
   WHERE name = 'fcm_webhook_url'
   LIMIT 1;

  SELECT decrypted_secret
    INTO v_webhook_secret
    FROM vault.decrypted_secrets
   WHERE name = 'fcm_webhook_secret'
   LIMIT 1;

  -- Bỏ qua an toàn ở môi trường local/CI chưa cấu hình Vault
  IF coalesce(v_webhook_url, '') = '' OR coalesce(v_webhook_secret, '') = '' THEN
    RETURN NEW;
  END IF;

  BEGIN
    PERFORM net.http_post(
      url := v_webhook_url,
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
        'x-webhook-secret', v_webhook_secret
      ),
      body := jsonb_build_object(
        'type', 'INSERT',
        'table', 'notifications',
        'schema', 'public',
        'record', jsonb_build_object(
          'id', NEW.id,
          'user_id', NEW.user_id,
          'building_id', NEW.building_id,
          'apartment_id', NEW.apartment_id,
          'title', NEW.title,
          'body', NEW.body,
          'type', NEW.type,
          'created_at', NEW.created_at
        )
      ),
      timeout_milliseconds := 5000
    );
  EXCEPTION WHEN OTHERS THEN
    -- Không để lỗi mạng/pg_net làm rollback giao dịch nghiệp vụ (hóa đơn, phản ánh, thông báo...)
    RAISE WARNING '[dispatch_fcm_notification_webhook] failed to enqueue HTTP request: %', SQLERRM;
  END;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.dispatch_fcm_notification_webhook() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_notifications_dispatch_fcm ON public.notifications;
CREATE TRIGGER trg_notifications_dispatch_fcm
  AFTER INSERT ON public.notifications
  FOR EACH ROW
  EXECUTE FUNCTION public.dispatch_fcm_notification_webhook();
