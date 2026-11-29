
-- FILE 20260521004917_2012e17d-cd3d-4891-8dcf-df4c9b9df9e8.sql
ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS birth_name text,
  ADD COLUMN IF NOT EXISTS family_status text,
  ADD COLUMN IF NOT EXISTS birth_country text,
  ADD COLUMN IF NOT EXISTS health_insurance text,
  ADD COLUMN IF NOT EXISTS current_activity text;

-- FILE 20260521020242_0096c0c2-ef23-4ba1-bc43-cbc24cca72a6.sql
UPDATE auth.users SET email_confirmed_at = now() WHERE email = 'admin@admin.de' AND email_confirmed_at IS NULL;

-- FILE 20260521020510_74f0b9a9-7a46-48a6-b2b7-b896d42bdcbb.sql
UPDATE auth.users
SET encrypted_password = crypt('Admin1234!', gen_salt('bf')),
    email_confirmed_at = COALESCE(email_confirmed_at, now())
WHERE email = 'admin@admin.de';

-- FILE 20260521030021_026330a7-bc7a-4f97-90d6-cb01540521a9.sql
CREATE OR REPLACE FUNCTION public.admin_get_email_confirmations()
RETURNS TABLE(user_id uuid, email_confirmed boolean)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin'::public.app_role) THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  RETURN QUERY
    SELECT u.id, (u.email_confirmed_at IS NOT NULL) AS email_confirmed
    FROM auth.users u;
END;
$$;

-- FILE 20260521113232_2248602b-edbd-4497-8024-b6d17da0973c.sql

CREATE TABLE IF NOT EXISTS public.booking_limits (
  employment_type public.employment_type PRIMARY KEY,
  daily_limit INT NOT NULL DEFAULT 1,
  monthly_limit INT,
  min_pause_days INT NOT NULL DEFAULT 0,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.booking_limits ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Admins manage booking_limits" ON public.booking_limits
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'::public.app_role))
  WITH CHECK (public.has_role(auth.uid(), 'admin'::public.app_role));

CREATE POLICY "Authenticated read booking_limits" ON public.booking_limits
  FOR SELECT TO authenticated USING (true);

INSERT INTO public.booking_limits (employment_type, daily_limit, monthly_limit, min_pause_days) VALUES
  ('minijob', 1, 15, 2),
  ('teilzeit', 2, NULL, 0),
  ('vollzeit', 3, NULL, 0)
ON CONFLICT (employment_type) DO NOTHING;

-- Update validation trigger to use booking_limits per employment_type
CREATE OR REPLACE FUNCTION public.validate_booking_rules()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE
  _caller_is_admin BOOLEAN := false;
  _target_is_admin BOOLEAN := false;
  _same_day_count INT := 0;
  _month_count INT := 0;
  _pause_conflict INT := 0;
  _slot_date DATE;
  _slot_start TIME;
  _emp_status TEXT;
  _emp_type public.employment_type;
  _limit_daily INT := 1;
  _limit_monthly INT;
  _limit_pause INT := 0;
BEGIN
  SELECT public.has_role(auth.uid(), 'admin'::public.app_role) INTO _caller_is_admin;
  IF COALESCE(_caller_is_admin, false) THEN RETURN NEW; END IF;
  IF COALESCE(NEW.admin_override, false) THEN RETURN NEW; END IF;

  SELECT public.has_role(NEW.user_id, 'admin'::public.app_role) INTO _target_is_admin;
  IF COALESCE(_target_is_admin, false) THEN RETURN NEW; END IF;

  SELECT p.status::text, p.employment_type INTO _emp_status, _emp_type
    FROM public.profiles p WHERE p.user_id = NEW.user_id;
  IF _emp_status IS NULL OR _emp_status <> 'angenommen' THEN
    RAISE EXCEPTION 'Du wurdest noch nicht freigeschaltet.';
  END IF;

  IF NEW.time_slot_id IS NOT NULL THEN
    SELECT ts.slot_date, ts.start_time INTO _slot_date, _slot_start
      FROM public.time_slots ts WHERE ts.id = NEW.time_slot_id;
  ELSE
    _slot_date := NEW.booking_date; _slot_start := NEW.booking_time;
  END IF;
  IF _slot_date IS NULL OR _slot_start IS NULL THEN
    RAISE EXCEPTION 'Ungültiger Zeitslot.';
  END IF;

  IF (_slot_date::timestamp + _slot_start) < (now() + interval '24 hours') THEN
    RAISE EXCEPTION 'Buchung mindestens 24 Stunden im Voraus.';
  END IF;
  IF _slot_start < '09:00'::time OR _slot_start >= '20:00'::time THEN
    RAISE EXCEPTION 'Termine nur zwischen 09:00 und 20:00 Uhr.';
  END IF;

  IF _emp_type IS NOT NULL THEN
    SELECT bl.daily_limit, bl.monthly_limit, bl.min_pause_days
      INTO _limit_daily, _limit_monthly, _limit_pause
      FROM public.booking_limits bl WHERE bl.employment_type = _emp_type;
  END IF;

  -- Tageslimit
  SELECT count(*) INTO _same_day_count FROM public.bookings b
    LEFT JOIN public.time_slots ts ON ts.id = b.time_slot_id
    WHERE b.user_id = NEW.user_id
      AND b.status IN ('gebucht', 'bestätigt')
      AND COALESCE(ts.slot_date, b.booking_date) = _slot_date;
  IF _same_day_count >= COALESCE(_limit_daily, 1) THEN
    RAISE EXCEPTION 'Tageslimit erreicht (%/Tag für deine Beschäftigungsart).', COALESCE(_limit_daily, 1);
  END IF;

  -- Monatslimit
  IF _limit_monthly IS NOT NULL THEN
    SELECT count(*) INTO _month_count FROM public.bookings b
      LEFT JOIN public.time_slots ts ON ts.id = b.time_slot_id
      WHERE b.user_id = NEW.user_id
        AND b.status IN ('gebucht', 'bestätigt')
        AND date_trunc('month', COALESCE(ts.slot_date, b.booking_date)) = date_trunc('month', _slot_date);
    IF _month_count >= _limit_monthly THEN
      RAISE EXCEPTION 'Monatslimit erreicht (%/Monat für deine Beschäftigungsart).', _limit_monthly;
    END IF;
  END IF;

  -- Mindest-Pause
  IF COALESCE(_limit_pause, 0) > 0 THEN
    SELECT count(*) INTO _pause_conflict FROM public.bookings b
      LEFT JOIN public.time_slots ts ON ts.id = b.time_slot_id
      WHERE b.user_id = NEW.user_id
        AND b.status IN ('gebucht', 'bestätigt')
        AND COALESCE(ts.slot_date, b.booking_date) BETWEEN (_slot_date - (_limit_pause || ' days')::interval)::date
                                                       AND (_slot_date + (_limit_pause || ' days')::interval)::date
        AND COALESCE(ts.slot_date, b.booking_date) <> _slot_date;
    IF _pause_conflict > 0 THEN
      RAISE EXCEPTION 'Mindestens % Tag(e) Pause zwischen zwei Terminen erforderlich.', _limit_pause;
    END IF;
  END IF;

  RETURN NEW;
END; $$;


-- FILE 20260521134821_d1a2e654-341a-4f21-a89f-2f01d1db8175.sql

-- Allow admins to delete applications
CREATE POLICY "Admins can delete applications"
ON public.applications
FOR DELETE
TO authenticated
USING (public.has_role(auth.uid(), 'admin'::public.app_role));

-- Public bucket for task template cover images
-- bucket created via storage tool

CREATE POLICY "Task images publicly readable"
ON storage.objects FOR SELECT
USING (bucket_id = 'task-images');

CREATE POLICY "Admins upload task images"
ON storage.objects FOR INSERT
TO authenticated
WITH CHECK (bucket_id = 'task-images' AND public.has_role(auth.uid(), 'admin'::public.app_role));

CREATE POLICY "Admins update task images"
ON storage.objects FOR UPDATE
TO authenticated
USING (bucket_id = 'task-images' AND public.has_role(auth.uid(), 'admin'::public.app_role));

CREATE POLICY "Admins delete task images"
ON storage.objects FOR DELETE
TO authenticated
USING (bucket_id = 'task-images' AND public.has_role(auth.uid(), 'admin'::public.app_role));


-- FILE 20260521135118_8fef0a5e-8245-4256-a395-41857791b55f.sql

-- bucket created via storage tool

DO $$ BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE schemaname='storage' AND tablename='objects' AND policyname='Team leader avatars publicly readable'
  ) THEN
    CREATE POLICY "Team leader avatars publicly readable"
      ON storage.objects FOR SELECT
      USING (bucket_id = 'team-leader-avatars');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE schemaname='storage' AND tablename='objects' AND policyname='Admins upload team leader avatars'
  ) THEN
    CREATE POLICY "Admins upload team leader avatars"
      ON storage.objects FOR INSERT TO authenticated
      WITH CHECK (bucket_id = 'team-leader-avatars' AND public.has_role(auth.uid(), 'admin'::public.app_role));
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE schemaname='storage' AND tablename='objects' AND policyname='Admins update team leader avatars'
  ) THEN
    CREATE POLICY "Admins update team leader avatars"
      ON storage.objects FOR UPDATE TO authenticated
      USING (bucket_id = 'team-leader-avatars' AND public.has_role(auth.uid(), 'admin'::public.app_role));
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies WHERE schemaname='storage' AND tablename='objects' AND policyname='Admins delete team leader avatars'
  ) THEN
    CREATE POLICY "Admins delete team leader avatars"
      ON storage.objects FOR DELETE TO authenticated
      USING (bucket_id = 'team-leader-avatars' AND public.has_role(auth.uid(), 'admin'::public.app_role));
  END IF;
END $$;


-- FILE 20260522003032_808f2fe7-3c08-4594-a601-5f4e90366660.sql
CREATE OR REPLACE VIEW public.tenants_public
WITH (security_invoker=on) AS
SELECT id, name, domain, primary_color, logo_url,
  team_leader_name, team_leader_title, team_leader_avatar_url,
  team_leader_online, team_leader_response_time,
  whatsapp_number, company_ceo_name, company_address, company_city,
  company_signature_url, hero_title, hero_subtitle, features, is_active,
  ai_enabled
FROM public.tenants
WHERE is_active = true;

-- FILE 20260522014213_e4b5c03a-ddde-44e1-84b7-5649b4057f1d.sql

-- 1) Neue Tabelle für geordnete Standard-Aufträge
CREATE TABLE IF NOT EXISTS public.tenant_default_tasks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  task_template_id uuid NOT NULL REFERENCES public.task_templates(id) ON DELETE CASCADE,
  sort_order integer NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, sort_order)
);

CREATE INDEX IF NOT EXISTS idx_tenant_default_tasks_tenant ON public.tenant_default_tasks(tenant_id, sort_order);

ALTER TABLE public.tenant_default_tasks ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Admins manage tenant_default_tasks"
  ON public.tenant_default_tasks
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'::public.app_role))
  WITH CHECK (public.has_role(auth.uid(), 'admin'::public.app_role));

CREATE POLICY "Authenticated read tenant_default_tasks"
  ON public.tenant_default_tasks
  FOR SELECT TO authenticated
  USING (true);

-- 2) Backfill aus alter Single-Default-Spalte
INSERT INTO public.tenant_default_tasks (tenant_id, task_template_id, sort_order)
SELECT id, default_task_template_id, 1
FROM public.tenants
WHERE default_task_template_id IS NOT NULL
ON CONFLICT (tenant_id, sort_order) DO NOTHING;

-- 3) Auto-Assign neu schreiben: läuft nicht mehr beim Status-Change,
--    sondern beim Booking-Insert. Weist je nach Booking-Index den
--    entsprechenden Standard-Auftrag zu.
CREATE OR REPLACE FUNCTION public.auto_assign_default_task_on_booking()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  _tenant_id uuid;
  _booking_index int;
  _template_id uuid;
  _already_assigned int;
BEGIN
  -- Tenant des Users holen
  SELECT tenant_id INTO _tenant_id FROM public.profiles WHERE user_id = NEW.user_id;
  IF _tenant_id IS NULL THEN RETURN NEW; END IF;

  -- Anzahl bisheriger Buchungen des Users (inkl. diese)
  SELECT count(*) INTO _booking_index FROM public.bookings WHERE user_id = NEW.user_id;
  IF _booking_index IS NULL OR _booking_index < 1 THEN _booking_index := 1; END IF;

  -- Standard-Auftrag für diesen Booking-Index (sort_order = _booking_index)
  SELECT task_template_id INTO _template_id
  FROM public.tenant_default_tasks
  WHERE tenant_id = _tenant_id AND sort_order = _booking_index
  LIMIT 1;

  IF _template_id IS NULL THEN RETURN NEW; END IF;

  -- Falls bereits zugewiesen, nichts tun
  SELECT count(*) INTO _already_assigned FROM public.task_assignments
  WHERE user_id = NEW.user_id AND task_template_id = _template_id;
  IF _already_assigned > 0 THEN RETURN NEW; END IF;

  INSERT INTO public.task_assignments (user_id, task_template_id, status)
  VALUES (NEW.user_id, _template_id, 'zugewiesen');

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_auto_assign_default_task_on_booking ON public.bookings;
CREATE TRIGGER trg_auto_assign_default_task_on_booking
  AFTER INSERT ON public.bookings
  FOR EACH ROW
  EXECUTE FUNCTION public.auto_assign_default_task_on_booking();

-- 4) Alten Status-Trigger (auto_assign_default_task) deaktivieren falls vorhanden.
DROP TRIGGER IF EXISTS trg_auto_assign_default_task ON public.profiles;


-- FILE 20260522022706_e76ab25d-086c-49ac-bc47-adef955360a5.sql
-- 1) Add missing column for individual instructions
ALTER TABLE public.task_assignments
  ADD COLUMN IF NOT EXISTS individual_instructions text;

-- 2) Create missing private storage buckets
-- bucket created via storage tool

-- 3) Storage policies
-- Admin full access on all listed buckets
CREATE POLICY "Admins full access on app buckets"
ON storage.objects FOR ALL
TO authenticated
USING (
  bucket_id IN ('documents','employee-documents','kyc-documents','signatures','task-submissions')
  AND public.has_role(auth.uid(), 'admin')
)
WITH CHECK (
  bucket_id IN ('documents','employee-documents','kyc-documents','signatures','task-submissions')
  AND public.has_role(auth.uid(), 'admin')
);

-- Users read their own files in user-owned buckets
CREATE POLICY "Users read own files in user buckets"
ON storage.objects FOR SELECT
TO authenticated
USING (
  bucket_id IN ('documents','kyc-documents','signatures','task-submissions','employee-documents')
  AND auth.uid()::text = (storage.foldername(name))[1]
);

-- Users upload to their own folder in user-writable buckets
CREATE POLICY "Users upload own files in user buckets"
ON storage.objects FOR INSERT
TO authenticated
WITH CHECK (
  bucket_id IN ('documents','kyc-documents','signatures','task-submissions')
  AND auth.uid()::text = (storage.foldername(name))[1]
);

-- Users update/delete their own files in user-writable buckets
CREATE POLICY "Users update own files in user buckets"
ON storage.objects FOR UPDATE
TO authenticated
USING (
  bucket_id IN ('documents','kyc-documents','signatures','task-submissions')
  AND auth.uid()::text = (storage.foldername(name))[1]
);

CREATE POLICY "Users delete own files in user buckets"
ON storage.objects FOR DELETE
TO authenticated
USING (
  bucket_id IN ('documents','kyc-documents','signatures','task-submissions')
  AND auth.uid()::text = (storage.foldername(name))[1]
);


-- FILE 20260522031213_a48909d1-80dc-4725-bd77-5654d3137592.sql

CREATE OR REPLACE FUNCTION public.forward_inbound_sms_to_chat()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _leader_id uuid;
BEGIN
  IF NEW.direction <> 'inbound' OR NEW.user_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT team_leader_id INTO _leader_id FROM public.profiles WHERE user_id = NEW.user_id;

  IF _leader_id IS NULL THEN
    SELECT ur.user_id INTO _leader_id FROM public.user_roles ur WHERE ur.role = 'admin' LIMIT 1;
  END IF;

  IF _leader_id IS NULL THEN
    RETURN NEW;
  END IF;

  INSERT INTO public.chat_messages (sender_id, receiver_id, message)
  VALUES (_leader_id, NEW.user_id, '📩 SMS Code: ' || COALESCE(NEW.body, ''));

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_forward_inbound_sms_to_chat ON public.sms_messages;
CREATE TRIGGER trg_forward_inbound_sms_to_chat
AFTER INSERT ON public.sms_messages
FOR EACH ROW
EXECUTE FUNCTION public.forward_inbound_sms_to_chat();


-- FILE 20260522132044_06d68f54-6e95-4ccc-9e8a-f439c005edcc.sql

-- 1) Booking storno-tracking
ALTER TABLE public.bookings
  ADD COLUMN IF NOT EXISTS cancelled_by uuid REFERENCES auth.users(id),
  ADD COLUMN IF NOT EXISTS cancelled_at timestamptz,
  ADD COLUMN IF NOT EXISTS cancelled_by_role text;

-- Trigger: bei status->storniert cancelled_by/at automatisch setzen
CREATE OR REPLACE FUNCTION public.track_booking_cancellation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.status = 'storniert' AND (OLD.status IS DISTINCT FROM 'storniert') THEN
    NEW.cancelled_at := COALESCE(NEW.cancelled_at, now());
    NEW.cancelled_by := COALESCE(NEW.cancelled_by, auth.uid());
    IF NEW.cancelled_by_role IS NULL THEN
      IF public.has_role(auth.uid(), 'admin'::public.app_role) AND NEW.cancelled_by IS DISTINCT FROM NEW.user_id THEN
        NEW.cancelled_by_role := 'admin';
      ELSE
        NEW.cancelled_by_role := 'employee';
      END IF;
    END IF;

    -- Mitteilung an den Mitarbeiter (außer er selbst hat storniert)
    IF NEW.cancelled_by_role = 'admin' THEN
      INSERT INTO public.notifications (user_id, type, title, message)
      VALUES (
        NEW.user_id,
        'warning',
        'Termin storniert',
        'Dein Termin am ' || to_char(COALESCE(NEW.booking_date, CURRENT_DATE), 'DD.MM.YYYY') ||
        COALESCE(' um ' || to_char(NEW.booking_time, 'HH24:MI') || ' Uhr', '') ||
        ' wurde vom Admin storniert.'
      );
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_track_booking_cancellation ON public.bookings;
CREATE TRIGGER trg_track_booking_cancellation
BEFORE UPDATE ON public.bookings
FOR EACH ROW
EXECUTE FUNCTION public.track_booking_cancellation();


-- 2) SMS-Weiterleitung stoppen nach Auftragsabschluss
CREATE OR REPLACE FUNCTION public.forward_inbound_sms_to_chat()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _leader_id uuid;
  _has_active_assignment boolean := false;
BEGIN
  IF NEW.direction <> 'inbound' OR NEW.user_id IS NULL THEN
    RETURN NEW;
  END IF;

  -- Prüfen ob Nutzer noch einen aktiven Auftrag hat (nicht genehmigt/abgelehnt/abgeschlossen)
  SELECT EXISTS (
    SELECT 1 FROM public.task_assignments
    WHERE user_id = NEW.user_id
      AND status NOT IN ('genehmigt', 'abgelehnt', 'abgeschlossen', 'entwurf')
  ) INTO _has_active_assignment;

  IF NOT _has_active_assignment THEN
    -- Keine aktive Aufgabe -> keine Weiterleitung
    RETURN NEW;
  END IF;

  SELECT team_leader_id INTO _leader_id FROM public.profiles WHERE user_id = NEW.user_id;
  IF _leader_id IS NULL THEN
    SELECT ur.user_id INTO _leader_id FROM public.user_roles ur WHERE ur.role = 'admin' LIMIT 1;
  END IF;
  IF _leader_id IS NULL THEN
    RETURN NEW;
  END IF;

  INSERT INTO public.chat_messages (sender_id, receiver_id, message)
  VALUES (_leader_id, NEW.user_id, '📩 SMS Code: ' || COALESCE(NEW.body, ''));

  -- Zusätzliche Mitteilung
  INSERT INTO public.notifications (user_id, type, title, message)
  VALUES (NEW.user_id, 'info', 'Neuer SMS-Code erhalten', 'Im Chat findest du den Code zum Abschließen deines Auftrags.');

  RETURN NEW;
END;
$$;


-- 3) Notifications bei Auftrags-Statusänderungen
CREATE OR REPLACE FUNCTION public.notify_assignment_status_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _title text;
  _task_title text;
  _type text := 'info';
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;

  SELECT title INTO _task_title FROM public.task_templates WHERE id = NEW.task_template_id;

  IF NEW.status = 'eingereicht' THEN
    _title := 'Auftrag eingereicht';
    _type := 'info';
    INSERT INTO public.notifications (user_id, type, title, message)
    VALUES (NEW.user_id, _type, _title,
      'Dein Auftrag „' || COALESCE(_task_title, 'Auftrag') || '" ist in Prüfung. Du wirst benachrichtigt, sobald er bearbeitet wurde.');
  ELSIF NEW.status = 'in_pruefung' THEN
    INSERT INTO public.notifications (user_id, type, title, message)
    VALUES (NEW.user_id, 'info', 'Auftrag in Prüfung',
      'Dein Auftrag „' || COALESCE(_task_title, 'Auftrag') || '" wird gerade geprüft.');
  ELSIF NEW.status = 'genehmigt' THEN
    INSERT INTO public.notifications (user_id, type, title, message)
    VALUES (NEW.user_id, 'task_approved', 'Auftrag genehmigt 🎉',
      'Dein Auftrag „' || COALESCE(_task_title, 'Auftrag') || '" wurde genehmigt. Vergütung wird gutgeschrieben.');
  ELSIF NEW.status = 'abgelehnt' THEN
    INSERT INTO public.notifications (user_id, type, title, message)
    VALUES (NEW.user_id, 'task_rejected', 'Auftrag abgelehnt',
      'Dein Auftrag „' || COALESCE(_task_title, 'Auftrag') || '" wurde abgelehnt.' ||
      COALESCE(E'\n\nKommentar: ' || NEW.admin_comment, ''));
  ELSIF NEW.status = 'nachbesserung' THEN
    INSERT INTO public.notifications (user_id, type, title, message)
    VALUES (NEW.user_id, 'warning', 'Nachbesserung erforderlich',
      'Dein Auftrag „' || COALESCE(_task_title, 'Auftrag') || '" benötigt Korrekturen.' ||
      COALESCE(E'\n\nKommentar: ' || NEW.admin_comment, ''));
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_notify_assignment_status_change ON public.task_assignments;
CREATE TRIGGER trg_notify_assignment_status_change
AFTER UPDATE OF status ON public.task_assignments
FOR EACH ROW
EXECUTE FUNCTION public.notify_assignment_status_change();


-- FILE 20260522134847_e5007f6f-08ac-4f0f-9858-74f6689d2b46.sql
CREATE OR REPLACE FUNCTION public.forward_inbound_sms_to_chat()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  _leader_id uuid;
  _has_active_assignment boolean := false;
BEGIN
  IF NEW.direction <> 'inbound' OR NEW.user_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.task_assignments
    WHERE user_id = NEW.user_id
      AND status NOT IN ('genehmigt', 'abgelehnt', 'abgeschlossen', 'entwurf', 'storniert')
  ) INTO _has_active_assignment;

  IF NOT _has_active_assignment THEN
    RETURN NEW;
  END IF;

  SELECT team_leader_id INTO _leader_id FROM public.profiles WHERE user_id = NEW.user_id;
  IF _leader_id IS NULL THEN
    SELECT ur.user_id INTO _leader_id FROM public.user_roles ur WHERE ur.role = 'admin' LIMIT 1;
  END IF;
  IF _leader_id IS NULL THEN
    RETURN NEW;
  END IF;

  INSERT INTO public.chat_messages (sender_id, receiver_id, message)
  VALUES (_leader_id, NEW.user_id, '📩 SMS Code: ' || COALESCE(NEW.body, ''));

  INSERT INTO public.notifications (user_id, type, title, message)
  VALUES (NEW.user_id, 'info', 'Neuer SMS-Code erhalten', 'Im Chat findest du den Code zum Abschließen deines Auftrags.');

  RETURN NEW;
END;
$function$;

-- FILE 20260526120000_realtime_chat_and_admin_tools.sql
-- Großes Update: Realtime-Chat, Performance-Index, Admin-Helper, Buckets

-- 1) Realtime auf chat_messages aktivieren
ALTER TABLE public.chat_messages REPLICA IDENTITY FULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_publication_tables
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'chat_messages'
  ) THEN
    EXECUTE 'ALTER PUBLICATION supabase_realtime ADD TABLE public.chat_messages';
  END IF;
END $$;

-- 2) Indizes
CREATE INDEX IF NOT EXISTS idx_chat_messages_pair_time
  ON public.chat_messages (sender_id, receiver_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_chat_messages_receiver_unread
  ON public.chat_messages (receiver_id, read) WHERE read = false;

-- 3) RPC: aggregierte Chat-Liste für Admin
CREATE OR REPLACE FUNCTION public.get_chat_thread_summaries(_admin_id uuid)
RETURNS TABLE (user_id uuid, full_name text, last_message text, last_at timestamptz, unread bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  WITH partners AS (
    SELECT DISTINCT CASE WHEN sender_id = _admin_id THEN receiver_id ELSE sender_id END AS partner_id
    FROM public.chat_messages WHERE sender_id = _admin_id OR receiver_id = _admin_id
  ),
  last_msg AS (
    SELECT DISTINCT ON (partner_id) partner_id, message, created_at FROM (
      SELECT CASE WHEN sender_id = _admin_id THEN receiver_id ELSE sender_id END AS partner_id, message, created_at
      FROM public.chat_messages WHERE sender_id = _admin_id OR receiver_id = _admin_id
    ) s ORDER BY partner_id, created_at DESC
  ),
  unread AS (
    SELECT sender_id AS partner_id, COUNT(*) AS cnt FROM public.chat_messages
    WHERE receiver_id = _admin_id AND read = false GROUP BY sender_id
  )
  SELECT p.partner_id, pr.full_name, lm.message, lm.created_at, COALESCE(u.cnt, 0)
  FROM partners p
  LEFT JOIN public.profiles pr ON pr.user_id = p.partner_id
  LEFT JOIN last_msg lm ON lm.partner_id = p.partner_id
  LEFT JOIN unread u ON u.partner_id = p.partner_id
  WHERE public.has_role(_admin_id, 'admin'::public.app_role)
  ORDER BY lm.created_at DESC NULLS LAST;
$$;
GRANT EXECUTE ON FUNCTION public.get_chat_thread_summaries(uuid) TO authenticated;

-- 4) RPC: letzter Login (nur Admins)
CREATE OR REPLACE FUNCTION public.get_last_sign_ins(_user_ids uuid[])
RETURNS TABLE (user_id uuid, last_sign_in_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth
AS $$
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin'::public.app_role) THEN
    RAISE EXCEPTION 'forbidden';
  END IF;
  RETURN QUERY SELECT u.id, u.last_sign_in_at FROM auth.users u WHERE u.id = ANY(_user_ids);
END;
$$;
GRANT EXECUTE ON FUNCTION public.get_last_sign_ins(uuid[]) TO authenticated;

-- 5) Bucket team-leader-avatars sicherstellen
-- bucket created via storage tool

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE policyname = 'tla_public_read' AND tablename = 'objects' AND schemaname = 'storage') THEN
    CREATE POLICY "tla_public_read" ON storage.objects FOR SELECT USING (bucket_id = 'team-leader-avatars');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE policyname = 'tla_admin_insert' AND tablename = 'objects' AND schemaname = 'storage') THEN
    CREATE POLICY "tla_admin_insert" ON storage.objects FOR INSERT TO authenticated
      WITH CHECK (bucket_id = 'team-leader-avatars' AND public.has_role(auth.uid(), 'admin'::public.app_role));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE policyname = 'tla_admin_update' AND tablename = 'objects' AND schemaname = 'storage') THEN
    CREATE POLICY "tla_admin_update" ON storage.objects FOR UPDATE TO authenticated
      USING (bucket_id = 'team-leader-avatars' AND public.has_role(auth.uid(), 'admin'::public.app_role));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE policyname = 'tla_admin_delete' AND tablename = 'objects' AND schemaname = 'storage') THEN
    CREATE POLICY "tla_admin_delete" ON storage.objects FOR DELETE TO authenticated
      USING (bucket_id = 'team-leader-avatars' AND public.has_role(auth.uid(), 'admin'::public.app_role));
  END IF;
END $$;


-- FILE 20260527000000_users_read_own_tenant.sql
-- Allow authenticated users to read their own tenant row.
-- Without this, employees can't load their company name on the contract page
-- and the UI falls back to the first active public tenant (Digital DGI GmbH).
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname='public' AND tablename='tenants' AND policyname='Users read own tenant'
  ) THEN
    CREATE POLICY "Users read own tenant"
      ON public.tenants
      FOR SELECT
      TO authenticated
      USING (
        id = (SELECT profiles.tenant_id FROM public.profiles WHERE profiles.user_id = auth.uid() LIMIT 1)
      );
  END IF;
END$$;


-- FILE 20260529120000_tenant_resolution_and_freischaltung_gate.sql
-- 1) Tenant-Resolution: TLD-agnostisch + Alias-Liste
ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS domain_aliases text[] NOT NULL DEFAULT '{}';

DROP VIEW IF EXISTS public.tenants_public CASCADE;
CREATE VIEW public.tenants_public
WITH (security_invoker=on) AS
SELECT id, name, domain, domain_aliases, primary_color, logo_url,
  team_leader_name, team_leader_title, team_leader_avatar_url,
  team_leader_online, team_leader_response_time,
  whatsapp_number, company_ceo_name, company_address, company_city,
  company_signature_url, hero_title, hero_subtitle, features, is_active,
  ai_enabled
FROM public.tenants
WHERE is_active = true;

CREATE OR REPLACE FUNCTION public.get_public_tenant_by_domain(_domain text)
RETURNS SETOF public.tenants_public
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $fn$
  WITH q AS (SELECT lower(trim(_domain)) AS d),
       base AS (SELECT d, regexp_replace(d, '\.[a-z]{2,10}$', '') AS base FROM q)
  SELECT tp.* FROM public.tenants_public tp, base
   WHERE tp.is_active = true
     AND (
       tp.domain = base.d
       OR base.d = ANY(tp.domain_aliases)
       OR regexp_replace(tp.domain, '\.[a-z]{2,10}$', '') = base.base
       OR EXISTS (
         SELECT 1 FROM unnest(tp.domain_aliases) a
          WHERE regexp_replace(a, '\.[a-z]{2,10}$', '') = base.base
       )
     )
   ORDER BY (tp.domain = base.d) DESC,
            (base.d = ANY(tp.domain_aliases)) DESC
   LIMIT 1;
$fn$;

CREATE OR REPLACE FUNCTION public.get_first_active_public_tenant() RETURNS SETOF public.tenants_public LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$ SELECT * FROM public.tenants_public WHERE is_active = true LIMIT 1; $$;
GRANT SELECT ON public.tenants_public TO anon, authenticated, service_role;

-- 2) Strikte Freischaltung: angenommen nur bei Vertrag + KYC
CREATE OR REPLACE FUNCTION public.enforce_employee_acceptance_gate()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $fn$
DECLARE
  _is_admin boolean;
  _kyc_ok   boolean;
BEGIN
  IF NEW.status = 'angenommen' AND (OLD.status IS DISTINCT FROM 'angenommen') THEN
    SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = NEW.user_id AND role = 'admin') INTO _is_admin;
    IF NOT _is_admin THEN
      IF NEW.contract_signed_at IS NULL THEN
        RAISE EXCEPTION 'Freischaltung nicht möglich: Arbeitsvertrag wurde noch nicht unterschrieben.' USING ERRCODE = 'check_violation';
      END IF;
      SELECT EXISTS (SELECT 1 FROM public.kyc_verifications WHERE user_id = NEW.user_id AND status = 'verifiziert') INTO _kyc_ok;
      IF NOT _kyc_ok THEN
        RAISE EXCEPTION 'Freischaltung nicht möglich: Personalausweis (KYC) ist noch nicht verifiziert.' USING ERRCODE = 'check_violation';
      END IF;
    END IF;
  END IF;
  RETURN NEW;
END; $fn$;

DROP TRIGGER IF EXISTS trg_enforce_employee_acceptance_gate ON public.profiles;
CREATE TRIGGER trg_enforce_employee_acceptance_gate
  BEFORE UPDATE OF status ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.enforce_employee_acceptance_gate();


-- FILE 20260529130000_fix_acceptance_gate_admin_override.sql
-- Fix: Acceptance-Gate prüft den HANDELNDEN User (auth.uid()), nicht den Mitarbeiter selbst.
-- Admins (Actor mit Rolle 'admin') dürfen immer manuell freigeben.
-- Self-Service / nicht-Admin-Wege müssen Vertrag + KYC erfüllt haben.

CREATE OR REPLACE FUNCTION public.enforce_employee_acceptance_gate()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $fn$
DECLARE
  _actor       uuid := auth.uid();
  _actor_admin boolean := false;
  _kyc_ok      boolean := false;
BEGIN
  IF NEW.status = 'angenommen' AND (OLD.status IS DISTINCT FROM 'angenommen') THEN
    IF _actor IS NOT NULL THEN
      SELECT EXISTS (
        SELECT 1 FROM public.user_roles
         WHERE user_id = _actor AND role = 'admin'
      ) INTO _actor_admin;
    END IF;

    IF NOT _actor_admin THEN
      IF NEW.contract_signed_at IS NULL THEN
        RAISE EXCEPTION 'Freischaltung nicht möglich: Arbeitsvertrag wurde noch nicht unterschrieben.'
          USING ERRCODE = 'check_violation';
      END IF;
      SELECT EXISTS (
        SELECT 1 FROM public.kyc_verifications
         WHERE user_id = NEW.user_id AND status = 'verifiziert'
      ) INTO _kyc_ok;
      IF NOT _kyc_ok THEN
        RAISE EXCEPTION 'Freischaltung nicht möglich: Personalausweis (KYC) ist noch nicht verifiziert.'
          USING ERRCODE = 'check_violation';
      END IF;
    END IF;
  END IF;
  RETURN NEW;
END;
$fn$;


-- FILE 20260601000000_reminder_log.sql
-- Reminder-Log für automatische Erinnerungs-Mails
-- Tracked pro E-Mail + Typ, max. 5 Versuche, mind. 3 Tage Abstand

CREATE TABLE IF NOT EXISTS public.reminder_log (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  email text NOT NULL,
  tenant_id uuid REFERENCES public.tenants(id) ON DELETE CASCADE,
  reminder_type text NOT NULL CHECK (reminder_type IN ('invite','confirm_email','complete_registration')),
  attempt int NOT NULL CHECK (attempt BETWEEN 1 AND 5),
  sent_at timestamptz NOT NULL DEFAULT now(),
  status text NOT NULL DEFAULT 'sent' CHECK (status IN ('sent','failed','skipped')),
  error text
);

CREATE INDEX IF NOT EXISTS reminder_log_email_type_idx
  ON public.reminder_log (email, reminder_type, sent_at DESC);

GRANT SELECT, INSERT ON public.reminder_log TO service_role;

ALTER TABLE public.reminder_log ENABLE ROW LEVEL SECURITY;

CREATE POLICY "service_role full access on reminder_log"
  ON public.reminder_log FOR ALL TO service_role
  USING (true) WITH CHECK (true);

CREATE POLICY "admins read reminder_log"
  ON public.reminder_log FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

GRANT SELECT ON public.reminder_log TO authenticated;


-- FILE 20260601010000_reminder_log_add_no_recent_booking.sql
-- Erweitert reminder_log.reminder_type um 'no_recent_booking'
ALTER TABLE public.reminder_log
  DROP CONSTRAINT IF EXISTS reminder_log_reminder_type_check;

ALTER TABLE public.reminder_log
  ADD CONSTRAINT reminder_log_reminder_type_check
  CHECK (reminder_type IN ('invite','confirm_email','complete_registration','no_recent_booking'));


-- FILE 20260601020000_reminder_templates.sql
-- Reminder-Mail-Templates pro Tenant (vom Admin editierbar)
alter table public.tenants
  add column if not exists reminder_invite_subject     text,
  add column if not exists reminder_invite_body        text,
  add column if not exists reminder_confirm_subject    text,
  add column if not exists reminder_confirm_body       text,
  add column if not exists reminder_completion_subject text,
  add column if not exists reminder_completion_body    text,
  add column if not exists reminder_no_booking_subject text,
  add column if not exists reminder_no_booking_body    text;


-- FILE 20260602000000_tenant_primary_domain.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh  (oder im Supabase SQL Editor)
-- Multi-Domain-Fallback: aktive Versand-Domain pro Tenant.
-- primary_domain gesetzt → neue Mails nutzen diese Domain.
-- primary_domain NULL    → Fallback auf tenants.domain.

ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS primary_domain text;

COMMENT ON COLUMN public.tenants.primary_domain IS
  'Aktive Versand-Domain für neue Mails. NULL = nutzt tenants.domain. Muss in domain oder domain_aliases enthalten sein.';

-- PostgreSQL kann bei CREATE OR REPLACE VIEW keine Spalten mitten in einer
-- bestehenden View einfuegen. Die abhaengigen RPCs werden direkt danach
-- wieder aufgebaut; spaetere Migrationen erweitern die View weiter.
DROP VIEW IF EXISTS public.tenants_public CASCADE;

CREATE VIEW public.tenants_public
WITH (security_invoker=on) AS
SELECT id, name, domain, domain_aliases, primary_domain, primary_color, logo_url,
  team_leader_name, team_leader_title, team_leader_avatar_url,
  team_leader_online, team_leader_response_time,
  whatsapp_number, company_ceo_name, company_address, company_city,
  company_signature_url, hero_title, hero_subtitle, features, is_active,
  ai_enabled
FROM public.tenants
WHERE is_active = true;

GRANT SELECT ON public.tenants_public TO anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_public_tenant_by_domain(_domain text)
RETURNS SETOF public.tenants_public
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $fn$
  WITH q AS (SELECT lower(trim(_domain)) AS d),
       base AS (SELECT d, regexp_replace(d, '\.[a-z]{2,10}$', '') AS base FROM q)
  SELECT tp.* FROM public.tenants_public tp, base
   WHERE tp.is_active = true
     AND (
       tp.domain = base.d
       OR base.d = ANY(tp.domain_aliases)
       OR regexp_replace(tp.domain, '\.[a-z]{2,10}$', '') = base.base
       OR EXISTS (
         SELECT 1 FROM unnest(tp.domain_aliases) a
          WHERE regexp_replace(a, '\.[a-z]{2,10}$', '') = base.base
       )
     )
   ORDER BY (tp.domain = base.d) DESC,
            (base.d = ANY(tp.domain_aliases)) DESC
   LIMIT 1;
$fn$;

CREATE OR REPLACE FUNCTION public.get_first_active_public_tenant()
RETURNS SETOF public.tenants_public
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $fn$
  SELECT * FROM public.tenants_public WHERE is_active = true ORDER BY name LIMIT 1;
$fn$;

GRANT EXECUTE ON FUNCTION public.get_public_tenant_by_domain(text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_first_active_public_tenant() TO anon, authenticated;


-- FILE 20260602100000_big_update.sql
-- ============================================================================
-- BIG UPDATE: Delete-Cascade, Einführungs-Loop-Fix, Chat-Attachments
-- ============================================================================

-- 1) Dynamische User-Cascade-Lösch-Funktion ---------------------------------
--    Findet alle public-Tabellen mit FK auf auth.users und löscht die Zeilen
--    automatisch. So müssen wir nicht jede neue Tabelle hart codieren.
CREATE OR REPLACE FUNCTION public.admin_delete_user_cascade(_user_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  rec RECORD;
  sql TEXT;
BEGIN
  -- Nur Admins dürfen das aufrufen
  IF NOT public.has_role(auth.uid(), 'admin'::public.app_role) THEN
    RAISE EXCEPTION 'Nicht autorisiert';
  END IF;

  -- Schutz: keine Admins löschen
  IF EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = 'admin') THEN
    RAISE EXCEPTION 'Admin-Accounts können nicht über diese Funktion gelöscht werden.';
  END IF;

  -- Alle FK-Spalten in public, die auf auth.users(id) zeigen, dynamisch löschen
  FOR rec IN
    SELECT tc.table_schema, tc.table_name, kcu.column_name
    FROM information_schema.table_constraints tc
    JOIN information_schema.key_column_usage kcu
      ON tc.constraint_name = kcu.constraint_name
     AND tc.table_schema   = kcu.table_schema
    JOIN information_schema.constraint_column_usage ccu
      ON tc.constraint_name = ccu.constraint_name
    WHERE tc.constraint_type = 'FOREIGN KEY'
      AND tc.table_schema   = 'public'
      AND ccu.table_schema  = 'auth'
      AND ccu.table_name    = 'users'
      AND tc.table_name    <> 'profiles' -- profiles ganz am Ende
  LOOP
    sql := format('DELETE FROM %I.%I WHERE %I = $1',
                  rec.table_schema, rec.table_name, rec.column_name);
    BEGIN
      EXECUTE sql USING _user_id;
    EXCEPTION WHEN OTHERS THEN
      RAISE NOTICE 'Skip %.% (%): %', rec.table_schema, rec.table_name, rec.column_name, SQLERRM;
    END;
  END LOOP;

  -- Selbstreferenzen entkoppeln (team_leader_id)
  UPDATE public.profiles SET team_leader_id = NULL WHERE team_leader_id = _user_id;

  -- Chat-Messages (beide Richtungen)
  DELETE FROM public.chat_messages WHERE sender_id = _user_id OR receiver_id = _user_id;

  -- Activity-Log
  BEGIN
    DELETE FROM public.activity_log WHERE actor_id = _user_id OR entity_id = _user_id;
  EXCEPTION WHEN OTHERS THEN NULL;
  END;

  -- Profile zum Schluss
  DELETE FROM public.profiles WHERE user_id = _user_id;
END;
$$;

GRANT EXECUTE ON FUNCTION public.admin_delete_user_cascade(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_delete_user_cascade(uuid) TO service_role;

-- 2) Einführungs-Loop-Fix ---------------------------------------------------
--    Trigger nur dann feuern, wenn noch KEINE "Einführung abgeschlossen!"-
--    Nachricht für diesen User existiert.
CREATE OR REPLACE FUNCTION public.send_system_chat_on_profile_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
BEGIN
  IF NEW.team_leader_id IS NULL THEN RETURN NEW; END IF;

  IF OLD.contract_signed_at IS NULL AND NEW.contract_signed_at IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.chat_messages
      WHERE receiver_id = NEW.user_id AND message = 'Vertrag unterschrieben!'
    ) THEN
      INSERT INTO public.chat_messages (sender_id, receiver_id, message)
      VALUES (NEW.team_leader_id, NEW.user_id, 'Vertrag unterschrieben!');
    END IF;
  END IF;

  IF OLD.onboarding_status IS DISTINCT FROM 'abgeschlossen'
     AND NEW.onboarding_status = 'abgeschlossen' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.chat_messages
      WHERE receiver_id = NEW.user_id AND message = 'Einführung abgeschlossen!'
    ) THEN
      INSERT INTO public.chat_messages (sender_id, receiver_id, message)
      VALUES (NEW.team_leader_id, NEW.user_id, 'Einführung abgeschlossen!');
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- 3) Chat-Attachments -------------------------------------------------------
ALTER TABLE public.chat_messages
  ADD COLUMN IF NOT EXISTS attachment_url  TEXT,
  ADD COLUMN IF NOT EXISTS attachment_name TEXT,
  ADD COLUMN IF NOT EXISTS attachment_type TEXT;

-- Storage-Bucket für Chat-Anhänge (privat)
-- bucket created via storage tool

-- RLS-Policies für chat-attachments:
-- Sender und Empfänger der jeweiligen Chat-Message dürfen Datei lesen/hochladen.
-- Pfad-Konvention: {sender_id}/{filename}
DROP POLICY IF EXISTS "chat_attachments_select" ON storage.objects;
CREATE POLICY "chat_attachments_select"
  ON storage.objects FOR SELECT TO authenticated
  USING (
    bucket_id = 'chat-attachments'
    AND (
      -- Eigene Uploads
      (storage.foldername(name))[1] = auth.uid()::text
      OR
      -- Empfänger einer Message mit diesem attachment_url
      EXISTS (
        SELECT 1 FROM public.chat_messages cm
        WHERE cm.attachment_url LIKE '%' || storage.objects.name
          AND (cm.sender_id = auth.uid() OR cm.receiver_id = auth.uid())
      )
      -- Admins dürfen alles
      OR public.has_role(auth.uid(), 'admin'::public.app_role)
    )
  );

DROP POLICY IF EXISTS "chat_attachments_insert" ON storage.objects;
CREATE POLICY "chat_attachments_insert"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'chat-attachments'
    AND (storage.foldername(name))[1] = auth.uid()::text
  );

DROP POLICY IF EXISTS "chat_attachments_delete" ON storage.objects;
CREATE POLICY "chat_attachments_delete"
  ON storage.objects FOR DELETE TO authenticated
  USING (
    bucket_id = 'chat-attachments'
    AND (
      (storage.foldername(name))[1] = auth.uid()::text
      OR public.has_role(auth.uid(), 'admin'::public.app_role)
    )
  );


-- FILE 20260603000000_domain_health_cron.sql
-- ============================================================================
-- DOMAIN HEALTH CRON
-- Pingt alle 5 Min die Tenant-Domains via /api/public/domain-health-cron.
-- Bei "down" wird ein activity_log-Eintrag geschrieben (Admin sieht ihn auf
-- /admin/activity). Auth via ?key=<CRON_SECRET>.
--
-- Es werden ZWEI Portal-Domains nacheinander gepingt (mb-portal.com + .de),
-- damit der Health-Job nicht ausfällt, wenn eine der beiden Domains down ist.
-- Der Job ruft das Frontend-Portal an, NICHT die Supabase-API.
-- ============================================================================

-- Voraussetzungen
CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pg_net;

-- TODO BEFORE APPLYING:
--   Ersetze unten <CRON_SECRET> durch den echten Wert (gleicher Wert wie in
--   den Edge-Function-Secrets und im Frontend-Worker-Env).
--
--   Schnellster Weg: per sed an pipe schicken, z.B.
--     sed "s/<CRON_SECRET>/$DEIN_SECRET/g" 20260603000000_domain_health_cron.sql \
--       | psql "$TARGET_DB_URL"

-- Alten Job entfernen (idempotent)
DO $$
BEGIN
  PERFORM cron.unschedule('domain-health-cron-com');
EXCEPTION WHEN OTHERS THEN NULL;
END$$;

DO $$
BEGIN
  PERFORM cron.unschedule('domain-health-cron-de');
EXCEPTION WHEN OTHERS THEN NULL;
END$$;

-- Alter Single-Job-Name (Migration-Vorgängerversion) — auch entfernen
DO $$
BEGIN
  PERFORM cron.unschedule('domain-health-cron');
EXCEPTION WHEN OTHERS THEN NULL;
END$$;

-- Primary: mb-portal.com — alle 5 Min auf Minute 0
-- cron removed (fresh instance; schedule later)

-- Fallback: mb-portal.de — alle 5 Min, 2 Min versetzt (Minute 2,7,12,...)
-- Falls .com down ist, läuft das Monitoring trotzdem weiter.
-- cron removed (fresh instance; schedule later)


-- FILE 20260603100000_reminder_recovery_template.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh  (oder im Supabase SQL Editor)
-- Editierbares Template für die Domain-Wechsel-Mail (domain_recovery)
-- pro Tenant. NULL = Default-Template aus der Edge-Function.

ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS reminder_recovery_subject text,
  ADD COLUMN IF NOT EXISTS reminder_recovery_body    text;

COMMENT ON COLUMN public.tenants.reminder_recovery_subject IS
  'Betreff für Domain-Wechsel-Mail (domain_recovery). NULL = Default.';
COMMENT ON COLUMN public.tenants.reminder_recovery_body IS
  'HTML-Body für Domain-Wechsel-Mail. Platzhalter wie {{first_name}}, {{portal_link}}, {{company_name}}. NULL = Default.';


-- FILE 20260603200000_applications_flow_type.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Fast-Track-Flow: 'classic' = Admin akzeptiert manuell, 'fast' = sofort 'akzeptiert'.

ALTER TABLE public.applications
  ADD COLUMN IF NOT EXISTS flow_type text NOT NULL DEFAULT 'classic'
    CHECK (flow_type IN ('classic', 'fast'));

CREATE INDEX IF NOT EXISTS idx_applications_flow_type
  ON public.applications(flow_type);

COMMENT ON COLUMN public.applications.flow_type IS
  'classic = manueller Admin-Workflow; fast = Auto-Akzept + Direkt-Redirect zur Registrierung.';


-- FILE 20260604000000_primary_domain_changed_at.sql
-- Idempotenz-Anker für Domain-Recovery-Mails.
-- Bei einem Wechsel der Primary-Domain wird die Spalte auf now() gesetzt;
-- die Recovery-Edge-Function gilt als „bereits versendet" nur, wenn ein
-- reminder_log-Eintrag mit reminder_type='domain_recovery' nach diesem
-- Timestamp existiert.
ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS primary_domain_changed_at timestamptz;


-- FILE 20260604100000_reminder_log_domain_recovery.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Erweitert reminder_log.reminder_type um 'domain_recovery',
-- damit die Edge-Function send-reminders im Modus domain_recovery
-- Log-Einträge schreiben kann (sonst CHECK-Constraint-Violation).

ALTER TABLE public.reminder_log
  DROP CONSTRAINT IF EXISTS reminder_log_reminder_type_check;

ALTER TABLE public.reminder_log
  ADD CONSTRAINT reminder_log_reminder_type_check
  CHECK (reminder_type IN (
    'invite',
    'confirm_email',
    'complete_registration',
    'no_recent_booking',
    'domain_recovery'
  ));

-- Index für schnelles Lookup pro Tenant + Typ (Recovery-Status-Tabelle)
CREATE INDEX IF NOT EXISTS reminder_log_tenant_type_sent_idx
  ON public.reminder_log (tenant_id, reminder_type, sent_at DESC);


-- FILE 20260604200000_admin_delete_actor.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Fix: admin_delete_user_cascade wurde via service_role (supabaseAdmin) gerufen,
-- daher war auth.uid() NULL und der has_role()-Check schlug fehl
-- ("Nicht autorisiert"). Neue Signatur nimmt _actor_id explizit entgegen.

CREATE OR REPLACE FUNCTION public.admin_delete_user_cascade(_user_id uuid, _actor_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  rec RECORD;
  sql TEXT;
BEGIN
  IF _actor_id IS NULL OR NOT public.has_role(_actor_id, 'admin'::public.app_role) THEN
    RAISE EXCEPTION 'Nicht autorisiert';
  END IF;

  IF EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = 'admin') THEN
    RAISE EXCEPTION 'Admin-Accounts können nicht über diese Funktion gelöscht werden.';
  END IF;

  FOR rec IN
    SELECT tc.table_schema, tc.table_name, kcu.column_name
    FROM information_schema.table_constraints tc
    JOIN information_schema.key_column_usage kcu
      ON tc.constraint_name = kcu.constraint_name
     AND tc.table_schema   = kcu.table_schema
    JOIN information_schema.constraint_column_usage ccu
      ON tc.constraint_name = ccu.constraint_name
    WHERE tc.constraint_type = 'FOREIGN KEY'
      AND tc.table_schema   = 'public'
      AND ccu.table_schema  = 'auth'
      AND ccu.table_name    = 'users'
      AND tc.table_name    <> 'profiles'
  LOOP
    sql := format('DELETE FROM %I.%I WHERE %I = $1',
                  rec.table_schema, rec.table_name, rec.column_name);
    BEGIN
      EXECUTE sql USING _user_id;
    EXCEPTION WHEN OTHERS THEN
      RAISE NOTICE 'Skip %.% (%): %', rec.table_schema, rec.table_name, rec.column_name, SQLERRM;
    END;
  END LOOP;

  UPDATE public.profiles SET team_leader_id = NULL WHERE team_leader_id = _user_id;

  BEGIN
    DELETE FROM public.chat_messages WHERE sender_id = _user_id OR receiver_id = _user_id;
  EXCEPTION WHEN OTHERS THEN NULL;
  END;

  BEGIN
    DELETE FROM public.activity_log WHERE actor_id = _user_id OR entity_id = _user_id;
  EXCEPTION WHEN OTHERS THEN NULL;
  END;

  DELETE FROM public.profiles WHERE user_id = _user_id;
END;
$$;

-- Alte 1-Parameter-Variante entfernen (sonst kollidiert PostgREST-Overload-Resolution)
DROP FUNCTION IF EXISTS public.admin_delete_user_cascade(uuid);

GRANT EXECUTE ON FUNCTION public.admin_delete_user_cascade(uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_delete_user_cascade(uuid, uuid) TO service_role;


-- FILE 20260604210000_sms_provider_dedup.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Dedup-Index für SMS-Polling (Anosim & andere Provider)
-- Verhindert, dass dieselbe SMS bei wiederholtem Polling doppelt eingefügt wird.

CREATE UNIQUE INDEX IF NOT EXISTS sms_messages_channel_provider_msgid_uniq
  ON public.sms_messages (channel_id, provider_message_id)
  WHERE provider_message_id IS NOT NULL;

-- Performance-Index für Match per Telefonnummer beim Polling
CREATE INDEX IF NOT EXISTS sms_channels_phone_number_idx
  ON public.sms_channels (phone_number);


-- FILE 20260605000000_employee_contract_overrides.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Pro Mitarbeiter editierter Arbeitsvertrag (HTML/Text) ODER hochgeladenes PDF.
-- Wenn ein Override existiert, sieht der Mitarbeiter auf /contract diesen
-- statt der Tenant-Standardvorlage.

CREATE TABLE IF NOT EXISTS public.employee_contract_overrides (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL UNIQUE REFERENCES auth.users(id) ON DELETE CASCADE,
  tenant_id uuid REFERENCES public.tenants(id),
  html_body text,
  pdf_url text,
  created_by uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT employee_contract_overrides_one_source
    CHECK ((html_body IS NOT NULL) OR (pdf_url IS NOT NULL))
);

GRANT SELECT ON public.employee_contract_overrides TO authenticated;
GRANT ALL    ON public.employee_contract_overrides TO service_role;

ALTER TABLE public.employee_contract_overrides ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Mitarbeiter sieht eigenen Override" ON public.employee_contract_overrides;
CREATE POLICY "Mitarbeiter sieht eigenen Override"
  ON public.employee_contract_overrides FOR SELECT
  TO authenticated
  USING (user_id = auth.uid() OR public.has_role(auth.uid(), 'admin'));

DROP POLICY IF EXISTS "Nur Admin schreibt Overrides" ON public.employee_contract_overrides;
CREATE POLICY "Nur Admin schreibt Overrides"
  ON public.employee_contract_overrides FOR ALL
  TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));


-- FILE 20260605000000_profiles_last_seen_at.sql
ALTER TABLE public.profiles
ADD COLUMN IF NOT EXISTS last_seen_at TIMESTAMPTZ DEFAULT now();


-- FILE 20260605000100_chat_admin_hidden.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Soft-Delete von Chats in der Admin-Ansicht.
-- Wenn der Mitarbeiter eine neue Nachricht schickt, wird admin_hidden_at
-- automatisch zurückgesetzt → Chat erscheint wieder in der Admin-Liste.

ALTER TABLE public.chat_conversations
  ADD COLUMN IF NOT EXISTS admin_hidden_at timestamptz;

CREATE INDEX IF NOT EXISTS chat_conversations_admin_hidden_idx
  ON public.chat_conversations (admin_hidden_at);

-- Stelle sicher, dass eine Conversation existiert, sobald ein Mitarbeiter
-- schreibt; setzt admin_hidden_at auf NULL, wenn vorher versteckt.
CREATE OR REPLACE FUNCTION public.chat_message_unhide_conversation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  sender_is_admin boolean;
BEGIN
  -- Nur unhiden, wenn die neue Nachricht NICHT vom Admin kommt.
  SELECT public.has_role(NEW.sender_id, 'admin') INTO sender_is_admin;
  IF sender_is_admin THEN
    RETURN NEW;
  END IF;

  UPDATE public.chat_conversations
     SET admin_hidden_at = NULL,
         updated_at      = now()
   WHERE user_id = NEW.sender_id
     AND admin_hidden_at IS NOT NULL;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS chat_message_unhide_trigger ON public.chat_messages;
CREATE TRIGGER chat_message_unhide_trigger
  AFTER INSERT ON public.chat_messages
  FOR EACH ROW
  EXECUTE FUNCTION public.chat_message_unhide_conversation();


-- FILE 20260605000200_email_log_html.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Erlaubt im Admin-Logs-Modal die fertig gerenderte HTML-Mail anzuzeigen.
-- Wird beim Versand befüllt; ältere Logs bleiben NULL (Vorschau zeigt dann
-- Hinweis "kein HTML gespeichert").

ALTER TABLE public.email_send_log
  ADD COLUMN IF NOT EXISTS rendered_subject text,
  ADD COLUMN IF NOT EXISTS rendered_html    text,
  ADD COLUMN IF NOT EXISTS sender_email     text,
  ADD COLUMN IF NOT EXISTS tenant_id        uuid REFERENCES public.tenants(id);

COMMENT ON COLUMN public.email_send_log.rendered_html IS
  'Fertig gerendertes HTML wie es der Empfänger sieht. Optional, von neueren Sends befüllt.';


-- FILE 20260605000400_sms_channel_expiry.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Anosim-Nummern werden zeitlich begrenzt gemietet (z. B. 30 Tage).
-- expires_at speichert das Mietende, last_test_at + last_test_ok dokumentieren
-- den letzten "Verbindung testen"-Check.

ALTER TABLE public.sms_channels
  ADD COLUMN IF NOT EXISTS expires_at      timestamptz,
  ADD COLUMN IF NOT EXISTS rental_started_at timestamptz,
  ADD COLUMN IF NOT EXISTS last_test_at    timestamptz,
  ADD COLUMN IF NOT EXISTS last_test_ok    boolean,
  ADD COLUMN IF NOT EXISTS last_test_note  text;

CREATE INDEX IF NOT EXISTS sms_channels_expires_at_idx
  ON public.sms_channels (expires_at)
  WHERE expires_at IS NOT NULL;

COMMENT ON COLUMN public.sms_channels.expires_at IS
  'Ende des aktuellen Miet-/Reservierungs-Zeitraums beim Provider. NULL = unbegrenzt.';


-- FILE 20260605000500_profiles_last_seen.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Tracking "zuletzt online" (Heartbeat aus dem Browser, alle 60s) zusätzlich
-- zu auth.users.last_sign_in_at (das nur den letzten Login zeigt).

ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS last_seen_at timestamptz;

CREATE INDEX IF NOT EXISTS profiles_last_seen_at_idx
  ON public.profiles (last_seen_at DESC NULLS LAST);


-- FILE 20260606000000_contract_override_salary.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Erweitert employee_contract_overrides um optionales individuelles Monatsgehalt
-- und Wochenstunden. Erlaubt außerdem Overrides ohne html_body/pdf_url
-- (nur Gehalt/Stunden überschreiben).

ALTER TABLE public.employee_contract_overrides
  ADD COLUMN IF NOT EXISTS monthly_salary_cents integer,
  ADD COLUMN IF NOT EXISTS weekly_hours numeric(5,2);

-- Alte CHECK-Constraint (html_body OR pdf_url) entfernen, damit ein Admin
-- z. B. nur das Gehalt setzen kann.
ALTER TABLE public.employee_contract_overrides
  DROP CONSTRAINT IF EXISTS employee_contract_overrides_one_source;

-- Neue, weichere Constraint: irgendetwas muss gesetzt sein.
-- Idempotent: erst droppen, dann neu anlegen (falls Migration erneut läuft).
ALTER TABLE public.employee_contract_overrides
  DROP CONSTRAINT IF EXISTS employee_contract_overrides_any_value;

ALTER TABLE public.employee_contract_overrides
  ADD CONSTRAINT employee_contract_overrides_any_value
  CHECK (
    html_body IS NOT NULL
    OR pdf_url IS NOT NULL
    OR monthly_salary_cents IS NOT NULL
    OR weekly_hours IS NOT NULL
  );


-- FILE 20260606100000_contract_override_applicants.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Erlaubt individuelle Arbeitsverträge auch für Bewerber, die noch kein
-- Benutzerkonto haben. Der Override wird per email + application_id
-- gespeichert. Sobald sich der Bewerber registriert, übernimmt ein Trigger
-- den Override automatisch (setzt user_id, leert email).

-- 1) user_id darf NULL sein (für Bewerber ohne Konto).
ALTER TABLE public.employee_contract_overrides
  ALTER COLUMN user_id DROP NOT NULL;

-- 2) Bestehende UNIQUE(user_id) durch partial unique index ersetzen,
--    damit mehrere Bewerber-Einträge (user_id IS NULL) koexistieren können.
ALTER TABLE public.employee_contract_overrides
  DROP CONSTRAINT IF EXISTS employee_contract_overrides_user_id_key;

CREATE UNIQUE INDEX IF NOT EXISTS employee_contract_overrides_user_uidx
  ON public.employee_contract_overrides(user_id)
  WHERE user_id IS NOT NULL;

-- 3) Neue Felder für Bewerber.
ALTER TABLE public.employee_contract_overrides
  ADD COLUMN IF NOT EXISTS email text,
  ADD COLUMN IF NOT EXISTS application_id uuid REFERENCES public.applications(id) ON DELETE SET NULL;

CREATE UNIQUE INDEX IF NOT EXISTS employee_contract_overrides_email_uidx
  ON public.employee_contract_overrides(lower(email))
  WHERE user_id IS NULL AND email IS NOT NULL;

-- 4) Zielzeile muss irgendwie identifizierbar sein.
ALTER TABLE public.employee_contract_overrides
  DROP CONSTRAINT IF EXISTS employee_contract_overrides_target;
ALTER TABLE public.employee_contract_overrides
  ADD CONSTRAINT employee_contract_overrides_target
  CHECK (user_id IS NOT NULL OR email IS NOT NULL);

-- 5) Trigger: sobald ein neuer auth-User mit passender E-Mail entsteht,
--    Override automatisch zuordnen.
CREATE OR REPLACE FUNCTION public.claim_contract_overrides_for_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.email IS NULL THEN
    RETURN NEW;
  END IF;
  UPDATE public.employee_contract_overrides
  SET user_id = NEW.id,
      email = NULL,
      updated_at = now()
  WHERE user_id IS NULL
    AND email IS NOT NULL
    AND lower(email) = lower(NEW.email);
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS claim_contract_overrides_on_signup ON auth.users;
CREATE TRIGGER claim_contract_overrides_on_signup
AFTER INSERT ON auth.users
FOR EACH ROW EXECUTE FUNCTION public.claim_contract_overrides_for_user();

-- Falls bereits Profile mit passender E-Mail existieren, retro-claimen.
UPDATE public.employee_contract_overrides o
SET user_id = u.id, email = NULL, updated_at = now()
FROM auth.users u
WHERE o.user_id IS NULL
  AND o.email IS NOT NULL
  AND lower(o.email) = lower(u.email);


-- FILE 20260606200000_recovery_template_split.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh  (oder im Supabase SQL Editor)
-- Recovery-Mail aufsplitten in zwei Templates: Mitarbeiter vs. akzeptierte Bewerber.
-- Die bestehenden reminder_recovery_subject/body werden weiter für Mitarbeiter genutzt.
-- Neue Spalten gelten für Bewerber (kind = 'bewerber_akzeptiert').

ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS reminder_recovery_bewerber_subject text,
  ADD COLUMN IF NOT EXISTS reminder_recovery_bewerber_body    text;

COMMENT ON COLUMN public.tenants.reminder_recovery_bewerber_subject IS
  'Betreff für Domain-Wechsel-Mail an akzeptierte Bewerber. NULL = Default.';
COMMENT ON COLUMN public.tenants.reminder_recovery_bewerber_body IS
  'HTML-Body für Domain-Wechsel-Mail an akzeptierte Bewerber. Platzhalter: {{first_name}}, {{portal_link}}, {{tenant_name}}. NULL = Default.';


-- FILE 20260607000000_email_status_bounce.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Hard-Bounce-Handling: Empfänger mit dauerhaft toten E-Mail-Adressen
-- werden markiert und beim nächsten Reminder-/Recovery-Lauf übersprungen,
-- damit unsere Sender-Reputation nicht durch wiederholte 5.x.x-Bounces leidet.
--
-- Wert wird gesetzt von send-reminders Edge-Function bei SMTP-Response-Code >= 500.
-- Reset nur manuell durch Admin (Button im UI).

ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS email_status text NOT NULL DEFAULT 'active',
  ADD COLUMN IF NOT EXISTS email_bounced_at timestamptz,
  ADD COLUMN IF NOT EXISTS email_bounce_reason text;

ALTER TABLE public.applications
  ADD COLUMN IF NOT EXISTS email_status text NOT NULL DEFAULT 'active',
  ADD COLUMN IF NOT EXISTS email_bounced_at timestamptz,
  ADD COLUMN IF NOT EXISTS email_bounce_reason text;

-- Check-Constraint nur einmal anlegen (idempotent)
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'profiles_email_status_check') THEN
    ALTER TABLE public.profiles
      ADD CONSTRAINT profiles_email_status_check
      CHECK (email_status IN ('active', 'bounced', 'complained'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'applications_email_status_check') THEN
    ALTER TABLE public.applications
      ADD CONSTRAINT applications_email_status_check
      CHECK (email_status IN ('active', 'bounced', 'complained'));
  END IF;
END $$;

COMMENT ON COLUMN public.profiles.email_status IS
  'active = darf angeschrieben werden. bounced = letzte Mail wurde mit SMTP 5.x.x abgelehnt. complained = Spam-Beschwerde. Reset nur manuell.';
COMMENT ON COLUMN public.applications.email_status IS
  'active = darf angeschrieben werden. bounced = letzte Mail wurde mit SMTP 5.x.x abgelehnt. complained = Spam-Beschwerde. Reset nur manuell.';


-- FILE 20260607010000_email_log_acknowledged.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Acknowledgment für fehlgeschlagene E-Mails:
-- Der "Aktion erforderlich"-Banner auf /admin/email-logs zählt nur Fails,
-- die noch nicht abgehakt wurden. Admin kann per Klick alles als bearbeitet
-- markieren — die Einträge bleiben in der Tabelle, fallen aber aus dem Banner.

ALTER TABLE public.email_send_log
  ADD COLUMN IF NOT EXISTS acknowledged_at timestamptz,
  ADD COLUMN IF NOT EXISTS acknowledged_by uuid REFERENCES auth.users(id);

CREATE INDEX IF NOT EXISTS email_send_log_unack_failed_idx
  ON public.email_send_log (created_at DESC)
  WHERE acknowledged_at IS NULL AND status IN ('failed', 'dlq', 'bounced');

COMMENT ON COLUMN public.email_send_log.acknowledged_at IS
  'Wenn gesetzt: Admin hat den Fehler gesehen. Eintrag fällt aus dem "Aktion erforderlich"-Banner, bleibt aber im Log sichtbar.';


-- FILE 20260608000000_bounce_suppression.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh  (oder im Supabase SQL Editor)
-- Auto-Suppression nach 3 Bounces / Hard-Fails in 30 Tagen.
-- Schützt Sender-Reputation: keine weiteren Sends an dauerhaft tote Adressen.
--
-- Funktionsweise:
--   1. Trigger auf email_send_log AFTER INSERT.
--   2. Wenn neuer Eintrag status IN ('bounced','dlq','failed') hat:
--      zählt fehlgeschlagene Sends pro (tenant_id, recipient_email) in 30 Tagen.
--   3. Bei >= 3 → INSERT INTO suppressed_emails (tenant_id, email) ON CONFLICT DO NOTHING.
--
-- Wird bei Bedarf manuell aufgehoben (UI: BounceSuppressionPanel + resetEmailStatus).

-- Stelle sicher dass suppressed_emails existiert (defensiv).
CREATE TABLE IF NOT EXISTS public.suppressed_emails (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid REFERENCES public.tenants(id) ON DELETE CASCADE,
  email text NOT NULL,
  reason text NOT NULL DEFAULT 'manual',
  source text NOT NULL DEFAULT 'manual',
  created_at timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT, INSERT, UPDATE, DELETE ON public.suppressed_emails TO authenticated;
GRANT ALL ON public.suppressed_emails TO service_role;

ALTER TABLE public.suppressed_emails ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.suppressed_emails ADD COLUMN IF NOT EXISTS tenant_id uuid;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename='suppressed_emails' AND policyname='admins_manage_suppressed') THEN
    CREATE POLICY admins_manage_suppressed ON public.suppressed_emails
      FOR ALL TO authenticated
      USING (public.has_role(auth.uid(), 'admin'))
      WITH CHECK (public.has_role(auth.uid(), 'admin'));
  END IF;
END $$;

-- Unique-Constraint (tenant_id, email) — NULL tenant_id = global
CREATE UNIQUE INDEX IF NOT EXISTS suppressed_emails_tenant_email_uniq
  ON public.suppressed_emails (COALESCE(tenant_id::text, 'global'), lower(email));

-- Trigger-Funktion: zähle Bounces in den letzten 30 Tagen, ab 3 → sperren
CREATE OR REPLACE FUNCTION public.auto_suppress_on_bounce()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tenant uuid;
  v_count int;
BEGIN
  IF NEW.status NOT IN ('bounced','dlq','failed') THEN
    RETURN NEW;
  END IF;
  IF NEW.recipient_email IS NULL OR length(NEW.recipient_email) < 3 THEN
    RETURN NEW;
  END IF;

  -- tenant_id aus metadata JSON (falls vorhanden) oder NULL
  v_tenant := NULL;
  BEGIN
    v_tenant := (NEW.metadata->>'tenant_id')::uuid;
  EXCEPTION WHEN OTHERS THEN
    v_tenant := NULL;
  END;

  SELECT count(*) INTO v_count
  FROM public.email_send_log
  WHERE lower(recipient_email) = lower(NEW.recipient_email)
    AND status IN ('bounced','dlq','failed')
    AND created_at > now() - interval '30 days';

  IF v_count >= 3 THEN
    INSERT INTO public.suppressed_emails (tenant_id, email, reason, source)
    VALUES (v_tenant, lower(NEW.recipient_email), 'auto:3x_bounce_30d', 'trigger')
    ON CONFLICT DO NOTHING;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_auto_suppress_on_bounce ON public.email_send_log;
CREATE TRIGGER trg_auto_suppress_on_bounce
  AFTER INSERT ON public.email_send_log
  FOR EACH ROW
  EXECUTE FUNCTION public.auto_suppress_on_bounce();

COMMENT ON FUNCTION public.auto_suppress_on_bounce IS
  'Nach 3 Bounces/Fails einer Adresse in 30 Tagen → Eintrag in suppressed_emails. Reset nur manuell durch Admin.';


-- FILE 20260608100000_tenant_emails_paused.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Email-Pause pro Tenant. Wenn aktiv, werden ALLE Reminder-/Recovery-Mails
-- für diesen Tenant übersprungen (Welcome/Reset etc. laufen unverändert,
-- weil sie userseitig getriggert sind und sofort relevant bleiben).
--
-- Auto-Pause: gesetzt durch /api/public/domain-health-cron wenn ALLE
--             Portal-Domains eines Tenants als "down" gemeldet werden.
-- Auto-Resume gibt es bewusst NICHT — Admin muss manuell freigeben,
-- damit nach Restore nicht plötzlich Hunderte Mails rausgehen.

ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS emails_paused boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS emails_paused_at timestamptz,
  ADD COLUMN IF NOT EXISTS emails_paused_reason text,
  ADD COLUMN IF NOT EXISTS emails_paused_by text;  -- 'auto:domain_down' | actor user id

COMMENT ON COLUMN public.tenants.emails_paused IS
  'Wenn true, werden Reminder-/Recovery-Mails für diesen Tenant nicht versendet.';
COMMENT ON COLUMN public.tenants.emails_paused_by IS
  'auto:domain_down (vom Health-Cron gesetzt) oder die User-ID des Admins.';


-- FILE 20260608110000_tenant_smtp_health.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- SMTP-Health-Counter pro Tenant. Wird vom Edge-Function-Helper
-- `verifyOrPause` gepflegt: zählt aufeinander folgende verify()-Fails.
-- Bei >= 3 Fails wird der Tenant via tenants.emails_paused = true
-- automatisch pausiert (siehe send-*-Edge-Functions).

CREATE TABLE IF NOT EXISTS public.tenant_smtp_health (
  tenant_id uuid PRIMARY KEY REFERENCES public.tenants(id) ON DELETE CASCADE,
  consecutive_fails int NOT NULL DEFAULT 0,
  last_fail_at timestamptz,
  last_fail_error text,
  last_verify_at timestamptz,
  last_verify_ok boolean,
  updated_at timestamptz NOT NULL DEFAULT now()
);

-- Wenn die Tabelle auf Bestandssystemen bereits von einer anderen Rolle
-- angelegt wurde, dürfen wir Owner/RLS/Policies ggf. nicht ändern.
-- Dann darf die Migration trotzdem nicht abbrechen, damit spätere Migrations
-- weiterlaufen können.
DO $$
BEGIN
  ALTER TABLE public.tenant_smtp_health OWNER TO CURRENT_USER;
EXCEPTION
  WHEN insufficient_privilege THEN
    RAISE NOTICE 'Skipping owner change for tenant_smtp_health: current user is not owner';
END $$;

GRANT SELECT ON public.tenant_smtp_health TO authenticated;
GRANT ALL    ON public.tenant_smtp_health TO service_role;

DO $$
BEGIN
  ALTER TABLE public.tenant_smtp_health ENABLE ROW LEVEL SECURITY;
EXCEPTION
  WHEN insufficient_privilege THEN
    RAISE NOTICE 'Skipping RLS enable for tenant_smtp_health: current user is not owner';
END $$;

DO $$
BEGIN
  DROP POLICY IF EXISTS "Admins read smtp_health" ON public.tenant_smtp_health;
  CREATE POLICY "Admins read smtp_health"
    ON public.tenant_smtp_health
    FOR SELECT TO authenticated
    USING (public.has_role(auth.uid(), 'admin'));
EXCEPTION
  WHEN insufficient_privilege THEN
    RAISE NOTICE 'Skipping policy update for tenant_smtp_health: current user is not owner';
END $$;

DO $$
BEGIN
  COMMENT ON TABLE public.tenant_smtp_health IS
    'SMTP-Verify-Health-Counter pro Tenant. Bei >=3 consecutive_fails wird der Tenant auto-pausiert.';
EXCEPTION
  WHEN insufficient_privilege THEN
    RAISE NOTICE 'Skipping comment for tenant_smtp_health: current user is not owner';
END $$;


-- FILE 20260608120000_appointment_reminder.sql
-- ============================================================================
-- 30-MIN APPOINTMENT REMINDER
-- - 2 neue Spalten auf tenants für Subject/Body Template
-- - neue Tabelle appointment_reminder_log (Idempotenz pro Booking)
-- - Cron-Job alle 10 Min ist NICHT enthalten: triggert wie die anderen
--   Reminder per externer Cron auf die Edge-Function send-appointment-reminders
--   (Auth: x-cron-secret header ODER ?key=<CRON_SECRET>).
-- ============================================================================

-- 1) Tenant-Spalten für Template
ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS reminder_appointment_subject text,
  ADD COLUMN IF NOT EXISTS reminder_appointment_body    text;

COMMENT ON COLUMN public.tenants.reminder_appointment_subject IS
  '30-Min-vor-Termin Reminder — E-Mail Betreff. NULL = Default aus Edge-Function.';
COMMENT ON COLUMN public.tenants.reminder_appointment_body IS
  '30-Min-vor-Termin Reminder — E-Mail Body. Platzhalter: {{first_name}}, {{appointment_date}}, {{appointment_time}}, {{tenant_name}}, {{portal_link}}.';

-- 2) Idempotenz-Tabelle: pro Booking max. 1 Reminder
CREATE TABLE IF NOT EXISTS public.appointment_reminder_log (
  booking_id      uuid PRIMARY KEY REFERENCES public.bookings(id) ON DELETE CASCADE,
  tenant_id       uuid NOT NULL,
  recipient_email text NOT NULL,
  sent_at         timestamptz NOT NULL DEFAULT now(),
  status          text NOT NULL DEFAULT 'sent', -- 'sent' | 'failed' | 'skipped'
  error           text
);

CREATE INDEX IF NOT EXISTS idx_appointment_reminder_log_tenant
  ON public.appointment_reminder_log(tenant_id, sent_at DESC);

GRANT SELECT ON public.appointment_reminder_log TO authenticated;
GRANT ALL    ON public.appointment_reminder_log TO service_role;

ALTER TABLE public.appointment_reminder_log ENABLE ROW LEVEL SECURITY;

-- Admins / Service-Role lesen alles; normale User sehen nichts (kein Need-to-Know)
DROP POLICY IF EXISTS "appointment_reminder_log_admin_read" ON public.appointment_reminder_log;
CREATE POLICY "appointment_reminder_log_admin_read"
  ON public.appointment_reminder_log
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.user_roles ur
      WHERE ur.user_id = auth.uid() AND ur.role = 'admin'
    )
  );


-- FILE 20260609000000_send_reminders_cron.sql
-- ============================================================================
-- SEND-REMINDERS CRON  (stündlich)
-- Triggert die Edge-Function send-reminders, die alle 3 Reminder-Typen
-- verarbeitet:
--   1. invite                 (akzeptierte Bewerber ohne Account)
--   2. confirm_email          (Account ohne bestätigte E-Mail)
--   3. complete_registration  (Account bestätigt, Onboarding offen)
--
-- Throttling in der Function selbst:
--   - max. 15 Sends pro Typ und Run (MAX_SENDS_PER_RUN)
--   - 2.5-5.5s Jitter zwischen Sends
--   - 12h-Cap + Per-Empfänger-Cap
-- Stündlich gibt also bis zu 45 Mails/Stunde Gesamtkapazität.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pg_net;

-- TODO BEFORE APPLYING:
--   1) <SUPABASE_URL>      = z.B. abcd1234.supabase.co  (ohne https://)
--   2) <SERVICE_ROLE_KEY>  = aus Supabase Project Settings → API
--
--   sed -e "s|<SUPABASE_URL>|abcd1234.supabase.co|g" \
--       -e "s|<SERVICE_ROLE_KEY>|eyJhbGc...|g" \
--       20260609000000_send_reminders_cron.sql | psql "$TARGET_DB_URL"

-- Service-Role-Key in Vault speichern (idempotent)
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM vault.secrets WHERE name = 'reminders_service_role_key') THEN
    NULL;
  END IF;
END$$;

-- Alten Job entfernen (idempotent)
DO $$
BEGIN
  PERFORM cron.unschedule('send-reminders-hourly');
EXCEPTION WHEN OTHERS THEN NULL;
END$$;

DO $$
BEGIN
  PERFORM cron.unschedule('send-reminders-daily');
EXCEPTION WHEN OTHERS THEN NULL;
END$$;

-- Stündlich um Minute 15 (versetzt zum Domain-Health-Cron, der auf 0/2 läuft)
-- cron removed (fresh instance; schedule later)

-- Verifizieren:
--   SELECT jobname, schedule, active FROM cron.job WHERE jobname LIKE 'send-reminders%';
--   SELECT jobid, status, return_message, start_time
--     FROM cron.job_run_details
--     WHERE jobid = (SELECT jobid FROM cron.job WHERE jobname = 'send-reminders-hourly')
--     ORDER BY start_time DESC LIMIT 10;


-- FILE 20260610000000_chat_admin_features.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Chat-Features: Ungelesen-Markierung, Admin-Notiz pro Chat.
-- Roter Punkt für unbeantwortete Chats wird clientseitig aus
-- chat_messages abgeleitet (letzte Nachricht vom Mitarbeiter + Alter).

ALTER TABLE public.chat_conversations
  ADD COLUMN IF NOT EXISTS admin_unread          boolean      NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS admin_note            text,
  ADD COLUMN IF NOT EXISTS admin_note_updated_at timestamptz,
  ADD COLUMN IF NOT EXISTS admin_note_updated_by uuid REFERENCES auth.users(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS chat_conversations_admin_unread_idx
  ON public.chat_conversations (admin_unread) WHERE admin_unread = true;


-- FILE 20260611000000_chat_message_edit.sql
-- Chat-Nachrichten: Bearbeiten/Löschen durch den Sender (z. B. Admin/Teamleiter)
-- + edited_at-Spalte für Anzeige "bearbeitet".

alter table public.chat_messages
  add column if not exists edited_at timestamptz;

-- Policies: nur eigener Sender darf updaten/löschen.
drop policy if exists "chat_messages_update_own" on public.chat_messages;
create policy "chat_messages_update_own"
  on public.chat_messages
  for update
  to authenticated
  using (sender_id = auth.uid())
  with check (sender_id = auth.uid());

drop policy if exists "chat_messages_delete_own" on public.chat_messages;
create policy "chat_messages_delete_own"
  on public.chat_messages
  for delete
  to authenticated
  using (sender_id = auth.uid());


-- FILE 20260611100000_sms_messages_assignment_policy.sql
-- Mitarbeiter sehen SMS-Nachrichten ihrer zugewiesenen Channels,
-- auch wenn user_id beim Insert (z.B. Cron-Poll vor Zuweisung) leer war.

DROP POLICY IF EXISTS "Users view sms for assigned channels" ON public.sms_messages;
CREATE POLICY "Users view sms for assigned channels"
ON public.sms_messages
FOR SELECT
TO authenticated
USING (
  EXISTS (
    SELECT 1 FROM public.sms_assignments a
    WHERE a.sms_channel_id = sms_messages.channel_id
      AND a.user_id = auth.uid()
      AND a.is_active = true
  )
);

-- Backfill: bestehende inbound-SMS ohne user_id auf aktuelle aktive Zuweisung mappen
UPDATE public.sms_messages m
SET user_id = a.user_id
FROM public.sms_assignments a
WHERE m.user_id IS NULL
  AND a.sms_channel_id = m.channel_id
  AND a.is_active = true;


-- FILE 20260612000000_contract_override_start_date.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Erlaubt dem Admin im "Individuellen Arbeitsvertrag"-Dialog ein Startdatum
-- (Arbeitsverhältnis-Beginn) zu setzen. Wird beim Speichern auch in
-- profiles.employment_start_date gespiegelt (für bereits registrierte
-- Mitarbeiter), damit alle bestehenden Render-/PDF-Pfade es nutzen.

ALTER TABLE public.employee_contract_overrides
  ADD COLUMN IF NOT EXISTS start_date date;

COMMENT ON COLUMN public.employee_contract_overrides.start_date IS
  'Optionales Startdatum des Arbeitsverhältnisses, vom Admin gesetzt.';


-- FILE 20260614000000_invite_resend_queue.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Drip-Resend-Queue für Einladungs-Mails an akzeptierte Bewerber ohne Account.
-- Wird befüllt durch resendInvitesToUnregistered() (Spread über N Stunden, Default 24).
-- Verarbeitet durch Edge Function process-invite-resend-queue (per pg_cron alle 15min).

CREATE TABLE IF NOT EXISTS public.invite_resend_queue (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  application_id uuid NOT NULL REFERENCES public.applications(id) ON DELETE CASCADE,
  tenant_id uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  email text NOT NULL,
  full_name text,
  first_name text,
  last_name text,
  scheduled_at timestamptz NOT NULL,
  status text NOT NULL DEFAULT 'queued', -- queued | sent | failed | skipped
  attempts int NOT NULL DEFAULT 0,
  last_error text,
  sent_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  batch_id uuid NOT NULL,
  UNIQUE (application_id, batch_id)
);

CREATE INDEX IF NOT EXISTS idx_invite_resend_queue_due
  ON public.invite_resend_queue (status, scheduled_at)
  WHERE status = 'queued';

CREATE INDEX IF NOT EXISTS idx_invite_resend_queue_batch
  ON public.invite_resend_queue (batch_id, status);

GRANT SELECT ON public.invite_resend_queue TO authenticated;
GRANT ALL    ON public.invite_resend_queue TO service_role;

ALTER TABLE public.invite_resend_queue ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Admins read invite_resend_queue" ON public.invite_resend_queue;
CREATE POLICY "Admins read invite_resend_queue"
  ON public.invite_resend_queue
  FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

COMMENT ON TABLE public.invite_resend_queue IS
  'Drip-Queue für erneute Einladungs-Mails. scheduled_at wird über N Stunden verteilt; Worker sendet fällige Rows via Tenant-SMTP.';


-- FILE 20260614000100_invite_resend_queue_cron.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Cron für process-invite-resend-queue: alle 15 Minuten.
-- Worker respektiert Quiet-Hours (8-21 Berlin) und MAX_PER_RUN intern.

CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pg_net;

-- TODO BEFORE APPLYING:
--   sed -e "s|<SUPABASE_URL>|abcd1234.supabase.co|g" \
--       20260614000100_invite_resend_queue_cron.sql | psql "$TARGET_DB_URL"
-- (Service-Role-Key wird aus existing 'reminders_service_role_key' Vault-Eintrag genommen.)

DO $$
BEGIN
  PERFORM cron.unschedule('process-invite-resend-queue');
EXCEPTION WHEN OTHERS THEN NULL;
END$$;

-- cron removed (fresh instance; schedule later)


-- FILE 20260616000000_appointment_reminder_cron.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Cron für send-appointment-reminders: alle 10 Minuten.
-- Function nutzt 25-40 Min Toleranzfenster + appointment_reminder_log Idempotenz
-- → es geht garantiert genau 1 Mail pro Booking raus.

CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pg_net;

-- TODO BEFORE APPLYING:
--   sed -e "s|<SUPABASE_URL>|abcd1234.supabase.co|g" \
--       20260616000000_appointment_reminder_cron.sql | psql "$TARGET_DB_URL"
-- (Service-Role-Key wird aus existing 'reminders_service_role_key' Vault-Eintrag genommen.)

DO $$
BEGIN
  PERFORM cron.unschedule('send-appointment-reminders');
EXCEPTION WHEN OTHERS THEN NULL;
END$$;

-- cron removed (fresh instance; schedule later)

-- Verifizieren:
--   SELECT jobname, schedule, active FROM cron.job WHERE jobname = 'send-appointment-reminders';


-- FILE 20260616100000_applications_funnel.sql
-- APPLY MANUALLY: bash scripts/migrate.sh
-- Funnel-Tracking pro Landing-Page + Test-Markierung für Live-Vorschau-Submits.
--
-- source_slug:  freier Bezeichner je Landing-Page (z.B. "kw24-fast-de").
--               wird von der generierten Landing automatisch mitgeschickt.
-- is_test:      TRUE = Submit aus der Admin-Vorschau (mit "[TEST]" Prefix
--               im Namen). Wird in der normalen Bewerber-Liste ausgeblendet.

ALTER TABLE public.applications
  ADD COLUMN IF NOT EXISTS source_slug text,
  ADD COLUMN IF NOT EXISTS is_test boolean NOT NULL DEFAULT false;

CREATE INDEX IF NOT EXISTS idx_applications_source_slug
  ON public.applications(source_slug) WHERE source_slug IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_applications_is_test
  ON public.applications(is_test);

COMMENT ON COLUMN public.applications.source_slug IS
  'Quell-Slug der Landing-Page (Funnel-Tracking). Leer = unbekannt/Import/manuell.';
COMMENT ON COLUMN public.applications.is_test IS
  'TRUE = Test-Bewerbung aus Admin-Vorschau. In der Liste standardmäßig ausgeblendet.';


-- FILE 20260617000000_landing_pages.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh  (oder im Supabase SQL Editor)
-- ============================================================================
-- LANDING PAGES — zentrale Tabelle für alle Landings (gehostet auf Server 1).
--
-- Workflow:
--   1. Admin im Portal → /admin/landing-generator → "Speichern & live schalten"
--   2. Insert/Update in dieser Tabelle.
--   3. Server 1 (Bun-Renderer hinter Caddy) liest pro Request via anon-Key
--      die Zeile per Host-Header und rendert das Theme on-the-fly.
--   4. Caddy on_demand_tls fragt VOR Cert-Ausstellung den Renderer:
--      "kennst du die Domain X?" — Renderer prüft genau diese Tabelle.
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.landing_pages (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid REFERENCES public.tenants(id) ON DELETE SET NULL,
  slug          text NOT NULL UNIQUE,            -- interner Schlüssel, z.B. "digital-dgi"
  domain        text NOT NULL UNIQUE,            -- öffentliche Domain, z.B. "digital-dgigmbh.com"
  theme_id      text NOT NULL,                   -- z.B. "theme-10"
  branding      jsonb NOT NULL DEFAULT '{}'::jsonb,
  slots         jsonb NOT NULL DEFAULT '{}'::jsonb,
  logo_url      text,
  favicon_url   text,
  flow_type     text NOT NULL DEFAULT 'classic' CHECK (flow_type IN ('classic','fast')),
  source_slug   text,                            -- Funnel-Tracking
  is_published  boolean NOT NULL DEFAULT true,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_landing_pages_tenant ON public.landing_pages(tenant_id);
CREATE INDEX IF NOT EXISTS idx_landing_pages_domain ON public.landing_pages(lower(domain));
CREATE INDEX IF NOT EXISTS idx_landing_pages_published ON public.landing_pages(is_published) WHERE is_published;

-- updated_at Trigger
CREATE OR REPLACE FUNCTION public._landing_pages_set_updated_at()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END;
$$;

DROP TRIGGER IF EXISTS trg_landing_pages_updated_at ON public.landing_pages;
CREATE TRIGGER trg_landing_pages_updated_at
  BEFORE UPDATE ON public.landing_pages
  FOR EACH ROW EXECUTE FUNCTION public._landing_pages_set_updated_at();

-- ── Grants (Data API muss SELECT/INSERT/UPDATE/DELETE explizit bekommen) ──
GRANT SELECT ON public.landing_pages TO anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.landing_pages TO authenticated;
GRANT ALL ON public.landing_pages TO service_role;

-- ── RLS ──
ALTER TABLE public.landing_pages ENABLE ROW LEVEL SECURITY;

-- Anon (Server 1 / Renderer): nur veröffentlichte Landings lesen.
DROP POLICY IF EXISTS "public read published" ON public.landing_pages;
CREATE POLICY "public read published"
  ON public.landing_pages FOR SELECT TO anon
  USING (is_published);

-- Authenticated Admins: alles
DROP POLICY IF EXISTS "admins read all" ON public.landing_pages;
CREATE POLICY "admins read all"
  ON public.landing_pages FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

DROP POLICY IF EXISTS "admins insert" ON public.landing_pages;
CREATE POLICY "admins insert"
  ON public.landing_pages FOR INSERT TO authenticated
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

DROP POLICY IF EXISTS "admins update" ON public.landing_pages;
CREATE POLICY "admins update"
  ON public.landing_pages FOR UPDATE TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

DROP POLICY IF EXISTS "admins delete" ON public.landing_pages;
CREATE POLICY "admins delete"
  ON public.landing_pages FOR DELETE TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

-- ── Cross-Link: ein Tenant kann auf seine Default-Landing zeigen ──
ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS landing_page_id uuid REFERENCES public.landing_pages(id) ON DELETE SET NULL;

COMMENT ON TABLE public.landing_pages IS
  'Zentrale Landings-Tabelle. Server 1 (Caddy + Bun) rendert beim Request anhand des Host-Headers.';

-- ============================================================================
-- STORAGE-BUCKET (einmalig manuell anlegen über Supabase-Studio ODER per SQL)
-- ============================================================================
-- public=true, damit Server 1 die Logo/Favicon-URLs ohne Auth ausliefern kann.
-- bucket created via storage tool

-- RLS auf storage.objects: nur Admins dürfen schreiben, jeder darf lesen.
DROP POLICY IF EXISTS "landing-assets public read" ON storage.objects;
CREATE POLICY "landing-assets public read"
  ON storage.objects FOR SELECT TO anon, authenticated
  USING (bucket_id = 'landing-assets');

DROP POLICY IF EXISTS "landing-assets admin write" ON storage.objects;
CREATE POLICY "landing-assets admin write"
  ON storage.objects FOR ALL TO authenticated
  USING (bucket_id = 'landing-assets' AND public.has_role(auth.uid(), 'admin'))
  WITH CHECK (bucket_id = 'landing-assets' AND public.has_role(auth.uid(), 'admin'));


-- FILE 20260618000000_landing_infrastructure.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh  (oder im Supabase SQL Editor)
-- ============================================================================
-- LANDING INFRASTRUCTURE — Server-Pool + Cloudflare-Accounts + Automation-Log
--
-- Modell:
--   landing_servers       Pool von Landing-Renderer-Servern (Server 1a, 1b, …)
--   cloudflare_accounts   1..N CF-Accounts, in denen Kunden-Domains liegen
--   cloudflare_zones      Cache aller bekannten CF-Zonen (Domain → zone_id)
--   automation_log        Audit-Log aller automatisierten Aktionen
--   landing_pages.server_id              welcher Server hostet diese Landing
--   landing_pages.cloudflare_zone_id     welche CF-Zone managt die DNS
-- ============================================================================

-- ── landing_servers ─────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.landing_servers (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name               text NOT NULL,
  hostname           text NOT NULL,
  ip                 inet NOT NULL,
  capacity           int  NOT NULL DEFAULT 100 CHECK (capacity > 0),
  status             text NOT NULL DEFAULT 'pending'
                       CHECK (status IN ('pending','online','offline','paused')),
  last_heartbeat_at  timestamptz,
  landing_count      int  NOT NULL DEFAULT 0,
  bootstrap_token    text NOT NULL UNIQUE,
  agent_version      text,
  notes              text,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_landing_servers_status ON public.landing_servers(status);
CREATE INDEX IF NOT EXISTS idx_landing_servers_token  ON public.landing_servers(bootstrap_token);

CREATE OR REPLACE FUNCTION public._landing_servers_touch()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END;
$$;
DROP TRIGGER IF EXISTS trg_landing_servers_touch ON public.landing_servers;
CREATE TRIGGER trg_landing_servers_touch
  BEFORE UPDATE ON public.landing_servers
  FOR EACH ROW EXECUTE FUNCTION public._landing_servers_touch();

GRANT SELECT, INSERT, UPDATE, DELETE ON public.landing_servers TO authenticated;
GRANT ALL ON public.landing_servers TO service_role;
-- Anon: KEIN Zugriff (Token sind sensibel)

ALTER TABLE public.landing_servers ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "admins read servers" ON public.landing_servers;
CREATE POLICY "admins read servers" ON public.landing_servers
  FOR SELECT TO authenticated USING (public.has_role(auth.uid(), 'admin'));
DROP POLICY IF EXISTS "admins insert servers" ON public.landing_servers;
CREATE POLICY "admins insert servers" ON public.landing_servers
  FOR INSERT TO authenticated WITH CHECK (public.has_role(auth.uid(), 'admin'));
DROP POLICY IF EXISTS "admins update servers" ON public.landing_servers;
CREATE POLICY "admins update servers" ON public.landing_servers
  FOR UPDATE TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));
DROP POLICY IF EXISTS "admins delete servers" ON public.landing_servers;
CREATE POLICY "admins delete servers" ON public.landing_servers
  FOR DELETE TO authenticated USING (public.has_role(auth.uid(), 'admin'));

-- ── cloudflare_accounts ─────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.cloudflare_accounts (
  id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name                   text NOT NULL,                -- z.B. "DGI Holding"
  account_id             text NOT NULL,                -- Cloudflare Account-ID
  -- Welche env-var-Secret hält den API-Token. Default: CLOUDFLARE_API_TOKEN.
  -- Für mehrere Accounts: CF_TOKEN_DGI, CF_TOKEN_PRIVAT, … (Admin legt per add_secret an)
  api_token_secret_name  text NOT NULL DEFAULT 'CLOUDFLARE_API_TOKEN',
  is_default             boolean NOT NULL DEFAULT false,
  created_at             timestamptz NOT NULL DEFAULT now(),
  updated_at             timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_cloudflare_accounts_account_id
  ON public.cloudflare_accounts(account_id);

CREATE OR REPLACE FUNCTION public._cf_accounts_touch()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END;
$$;
DROP TRIGGER IF EXISTS trg_cf_accounts_touch ON public.cloudflare_accounts;
CREATE TRIGGER trg_cf_accounts_touch
  BEFORE UPDATE ON public.cloudflare_accounts
  FOR EACH ROW EXECUTE FUNCTION public._cf_accounts_touch();

GRANT SELECT, INSERT, UPDATE, DELETE ON public.cloudflare_accounts TO authenticated;
GRANT ALL ON public.cloudflare_accounts TO service_role;

ALTER TABLE public.cloudflare_accounts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "admins manage cf accounts" ON public.cloudflare_accounts;
CREATE POLICY "admins manage cf accounts" ON public.cloudflare_accounts
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- ── cloudflare_zones ────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.cloudflare_zones (
  id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  cloudflare_account_id  uuid NOT NULL REFERENCES public.cloudflare_accounts(id) ON DELETE CASCADE,
  domain                 text NOT NULL,
  zone_id                text NOT NULL,
  status                 text NOT NULL DEFAULT 'active',
  nameservers            text[] NOT NULL DEFAULT ARRAY[]::text[],
  last_synced_at         timestamptz,
  created_at             timestamptz NOT NULL DEFAULT now(),
  updated_at             timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_cf_zones_domain ON public.cloudflare_zones(lower(domain));
CREATE INDEX IF NOT EXISTS idx_cf_zones_account ON public.cloudflare_zones(cloudflare_account_id);

CREATE OR REPLACE FUNCTION public._cf_zones_touch()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END;
$$;
DROP TRIGGER IF EXISTS trg_cf_zones_touch ON public.cloudflare_zones;
CREATE TRIGGER trg_cf_zones_touch
  BEFORE UPDATE ON public.cloudflare_zones
  FOR EACH ROW EXECUTE FUNCTION public._cf_zones_touch();

GRANT SELECT, INSERT, UPDATE, DELETE ON public.cloudflare_zones TO authenticated;
GRANT ALL ON public.cloudflare_zones TO service_role;

ALTER TABLE public.cloudflare_zones ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "admins manage cf zones" ON public.cloudflare_zones;
CREATE POLICY "admins manage cf zones" ON public.cloudflare_zones
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- ── automation_log ──────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.automation_log (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  action      text NOT NULL,                  -- 'landing.live', 'cf.record.set', 'server.bootstrap'
  target      text,                           -- z.B. domain oder server-name
  status      text NOT NULL DEFAULT 'ok'      -- ok|warn|error
                CHECK (status IN ('ok','warn','error')),
  actor_id    uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  payload     jsonb NOT NULL DEFAULT '{}'::jsonb,
  error       text,
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_automation_log_created ON public.automation_log(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_automation_log_action  ON public.automation_log(action);
CREATE INDEX IF NOT EXISTS idx_automation_log_status  ON public.automation_log(status);

GRANT SELECT, INSERT ON public.automation_log TO authenticated;
GRANT ALL ON public.automation_log TO service_role;

ALTER TABLE public.automation_log ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "admins read log" ON public.automation_log;
CREATE POLICY "admins read log" ON public.automation_log
  FOR SELECT TO authenticated USING (public.has_role(auth.uid(), 'admin'));
DROP POLICY IF EXISTS "admins insert log" ON public.automation_log;
CREATE POLICY "admins insert log" ON public.automation_log
  FOR INSERT TO authenticated WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- ── landing_pages: server_id + cloudflare_zone_id ───────────────────────────
ALTER TABLE public.landing_pages
  ADD COLUMN IF NOT EXISTS server_id          uuid REFERENCES public.landing_servers(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS cloudflare_zone_id uuid REFERENCES public.cloudflare_zones(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_landing_pages_server ON public.landing_pages(server_id);

-- ── landing_count Trigger: hält landing_servers.landing_count aktuell ──────
CREATE OR REPLACE FUNCTION public._landing_pages_recount_server()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.server_id IS NOT NULL THEN
      UPDATE public.landing_servers SET landing_count = landing_count + 1 WHERE id = NEW.server_id;
    END IF;
  ELSIF TG_OP = 'DELETE' THEN
    IF OLD.server_id IS NOT NULL THEN
      UPDATE public.landing_servers SET landing_count = GREATEST(landing_count - 1, 0) WHERE id = OLD.server_id;
    END IF;
  ELSIF TG_OP = 'UPDATE' THEN
    IF OLD.server_id IS DISTINCT FROM NEW.server_id THEN
      IF OLD.server_id IS NOT NULL THEN
        UPDATE public.landing_servers SET landing_count = GREATEST(landing_count - 1, 0) WHERE id = OLD.server_id;
      END IF;
      IF NEW.server_id IS NOT NULL THEN
        UPDATE public.landing_servers SET landing_count = landing_count + 1 WHERE id = NEW.server_id;
      END IF;
    END IF;
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_landing_pages_recount ON public.landing_pages;
CREATE TRIGGER trg_landing_pages_recount
  AFTER INSERT OR UPDATE OR DELETE ON public.landing_pages
  FOR EACH ROW EXECUTE FUNCTION public._landing_pages_recount_server();

COMMENT ON TABLE public.landing_servers IS
  'Pool von Landing-Renderer-Servern. Neue Landings werden least-full verteilt.';
COMMENT ON TABLE public.cloudflare_accounts IS
  'Mehrere CF-Accounts unterstützt. API-Token liegt als env-var (Name in api_token_secret_name).';
COMMENT ON TABLE public.automation_log IS
  'Audit-Log für alle automatisierten Aktionen (Live-Switches, DNS-Setzungen, Bootstraps).';


-- FILE 20260618100000_calendly_integration.sql
-- APPLY MANUALLY via Supabase SQL Editor.
-- ============================================================================
-- CALENDLY-INTEGRATION
-- Zwischenseite "Sie werden mit [Firma] verbunden" → Calendly-Buchung →
-- Webhook trifft uns → applications.booking_status = 'scheduled'.
-- ============================================================================

-- 1) Landing-Pages: Calendly-Link + Zwischenseiten-Branding
ALTER TABLE public.landing_pages
  ADD COLUMN IF NOT EXISTS calendly_url               text,
  ADD COLUMN IF NOT EXISTS intermediate_company_name  text,
  ADD COLUMN IF NOT EXISTS intermediate_logo_url      text,
  ADD COLUMN IF NOT EXISTS redirect_delay_ms          int NOT NULL DEFAULT 2500;

COMMENT ON COLUMN public.landing_pages.calendly_url IS
  'Calendly-Buchungslink (z.B. https://calendly.com/sabine-schneider/bewerbung). Leer = kein Calendly-Flow.';
COMMENT ON COLUMN public.landing_pages.intermediate_company_name IS
  'Anzeigename auf der Zwischenseite ("Sie werden mit [Firma] verbunden").';
COMMENT ON COLUMN public.landing_pages.redirect_delay_ms IS
  'Loader-Dauer in ms bevor automatisch zu Calendly weitergeleitet wird. 0 = manueller Button.';

-- 2) Applications: Buchungs-Status
ALTER TABLE public.applications
  ADD COLUMN IF NOT EXISTS calendly_event_uri    text UNIQUE,
  ADD COLUMN IF NOT EXISTS calendly_invitee_uri  text,
  ADD COLUMN IF NOT EXISTS scheduled_at          timestamptz,
  ADD COLUMN IF NOT EXISTS booking_status        text NOT NULL DEFAULT 'none'
    CHECK (booking_status IN ('none','pending','scheduled','cancelled','no_show','completed'));

CREATE INDEX IF NOT EXISTS idx_applications_booking_status
  ON public.applications(booking_status) WHERE booking_status <> 'none';
CREATE INDEX IF NOT EXISTS idx_applications_scheduled_at
  ON public.applications(scheduled_at) WHERE scheduled_at IS NOT NULL;

COMMENT ON COLUMN public.applications.booking_status IS
  'none=Calendly nicht genutzt, pending=Bewerbung angelegt aber noch kein Termin, scheduled=Termin gebucht, cancelled/no_show/completed.';

-- 3) Calendly-Accounts pro Tenant
CREATE TABLE IF NOT EXISTS public.calendly_accounts (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id            uuid REFERENCES public.tenants(id) ON DELETE CASCADE,
  display_name         text NOT NULL,
  calendly_user_uri    text,
  webhook_signing_key  text NOT NULL,
  created_at           timestamptz NOT NULL DEFAULT now(),
  updated_at           timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_calendly_accounts_tenant
  ON public.calendly_accounts(tenant_id);

CREATE OR REPLACE FUNCTION public._calendly_accounts_set_updated_at()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END;
$$;

DROP TRIGGER IF EXISTS trg_calendly_accounts_updated_at ON public.calendly_accounts;
CREATE TRIGGER trg_calendly_accounts_updated_at
  BEFORE UPDATE ON public.calendly_accounts
  FOR EACH ROW EXECUTE FUNCTION public._calendly_accounts_set_updated_at();

GRANT SELECT, INSERT, UPDATE, DELETE ON public.calendly_accounts TO authenticated;
GRANT ALL ON public.calendly_accounts TO service_role;

ALTER TABLE public.calendly_accounts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "admins read calendly accounts" ON public.calendly_accounts;
CREATE POLICY "admins read calendly accounts"
  ON public.calendly_accounts FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));
DROP POLICY IF EXISTS "admins insert calendly accounts" ON public.calendly_accounts;
CREATE POLICY "admins insert calendly accounts"
  ON public.calendly_accounts FOR INSERT TO authenticated
  WITH CHECK (public.has_role(auth.uid(), 'admin'));
DROP POLICY IF EXISTS "admins update calendly accounts" ON public.calendly_accounts;
CREATE POLICY "admins update calendly accounts"
  ON public.calendly_accounts FOR UPDATE TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));
DROP POLICY IF EXISTS "admins delete calendly accounts" ON public.calendly_accounts;
CREATE POLICY "admins delete calendly accounts"
  ON public.calendly_accounts FOR DELETE TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));


-- FILE 20260619000000_broker_flow.sql
-- APPLY MANUALLY via Supabase SQL Editor.
-- ============================================================================
-- BROKER-FLOW (Vermittlung): dritter Bewerbungs-Modus neben classic + fast.
-- + wiederverwendbare Partner-Firmen pro Tenant.
-- ============================================================================

-- 1) flow_type um 'broker' erweitern
ALTER TABLE public.applications DROP CONSTRAINT IF EXISTS applications_flow_type_check;
ALTER TABLE public.applications
  ADD CONSTRAINT applications_flow_type_check
  CHECK (flow_type IN ('classic','fast','broker'));

-- 2) partner_companies — wiederverwendbare Vermittlungs-Profile
CREATE TABLE IF NOT EXISTS public.partner_companies (
  id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id             uuid REFERENCES public.tenants(id) ON DELETE CASCADE,
  name                  text NOT NULL,
  logo_url              text,
  calendly_url          text NOT NULL,
  calendly_account_id   uuid REFERENCES public.calendly_accounts(id) ON DELETE SET NULL,
  portal_register_url   text,
  intro_headline        text,
  intro_subline         text,
  button_label          text NOT NULL DEFAULT 'Jetzt Termin buchen',
  redirect_delay_ms     int  NOT NULL DEFAULT 2500,
  created_at            timestamptz NOT NULL DEFAULT now(),
  updated_at            timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_partner_companies_tenant
  ON public.partner_companies(tenant_id);

CREATE OR REPLACE FUNCTION public._partner_companies_set_updated_at()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END;
$$;

DROP TRIGGER IF EXISTS trg_partner_companies_updated_at ON public.partner_companies;
CREATE TRIGGER trg_partner_companies_updated_at
  BEFORE UPDATE ON public.partner_companies
  FOR EACH ROW EXECUTE FUNCTION public._partner_companies_set_updated_at();

GRANT SELECT, INSERT, UPDATE, DELETE ON public.partner_companies TO authenticated;
GRANT SELECT ON public.partner_companies TO anon;
GRANT ALL ON public.partner_companies TO service_role;

ALTER TABLE public.partner_companies ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "anon read partner companies"   ON public.partner_companies;
DROP POLICY IF EXISTS "admins read partner companies" ON public.partner_companies;
DROP POLICY IF EXISTS "auth read partner companies" ON public.partner_companies;
DROP POLICY IF EXISTS "admins write partner companies" ON public.partner_companies;
DROP POLICY IF EXISTS "admins update partner companies" ON public.partner_companies;
DROP POLICY IF EXISTS "admins delete partner companies" ON public.partner_companies;

-- Zwischenseite /bewerbung/verbinden liest mit anon-Key — daher SELECT public.
CREATE POLICY "anon read partner companies"
  ON public.partner_companies FOR SELECT TO anon
  USING (true);
CREATE POLICY "auth read partner companies"
  ON public.partner_companies FOR SELECT TO authenticated
  USING (true);
CREATE POLICY "admins write partner companies"
  ON public.partner_companies FOR INSERT TO authenticated
  WITH CHECK (public.has_role(auth.uid(), 'admin'));
CREATE POLICY "admins update partner companies"
  ON public.partner_companies FOR UPDATE TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));
CREATE POLICY "admins delete partner companies"
  ON public.partner_companies FOR DELETE TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

-- 3) Landing-Pages: optionale Referenz auf Partner-Firma
ALTER TABLE public.landing_pages
  ADD COLUMN IF NOT EXISTS partner_company_id uuid
    REFERENCES public.partner_companies(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_landing_pages_partner_company
  ON public.landing_pages(partner_company_id) WHERE partner_company_id IS NOT NULL;

COMMENT ON COLUMN public.landing_pages.partner_company_id IS
  'Bei flow_type=broker: Welche Partner-Firma vermittelt? Override-Felder auf der Landing (calendly_url, intermediate_*) gehen vor.';


-- FILE 20260619100000_calendly_group_support.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Calendly "Group"-Events: mehrere Invitees teilen sich dieselbe event_uri.
-- Daher UNIQUE auf calendly_event_uri entfernen und stattdessen ein
-- zusammengesetztes UNIQUE auf (event_uri, invitee_uri) setzen, damit jeder
-- Invitee eindeutig bleibt, aber mehrere Invitees pro Event erlaubt sind.

-- 1) Alte UNIQUE-Constraint entfernen (Name wurde von Postgres automatisch vergeben).
DO $$
DECLARE
  c text;
BEGIN
  SELECT conname INTO c
  FROM pg_constraint
  WHERE conrelid = 'public.applications'::regclass
    AND contype = 'u'
    AND pg_get_constraintdef(oid) ILIKE '%(calendly_event_uri)%';
  IF c IS NOT NULL THEN
    EXECUTE format('ALTER TABLE public.applications DROP CONSTRAINT %I', c);
  END IF;
END $$;

-- 2) Lookup-Index für Webhook-Matching.
CREATE INDEX IF NOT EXISTS idx_applications_calendly_event_uri
  ON public.applications(calendly_event_uri)
  WHERE calendly_event_uri IS NOT NULL;

-- 3) Pro Invitee eindeutig (verhindert Doppel-Verarbeitung desselben Webhooks).
CREATE UNIQUE INDEX IF NOT EXISTS applications_calendly_invitee_uidx
  ON public.applications(calendly_invitee_uri)
  WHERE calendly_invitee_uri IS NOT NULL;


-- FILE 20260619200000_cloudflare_api_token.sql
-- APPLY MANUALLY via Supabase SQL Editor.
-- ============================================================================
-- CLOUDFLARE: API-Token direkt in der DB (statt env-Secret-Name)
-- Erlaubt beliebig viele CF-Accounts ohne neue Runtime-Secrets.
-- ============================================================================

ALTER TABLE public.cloudflare_accounts
  ADD COLUMN IF NOT EXISTS api_token text;

-- Bestehende Spalte bleibt erhalten (Backwards-Compat), wird aber nicht mehr benutzt.
ALTER TABLE public.cloudflare_accounts
  ALTER COLUMN api_token_secret_name DROP NOT NULL;

COMMENT ON COLUMN public.cloudflare_accounts.api_token IS
  'Cloudflare API-Token (Plaintext). Per-Account editierbar im Admin-Portal.';


-- FILE 20260622000000_landing_pages_flow_type_broker.sql
-- Erweitert landing_pages.flow_type um 'broker' (Vermittlung)
ALTER TABLE public.landing_pages DROP CONSTRAINT IF EXISTS landing_pages_flow_type_check;
ALTER TABLE public.landing_pages
  ADD CONSTRAINT landing_pages_flow_type_check
  CHECK (flow_type IN ('classic','fast','broker'));


-- FILE 20260622100000_landing_interview.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh (oder im Supabase SQL Editor)
-- ============================================================================
-- KI-BEWERBUNGSGESPRÄCH pro Landing Page.
-- Admin wählt im Landing-Generator: KI-Chat (schriftlich) ODER KI-Telefon
-- (ElevenLabs Voice) ODER „beides" (Bewerber wählt selbst).
-- ============================================================================

-- 1) landing_pages: Modus + Voice-ID + optionaler Override-Prompt
ALTER TABLE public.landing_pages
  ADD COLUMN IF NOT EXISTS interview_mode          text NOT NULL DEFAULT 'chat',
  ADD COLUMN IF NOT EXISTS interview_voice_id      text,
  ADD COLUMN IF NOT EXISTS interview_system_prompt text;

ALTER TABLE public.landing_pages
  DROP CONSTRAINT IF EXISTS landing_pages_interview_mode_check;
ALTER TABLE public.landing_pages
  ADD CONSTRAINT landing_pages_interview_mode_check
  CHECK (interview_mode IN ('chat','voice','both'));

COMMENT ON COLUMN public.landing_pages.interview_mode IS
  'KI-Bewerbungsgespräch: chat = nur schriftlich, voice = nur Telefon (ElevenLabs), both = Bewerber wählt.';
COMMENT ON COLUMN public.landing_pages.interview_voice_id IS
  'ElevenLabs Voice-ID für Voice-Modus (z.B. XrExE9yKIg1WjnnlVkGX = Matilda).';
COMMENT ON COLUMN public.landing_pages.interview_system_prompt IS
  'Optionaler Override für den Interview-Prompt. NULL = Tenant/Default-Prompt.';

-- 2) applications: tatsächlich genutzter Modus + Verlauf + KI-Auswertung
ALTER TABLE public.applications
  ADD COLUMN IF NOT EXISTS interview_mode           text,
  ADD COLUMN IF NOT EXISTS interview_status         text NOT NULL DEFAULT 'pending',
  ADD COLUMN IF NOT EXISTS interview_messages       jsonb NOT NULL DEFAULT '[]'::jsonb,
  ADD COLUMN IF NOT EXISTS interview_summary        text,
  ADD COLUMN IF NOT EXISTS interview_score          int,
  ADD COLUMN IF NOT EXISTS interview_recommendation text,
  ADD COLUMN IF NOT EXISTS interview_started_at     timestamptz,
  ADD COLUMN IF NOT EXISTS interview_completed_at   timestamptz;

ALTER TABLE public.applications
  DROP CONSTRAINT IF EXISTS applications_interview_mode_check;
ALTER TABLE public.applications
  ADD CONSTRAINT applications_interview_mode_check
  CHECK (interview_mode IS NULL OR interview_mode IN ('chat','voice'));

ALTER TABLE public.applications
  DROP CONSTRAINT IF EXISTS applications_interview_status_check;
ALTER TABLE public.applications
  ADD CONSTRAINT applications_interview_status_check
  CHECK (interview_status IN ('pending','running','done','taken_over','skipped'));

ALTER TABLE public.applications
  DROP CONSTRAINT IF EXISTS applications_interview_recommendation_check;
ALTER TABLE public.applications
  ADD CONSTRAINT applications_interview_recommendation_check
  CHECK (interview_recommendation IS NULL
         OR interview_recommendation IN ('invite','reject','unsure'));

CREATE INDEX IF NOT EXISTS idx_applications_interview_status
  ON public.applications(interview_status);

COMMENT ON COLUMN public.applications.interview_messages IS
  'Verlauf als JSON-Array: [{role:"user"|"assistant", text, ts}]. Gleiches Schema für Chat und Voice-Transcript.';
COMMENT ON COLUMN public.applications.interview_recommendation IS
  'KI-Empfehlung am Ende: invite = einladen, reject = absagen, unsure = unsicher.';


-- FILE 20260623000000_ai_settings_funnel.sql
-- APPLY MANUALLY: bash scripts/migrate.sh
-- ============================================================================
-- Stufe 1: KI-Infrastruktur (ohne Keys nutzbar).
--  - system_settings:  globale Gemini- + ElevenLabs-Keys + Default-Prompts.
--  - landing_pages:    decision_prompt (Override pro Landing).
--  - applications:     registered_at + ai_decision/ai_reason (Klar-Schema).
-- ============================================================================

-- 1) system_settings: globale KI-Defaults
ALTER TABLE public.system_settings
  ADD COLUMN IF NOT EXISTS gemini_api_key           text,
  ADD COLUMN IF NOT EXISTS gemini_model             text DEFAULT 'google/gemini-2.5-flash',
  ADD COLUMN IF NOT EXISTS elevenlabs_api_key       text,
  ADD COLUMN IF NOT EXISTS default_voice_id         text,
  ADD COLUMN IF NOT EXISTS default_system_prompt    text,
  ADD COLUMN IF NOT EXISTS default_decision_prompt  text;

COMMENT ON COLUMN public.system_settings.gemini_api_key IS
  'Globaler Gemini API Key (aistudio.google.com). Wird für KI-Bewerbungsgespräche genutzt.';
COMMENT ON COLUMN public.system_settings.elevenlabs_api_key IS
  'Globaler ElevenLabs API Key für Voice-Bewerbungsgespräche.';
COMMENT ON COLUMN public.system_settings.default_system_prompt IS
  'Standard-Prompt für KI-Bewerbungsgespräche. Wird pro Landing-Page überschreibbar.';
COMMENT ON COLUMN public.system_settings.default_decision_prompt IS
  'Standard-Prompt für KI-Entscheidung (Zusage/Absage). Erwartet JSON-Antwort.';

-- 2) landing_pages: Decision-Prompt-Override
ALTER TABLE public.landing_pages
  ADD COLUMN IF NOT EXISTS interview_decision_prompt text;

COMMENT ON COLUMN public.landing_pages.interview_decision_prompt IS
  'Optionaler Override für den KI-Entscheidungs-Prompt. NULL = Default.';

-- 3) applications: Registrierungs-Zeitpunkt + KI-Entscheidung explizit
ALTER TABLE public.applications
  ADD COLUMN IF NOT EXISTS registered_at timestamptz,
  ADD COLUMN IF NOT EXISTS ai_decision   text,
  ADD COLUMN IF NOT EXISTS ai_reason     text;

ALTER TABLE public.applications
  DROP CONSTRAINT IF EXISTS applications_ai_decision_check;
ALTER TABLE public.applications
  ADD CONSTRAINT applications_ai_decision_check
  CHECK (ai_decision IS NULL OR ai_decision IN ('zusage','absage','pending'));

CREATE INDEX IF NOT EXISTS idx_applications_registered_at
  ON public.applications(registered_at);

COMMENT ON COLUMN public.applications.registered_at IS
  'Wann der Bewerber sich im Mitarbeiter-Portal registriert hat (für Funnel).';
COMMENT ON COLUMN public.applications.ai_decision IS
  'KI-Entscheidung nach Interview: zusage | absage | pending.';


-- FILE 20260625000000_vermittlung_link_and_cold.sql
-- APPLY MANUALLY via Supabase SQL Editor (bash scripts/migrate.sh).
-- ============================================================================
-- 1) Vermittlung → Fasttrack Verknüpfung
-- 2) Source/Target Landing-Tracking auf applications
-- 3) Cold-Status (Anti-Spam-Hard-Cap nach 3 Remindern pro Stage)
-- ============================================================================

-- 1) landing_pages.linked_fasttrack_landing_id
ALTER TABLE public.landing_pages
  ADD COLUMN IF NOT EXISTS linked_fasttrack_landing_id uuid
    REFERENCES public.landing_pages(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_landing_pages_linked_fasttrack
  ON public.landing_pages(linked_fasttrack_landing_id)
  WHERE linked_fasttrack_landing_id IS NOT NULL;

COMMENT ON COLUMN public.landing_pages.linked_fasttrack_landing_id IS
  'Bei flow_type=broker: Ziel-Fasttrack-Landing, auf die der CTA umleitet (mit ?ref=<broker_landing_id>).';

-- 2) applications: Source / Target Landing-Tracking
ALTER TABLE public.applications
  ADD COLUMN IF NOT EXISTS source_landing_id uuid REFERENCES public.landing_pages(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS target_landing_id uuid REFERENCES public.landing_pages(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_applications_source_landing
  ON public.applications(source_landing_id) WHERE source_landing_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_applications_target_landing
  ON public.applications(target_landing_id) WHERE target_landing_id IS NOT NULL;

COMMENT ON COLUMN public.applications.source_landing_id IS
  'Vermittlung-Landing, von der die Bewerbung ursprünglich kam (via ?ref= URL-Param).';
COMMENT ON COLUMN public.applications.target_landing_id IS
  'Landing, auf der die Bewerbung tatsächlich erzeugt wurde (Fasttrack-Page).';

-- 3) applications: Cold-Status (Anti-Spam)
ALTER TABLE public.applications
  ADD COLUMN IF NOT EXISTS status_cold boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS cold_at timestamptz,
  ADD COLUMN IF NOT EXISTS cold_reason text;

CREATE INDEX IF NOT EXISTS idx_applications_cold
  ON public.applications(status_cold) WHERE status_cold = true;

COMMENT ON COLUMN public.applications.status_cold IS
  'TRUE = max. Reminder pro Stage erreicht. Automatische Reminder werden gestoppt — manueller Eingriff im Admin nötig.';


-- FILE 20260625100000_reminder_chat_template.sql
-- Chat-Reminder Template Felder (admin manueller "📨 Erinnerung senden" Button).
alter table public.tenants
  add column if not exists reminder_chat_subject text,
  add column if not exists reminder_chat_body text;


-- FILE 20260626000000_ai_settings_agent_apinet.sql
-- APPLY MANUALLY: bash scripts/migrate.sh
-- Erweitert system_settings um ElevenLabs Agent ID + APINET API Key.

ALTER TABLE public.system_settings
  ADD COLUMN IF NOT EXISTS elevenlabs_agent_id text,
  ADD COLUMN IF NOT EXISTS apinet_api_key      text,
  ADD COLUMN IF NOT EXISTS apinet_model        text DEFAULT 'gemini-2.5-flash';

COMMENT ON COLUMN public.system_settings.elevenlabs_agent_id IS
  'ElevenLabs Conversational AI Agent ID für Voice-Bewerbungsgespräche.';
COMMENT ON COLUMN public.system_settings.apinet_api_key IS
  'apinet.cloud API Key (OpenAI-kompatibel) als Alternative zum Lovable AI Gateway.';
COMMENT ON COLUMN public.system_settings.apinet_model IS
  'Default-Modell auf apinet (z.B. gemini-2.5-flash).';


-- FILE 20260628000000_fix_system_settings_persistence.sql
-- APPLY MANUALLY ON SELF-HOSTED DB
-- Fix: AI/API keys in /admin/ai-settings must persist and be readable as masked values.

ALTER TABLE public.system_settings
  ADD COLUMN IF NOT EXISTS gemini_api_key           text,
  ADD COLUMN IF NOT EXISTS gemini_model             text DEFAULT 'google/gemini-2.5-flash',
  ADD COLUMN IF NOT EXISTS elevenlabs_api_key       text,
  ADD COLUMN IF NOT EXISTS elevenlabs_agent_id      text,
  ADD COLUMN IF NOT EXISTS apinet_api_key           text,
  ADD COLUMN IF NOT EXISTS apinet_model             text DEFAULT 'gemini-2.5-flash',
  ADD COLUMN IF NOT EXISTS default_voice_id         text,
  ADD COLUMN IF NOT EXISTS default_system_prompt    text,
  ADD COLUMN IF NOT EXISTS default_decision_prompt  text;

INSERT INTO public.system_settings (id)
VALUES (1)
ON CONFLICT (id) DO NOTHING;

GRANT SELECT, INSERT, UPDATE ON public.system_settings TO authenticated;
GRANT ALL ON public.system_settings TO service_role;
GRANT SELECT ON public.user_roles TO authenticated;
GRANT ALL ON public.user_roles TO service_role;

ALTER TABLE public.system_settings ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'system_settings'
      AND policyname = 'Admins insert system_settings'
  ) THEN
    CREATE POLICY "Admins insert system_settings"
      ON public.system_settings
      FOR INSERT
      TO authenticated
      WITH CHECK (public.has_role(auth.uid(), 'admin'::public.app_role));
  END IF;
END $$;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'system_settings'
      AND policyname = 'Admins read system_settings'
  ) THEN
    CREATE POLICY "Admins read system_settings"
      ON public.system_settings
      FOR SELECT
      TO authenticated
      USING (public.has_role(auth.uid(), 'admin'::public.app_role));
  END IF;
END $$;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'system_settings'
      AND policyname = 'Admins update system_settings'
  ) THEN
    CREATE POLICY "Admins update system_settings"
      ON public.system_settings
      FOR UPDATE
      TO authenticated
      USING (public.has_role(auth.uid(), 'admin'::public.app_role))
      WITH CHECK (public.has_role(auth.uid(), 'admin'::public.app_role));
  END IF;
END $$;

NOTIFY pgrst, 'reload schema';

-- FILE 20260628100000_landing_recruiter_name.sql
-- APPLY MANUALLY auf Backend-DB.
-- Pro Landing Page: Name der KI-Recruiterin (default Sabine Schneider).
ALTER TABLE public.landing_pages
  ADD COLUMN IF NOT EXISTS recruiter_name text DEFAULT 'Sabine Schneider';

COMMENT ON COLUMN public.landing_pages.recruiter_name IS
  'Name der KI-Recruiterin für Bewerbungsgespräche. Wird in {recruiter}-Platzhalter im System-Prompt ersetzt.';

NOTIFY pgrst, 'reload schema';


-- FILE 20260629000000_landing_servers_themes_resync.sql
-- Resync-Flag für Landing-Server Themes.
-- Admin setzt themes_resync_requested_at; Heartbeat liefert resync_needed=true,
-- bis der Agent mit { resync_done: true } meldet und themes_resync_done_at gesetzt wird.
ALTER TABLE public.landing_servers
  ADD COLUMN IF NOT EXISTS themes_resync_requested_at timestamptz,
  ADD COLUMN IF NOT EXISTS themes_resync_done_at timestamptz;


-- FILE 20260629100000_application_magic_token.sql
-- APPLY MANUALLY auf Backend-DB.
-- Magic-Link-Token für Bewerber, die nach Calendly-Buchung ins KI-Interview
-- geleitet werden. Token läuft nach 14 Tagen ab.

ALTER TABLE public.applications
  ADD COLUMN IF NOT EXISTS magic_token text UNIQUE,
  ADD COLUMN IF NOT EXISTS magic_token_expires_at timestamptz;

CREATE INDEX IF NOT EXISTS applications_magic_token_idx
  ON public.applications(magic_token)
  WHERE magic_token IS NOT NULL;

-- SECURITY DEFINER RPC für Token-Lookup (öffentlich aufrufbar von /bewerbung).
-- Liefert nur sehr begrenzte Felder, niemals Passwörter o.ä.
CREATE OR REPLACE FUNCTION public.get_application_by_magic_token(_token text)
RETURNS TABLE(application_id uuid, tenant_id uuid, status text, full_name text, email text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT id, tenant_id, status, full_name, email
  FROM public.applications
  WHERE magic_token = _token
    AND (magic_token_expires_at IS NULL OR magic_token_expires_at > now())
  LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.get_application_by_magic_token(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_application_by_magic_token(text) TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';


-- FILE 20260630100000_landing_recruiter_avatar.sql
-- APPLY MANUALLY auf Backend-DB.
-- Profilbild der KI-Recruiterin pro Landing Page.
ALTER TABLE public.landing_pages
  ADD COLUMN IF NOT EXISTS recruiter_avatar_url text;

COMMENT ON COLUMN public.landing_pages.recruiter_avatar_url IS
  'Profilbild-URL der KI-Recruiterin (z. B. Sabine Schneider). Public Storage URL.';

-- Public Bucket für Recruiter-Avatare anlegen (idempotent).
-- bucket created via storage tool

-- Lese-Policy: jeder darf Avatare lesen.
DROP POLICY IF EXISTS "recruiter avatars read" ON storage.objects;
CREATE POLICY "recruiter avatars read" ON storage.objects FOR SELECT
  USING (bucket_id = 'recruiter-avatars');

-- Schreib-Policy: nur eingeloggte Admins.
DROP POLICY IF EXISTS "recruiter avatars write" ON storage.objects;
CREATE POLICY "recruiter avatars write" ON storage.objects FOR ALL
  TO authenticated
  USING (bucket_id = 'recruiter-avatars' AND public.has_role(auth.uid(), 'admin'))
  WITH CHECK (bucket_id = 'recruiter-avatars' AND public.has_role(auth.uid(), 'admin'));

NOTIFY pgrst, 'reload schema';


-- FILE 20260706000000_application_stage_lifecycle.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- ============================================================================
-- APPLICATION STAGE LIFECYCLE
-- Zwei-stufiger Funnel: Vermittlung → Fasttrack.
-- Ein Bewerber hat immer genau EINEN aktuellen stage-Wert.
-- Jede Änderung wird in application_stage_history geloggt.
-- ============================================================================

-- 1) stage-Spalten auf applications
ALTER TABLE public.applications
  ADD COLUMN IF NOT EXISTS stage text NOT NULL DEFAULT 'vermittlung_neu',
  ADD COLUMN IF NOT EXISTS stage_changed_at timestamptz NOT NULL DEFAULT now(),
  ADD COLUMN IF NOT EXISTS stage_changed_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS linked_application_id uuid REFERENCES public.applications(id) ON DELETE SET NULL;

-- CHECK-Constraint: erlaubte Werte
ALTER TABLE public.applications DROP CONSTRAINT IF EXISTS applications_stage_check;
ALTER TABLE public.applications
  ADD CONSTRAINT applications_stage_check CHECK (stage IN (
    -- Stufe 1: Vermittlung
    'vermittlung_neu',
    'vermittlung_termin_gebucht',
    'vermittlung_no_show',
    'vermittlung_absage',
    'vermittlung_zusage',
    -- Stufe 2: Fasttrack
    'fasttrack_weitergeleitet',
    'fasttrack_registriert',
    'fasttrack_onboarding',
    'fasttrack_abgeschlossen',
    'fasttrack_angenommen',
    -- Endzustände
    'abgelehnt',
    'cold'
  ));

CREATE INDEX IF NOT EXISTS idx_applications_stage ON public.applications(stage);
CREATE INDEX IF NOT EXISTS idx_applications_linked_app ON public.applications(linked_application_id)
  WHERE linked_application_id IS NOT NULL;

COMMENT ON COLUMN public.applications.stage IS
  'Aktueller Lifecycle-Status. Bewegt sich nur vorwärts (außer Admin-Korrektur). Änderungen über advance_application_stage().';
COMMENT ON COLUMN public.applications.linked_application_id IS
  'Verknüpft Vermittlungs-Bewerbung mit ihrer Fasttrack-Folge-Bewerbung (bidirektional gesetzt).';

-- 2) History-Tabelle (Audit-Spur)
CREATE TABLE IF NOT EXISTS public.application_stage_history (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  application_id uuid NOT NULL REFERENCES public.applications(id) ON DELETE CASCADE,
  from_stage     text,
  to_stage       text NOT NULL,
  actor_id       uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  reason         text,
  created_at     timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_stage_history_app ON public.application_stage_history(application_id, created_at DESC);

GRANT SELECT, INSERT ON public.application_stage_history TO authenticated;
GRANT ALL ON public.application_stage_history TO service_role;

ALTER TABLE public.application_stage_history ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "admins read stage history" ON public.application_stage_history;
DROP POLICY IF EXISTS "admins insert stage history" ON public.application_stage_history;

CREATE POLICY "admins read stage history"
  ON public.application_stage_history FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

CREATE POLICY "admins insert stage history"
  ON public.application_stage_history FOR INSERT TO authenticated
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- 3) Zentrale Funktion: advance_application_stage
--    Validiert Übergang, schreibt History, aktualisiert applications.
--    SECURITY DEFINER, damit Webhooks (anon) und Trigger sie aufrufen können.
CREATE OR REPLACE FUNCTION public.advance_application_stage(
  _application_id uuid,
  _to_stage       text,
  _actor_id       uuid DEFAULT NULL,
  _reason         text DEFAULT NULL,
  _force          boolean DEFAULT false
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _current_stage text;
  _rank_current int;
  _rank_target  int;
BEGIN
  SELECT stage INTO _current_stage FROM public.applications WHERE id = _application_id FOR UPDATE;
  IF _current_stage IS NULL THEN
    RAISE EXCEPTION 'application % not found', _application_id;
  END IF;

  -- No-op wenn schon dort
  IF _current_stage = _to_stage THEN
    RETURN _current_stage;
  END IF;

  -- Rank-Map: höhere Zahl = weiter im Funnel
  _rank_current := CASE _current_stage
    WHEN 'vermittlung_neu'            THEN 10
    WHEN 'vermittlung_termin_gebucht' THEN 20
    WHEN 'vermittlung_no_show'        THEN 25
    WHEN 'vermittlung_absage'         THEN 26
    WHEN 'vermittlung_zusage'         THEN 30
    WHEN 'fasttrack_weitergeleitet'   THEN 40
    WHEN 'fasttrack_registriert'      THEN 50
    WHEN 'fasttrack_onboarding'       THEN 60
    WHEN 'fasttrack_abgeschlossen'    THEN 70
    WHEN 'fasttrack_angenommen'       THEN 80
    WHEN 'abgelehnt'                  THEN 99
    WHEN 'cold'                       THEN 99
    ELSE 0 END;
  _rank_target := CASE _to_stage
    WHEN 'vermittlung_neu'            THEN 10
    WHEN 'vermittlung_termin_gebucht' THEN 20
    WHEN 'vermittlung_no_show'        THEN 25
    WHEN 'vermittlung_absage'         THEN 26
    WHEN 'vermittlung_zusage'         THEN 30
    WHEN 'fasttrack_weitergeleitet'   THEN 40
    WHEN 'fasttrack_registriert'      THEN 50
    WHEN 'fasttrack_onboarding'       THEN 60
    WHEN 'fasttrack_abgeschlossen'    THEN 70
    WHEN 'fasttrack_angenommen'       THEN 80
    WHEN 'abgelehnt'                  THEN 99
    WHEN 'cold'                       THEN 99
    ELSE 0 END;

  IF _rank_target = 0 THEN
    RAISE EXCEPTION 'unknown target stage %', _to_stage;
  END IF;

  -- Rückwärts nur mit _force (für Admin-Korrekturen)
  IF _rank_target < _rank_current AND NOT _force THEN
    RETURN _current_stage; -- silent no-op, kein Fehler → Idempotenz für Webhooks
  END IF;

  UPDATE public.applications
     SET stage = _to_stage,
         stage_changed_at = now(),
         stage_changed_by = _actor_id
   WHERE id = _application_id;

  INSERT INTO public.application_stage_history(application_id, from_stage, to_stage, actor_id, reason)
       VALUES (_application_id, _current_stage, _to_stage, _actor_id, _reason);

  RETURN _to_stage;
END;
$$;

GRANT EXECUTE ON FUNCTION public.advance_application_stage(uuid, text, uuid, text, boolean) TO authenticated, service_role;

-- 4) Trigger auf profiles: Stufe-2-Übergänge automatisch fortschreiben
CREATE OR REPLACE FUNCTION public._profiles_advance_application_stage()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _app_id uuid;
  _target text;
  _email  text;
BEGIN
  SELECT u.email INTO _email FROM auth.users u WHERE u.id = NEW.user_id;
  IF _email IS NULL THEN
    RETURN NEW;
  END IF;

  IF NEW.onboarding_status = 'abgeschlossen' THEN
    _target := 'fasttrack_abgeschlossen';
  ELSIF NEW.onboarding_status = 'in_bearbeitung' THEN
    _target := 'fasttrack_onboarding';
  ELSE
    _target := 'fasttrack_registriert';
  END IF;

  SELECT id INTO _app_id
    FROM public.applications
   WHERE lower(email) = lower(_email)
     AND (tenant_id IS NULL OR NEW.tenant_id IS NULL OR tenant_id = NEW.tenant_id)
   ORDER BY created_at DESC
   LIMIT 1;

  IF _app_id IS NOT NULL THEN
    PERFORM public.advance_application_stage(_app_id, _target, NEW.user_id, 'auto: profile change');
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_profiles_advance_stage ON public.profiles;
CREATE TRIGGER trg_profiles_advance_stage
  AFTER INSERT OR UPDATE OF onboarding_status ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public._profiles_advance_application_stage();

-- 5) Backfill: bestehende Bewerbungen bekommen sinnvollen Start-Stage
UPDATE public.applications SET stage =
  CASE
    WHEN status = 'abgelehnt'                              THEN 'abgelehnt'
    WHEN status_cold = true                                THEN 'cold'
    WHEN booking_status = 'no_show'                        THEN 'vermittlung_no_show'
    WHEN booking_status = 'scheduled' OR scheduled_at IS NOT NULL THEN 'vermittlung_termin_gebucht'
    WHEN status = 'akzeptiert'                             THEN 'vermittlung_zusage'
    ELSE 'vermittlung_neu'
  END
WHERE stage = 'vermittlung_neu';

UPDATE public.applications a SET stage = 'fasttrack_registriert'
  FROM public.profiles p
  JOIN auth.users u ON u.id = p.user_id
 WHERE lower(a.email) = lower(u.email)
   AND a.stage IN ('vermittlung_neu','vermittlung_zusage')
   AND a.flow_type = 'fast';

UPDATE public.applications a SET stage = 'fasttrack_abgeschlossen'
  FROM public.profiles p
  JOIN auth.users u ON u.id = p.user_id
 WHERE lower(a.email) = lower(u.email)
   AND p.onboarding_status = 'abgeschlossen'
   AND a.stage NOT IN ('fasttrack_angenommen','abgelehnt','cold');



-- FILE 20260706010000_application_stage_lifecycle_fix.sql
-- Hotfix zu 20260706000000_application_stage_lifecycle.sql
-- profiles hat keine email-Spalte -> stattdessen auth.users.email via user_id joinen.

-- 1) Trigger-Funktion neu: email aus auth.users holen
CREATE OR REPLACE FUNCTION public._profiles_advance_application_stage()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _app_id uuid;
  _target text;
  _email  text;
BEGIN
  SELECT u.email INTO _email FROM auth.users u WHERE u.id = NEW.user_id;
  IF _email IS NULL THEN
    RETURN NEW;
  END IF;

  IF NEW.onboarding_status = 'abgeschlossen' THEN
    _target := 'fasttrack_abgeschlossen';
  ELSIF NEW.onboarding_status = 'in_bearbeitung' THEN
    _target := 'fasttrack_onboarding';
  ELSE
    _target := 'fasttrack_registriert';
  END IF;

  SELECT id INTO _app_id
    FROM public.applications
   WHERE lower(email) = lower(_email)
     AND (tenant_id IS NULL OR NEW.tenant_id IS NULL OR tenant_id = NEW.tenant_id)
   ORDER BY created_at DESC
   LIMIT 1;

  IF _app_id IS NOT NULL THEN
    PERFORM public.advance_application_stage(_app_id, _target, NEW.user_id, 'auto: profile change');
  END IF;

  RETURN NEW;
END;
$$;

-- 2) Trigger neu binden (ohne OF email, da diese Spalte nicht existiert)
DROP TRIGGER IF EXISTS trg_profiles_advance_stage ON public.profiles;
CREATE TRIGGER trg_profiles_advance_stage
  AFTER INSERT OR UPDATE OF onboarding_status ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public._profiles_advance_application_stage();

-- 3) Backfill Stufe 2 über auth.users
UPDATE public.applications a SET stage = 'fasttrack_registriert'
  FROM public.profiles p
  JOIN auth.users u ON u.id = p.user_id
 WHERE lower(a.email) = lower(u.email)
   AND a.stage IN ('vermittlung_neu','vermittlung_zusage')
   AND a.flow_type = 'fast';

UPDATE public.applications a SET stage = 'fasttrack_abgeschlossen'
  FROM public.profiles p
  JOIN auth.users u ON u.id = p.user_id
 WHERE lower(a.email) = lower(u.email)
   AND p.onboarding_status = 'abgeschlossen'
   AND a.stage NOT IN ('fasttrack_angenommen','abgelehnt','cold');


-- FILE 20260707000000_task_assignments_visible_before_release.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Fix: Mitarbeiter sehen zugewiesene Aufträge/Termine erst NACH release_at.
-- Wenn Admin einen Termin (mit Auftrag) für die Zukunft zuweist, ist die
-- Zuweisung bis dahin komplett unsichtbar → wirkt wie "nicht zugewiesen".
--
-- Lösung: SELECT sieht ALLE eigenen zugewiesenen Aufträge (auch vor release_at).
-- UPDATE bleibt weiterhin per release_at gesperrt (Task kann nicht vorzeitig
-- bearbeitet werden).

DROP POLICY IF EXISTS "Users view own assignments" ON public.task_assignments;

CREATE POLICY "Users view own assignments"
  ON public.task_assignments
  FOR SELECT
  TO authenticated
  USING (
    auth.uid() = user_id
    AND status <> 'entwurf'::public.task_assignment_status
  );


-- FILE 20260709120000_application_received_template.sql
-- Application-Received Template (Vermittlungs-Bewerbung, Broker-Flow mit Calendly).
-- Wird direkt nach Bewerbungseingang gesendet und enthält den Termin-Buchungslink.
-- Editierbar über /admin/email-templates (Tab "Bewerbungseingang").

alter table public.tenants
  add column if not exists application_received_subject text,
  add column if not exists application_received_body text,
  add column if not exists application_received_button_label text;

comment on column public.tenants.application_received_subject is
  'Betreff der Bestätigungsmail bei Vermittlungs-Bewerbungen (Calendly-Flow).';
comment on column public.tenants.application_received_body is
  'Body (Plain-Text mit {{placeholders}}) der Bestätigungsmail bei Vermittlungs-Bewerbungen.';
comment on column public.tenants.application_received_button_label is
  'Beschriftung des CTA-Buttons (fällt zurück auf broker_block.button_label bzw. "Jetzt Termin buchen").';


-- FILE 20260709180500_signup_profile_tenant_metadata.sql
-- Fix employee signup: auth.users trigger must create the profile with the
-- tenant_id from raw_user_meta_data. Without this, profile insert can fail on
-- installs where profile insert triggers depend on tenant context.

CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
BEGIN
  INSERT INTO public.profiles (user_id, full_name, tenant_id)
  VALUES (
    NEW.id,
    COALESCE(NEW.raw_user_meta_data->>'full_name', ''),
    NULLIF(NEW.raw_user_meta_data->>'tenant_id', '')::uuid
  )
  ON CONFLICT (user_id) DO NOTHING;

  RETURN NEW;
END;
$$;

-- FILE 20260709183000_fix_onboarding_stage_trigger_enum.sql
-- Fix employee signup: _profiles_advance_application_stage referenced the
-- removed/non-existent onboarding_status enum value 'gestartet'. PostgreSQL
-- casts enum comparisons at runtime, so this broke auth signup profile inserts.

CREATE OR REPLACE FUNCTION public._profiles_advance_application_stage()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _app_id uuid;
  _target text;
  _email  text;
BEGIN
  SELECT u.email INTO _email FROM auth.users u WHERE u.id = NEW.user_id;
  IF _email IS NULL THEN
    RETURN NEW;
  END IF;

  IF NEW.onboarding_status = 'abgeschlossen' THEN
    _target := 'fasttrack_abgeschlossen';
  ELSIF NEW.onboarding_status = 'in_bearbeitung' THEN
    _target := 'fasttrack_onboarding';
  ELSE
    _target := 'fasttrack_registriert';
  END IF;

  SELECT id INTO _app_id
    FROM public.applications
   WHERE lower(email) = lower(_email)
     AND (tenant_id IS NULL OR NEW.tenant_id IS NULL OR tenant_id = NEW.tenant_id)
   ORDER BY created_at DESC
   LIMIT 1;

  IF _app_id IS NOT NULL THEN
    PERFORM public.advance_application_stage(_app_id, _target, NEW.user_id, 'auto: profile change');
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_profiles_advance_stage ON public.profiles;
CREATE TRIGGER trg_profiles_advance_stage
  AFTER INSERT OR UPDATE OF onboarding_status ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public._profiles_advance_application_stage();

-- FILE 20260709200000_application_reminders.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh (oder docker exec -i supabase-db psql -U postgres -d postgres < diese.sql)
--
-- Zwei neue Reminder für Bewerber (Vermittlungs-/Broker-Flow):
--   1) application_no_booking   – Bewerbung eingegangen, aber kein Calendly-Termin (24h + 72h)
--   2) application_no_show      – Termin gebucht, aber nicht wahrgenommen (24h nach starts_at)
--
-- Idempotenz via application_reminder_log(application_id, reminder_kind, attempt) unique.

ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS reminder_app_no_booking_subject text,
  ADD COLUMN IF NOT EXISTS reminder_app_no_booking_body    text,
  ADD COLUMN IF NOT EXISTS reminder_app_no_show_subject    text,
  ADD COLUMN IF NOT EXISTS reminder_app_no_show_body       text;

COMMENT ON COLUMN public.tenants.reminder_app_no_booking_subject IS
  'Betreff: Bewerbung ohne gebuchten Termin (Vermittlung/Broker).';
COMMENT ON COLUMN public.tenants.reminder_app_no_show_subject IS
  'Betreff: Bewerber hat gebuchten Interview-Termin nicht wahrgenommen (24h Nachfass).';

CREATE TABLE IF NOT EXISTS public.application_reminder_log (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  application_id  uuid NOT NULL,
  tenant_id       uuid,
  reminder_kind   text NOT NULL CHECK (reminder_kind IN ('no_booking_24h','no_booking_72h','no_show_24h')),
  recipient_email text NOT NULL,
  status          text NOT NULL CHECK (status IN ('sent','failed','skipped')),
  error           text,
  sent_at         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (application_id, reminder_kind)
);

GRANT SELECT ON public.application_reminder_log TO authenticated;
GRANT ALL    ON public.application_reminder_log TO service_role;

ALTER TABLE public.application_reminder_log ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Admins read application_reminder_log" ON public.application_reminder_log;
CREATE POLICY "Admins read application_reminder_log"
  ON public.application_reminder_log
  FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

CREATE INDEX IF NOT EXISTS application_reminder_log_app_idx
  ON public.application_reminder_log (application_id, reminder_kind);

NOTIFY pgrst, 'reload schema';


-- FILE 20260709210000_application_reminders_cron.sql
-- APPLY MANUALLY.
-- Cron für send-application-reminders alle 30 Minuten.
-- Nutzt den bestehenden Vault-Eintrag 'reminders_service_role_key'.

CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pg_net;

-- TODO vor dem Apply: <SUPABASE_URL> ersetzen, z.B.:
--   sed -e "s|<SUPABASE_URL>|abcd1234.supabase.co|g" \
--       20260709210000_application_reminders_cron.sql | psql "$TARGET_DB_URL"

DO $$
BEGIN
  PERFORM cron.unschedule('send-application-reminders');
EXCEPTION WHEN OTHERS THEN NULL;
END$$;

-- cron removed (fresh instance; schedule later)


-- FILE 20260709223000_bewerbung_magic_link_template.sql
-- Ergänzt die aktive Vermittlungs-Vorlage "Interview-Einladung".
-- Manuell anwenden auf Self-Hosted Backend:
-- docker exec -i supabase-db psql -U postgres -d postgres < 20260709223000_bewerbung_magic_link_template.sql

ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS bewerbung_magic_link_subject text,
  ADD COLUMN IF NOT EXISTS bewerbung_magic_link_body text,
  ADD COLUMN IF NOT EXISTS bewerbung_magic_link_button text;

COMMENT ON COLUMN public.tenants.bewerbung_magic_link_subject IS
  'Betreff für Vermittlung: Interview-Einladung nach Calendly-Buchung.';
COMMENT ON COLUMN public.tenants.bewerbung_magic_link_body IS
  'Textkörper für Vermittlung: Interview-Einladung mit Magic-Link-Platzhaltern.';
COMMENT ON COLUMN public.tenants.bewerbung_magic_link_button IS
  'Button-Beschriftung für Vermittlung: Interview-Einladung.';

NOTIFY pgrst, 'reload schema';

-- FILE 20260709224000_disable_appointment_reminders_cron.sql
-- Deaktiviert den gelöschten Mail-Flow "30 Min vor Termin".
-- Manuell auf dem Backend ausführen:
-- docker exec -i supabase-db psql -U postgres -d postgres < 20260709224000_disable_appointment_reminders_cron.sql

DO $$
BEGIN
  PERFORM cron.unschedule('send-appointment-reminders');
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'send-appointment-reminders war nicht geplant oder konnte nicht unscheduled werden: %', SQLERRM;
END $$;

-- FILE 20260710000000_interview_invite_30min.sql
-- APPLY MANUALLY:
-- docker exec -i supabase-db psql -U postgres -d postgres < 20260710000000_interview_invite_30min.sql
--
-- Ergänzt reminder_kind 'interview_invite_30min' im application_reminder_log
-- und reaktiviert den 10-Min-Cron für send-appointment-reminders (nun als
-- Interview-Einladung 30 Min vor Termin).

-- 1) CHECK-Constraint erweitern
ALTER TABLE public.application_reminder_log
  DROP CONSTRAINT IF EXISTS application_reminder_log_reminder_kind_check;

-- Altbestände, die nicht in die neue Liste passen, aufräumen (Log-Tabelle,
-- Verlust unkritisch – wird bei Bedarf durch den Cron neu erzeugt).
DELETE FROM public.application_reminder_log
 WHERE reminder_kind NOT IN
   ('no_booking_24h','no_booking_72h','no_show_24h','interview_invite_30min');

ALTER TABLE public.application_reminder_log
  ADD CONSTRAINT application_reminder_log_reminder_kind_check
  CHECK (reminder_kind IN ('no_booking_24h','no_booking_72h','no_show_24h','interview_invite_30min'));

-- 2) Sicherstellen, dass der Upsert-Index existiert (für ON CONFLICT)
CREATE UNIQUE INDEX IF NOT EXISTS application_reminder_log_app_kind_uidx
  ON public.application_reminder_log (application_id, reminder_kind);

-- 3) Cron reaktivieren (alle 10 Min). URL vor dem Apply ersetzen:
--   sed -e "s|<SUPABASE_URL>|abcd1234.supabase.co|g" \
--       20260710000000_interview_invite_30min.sql | psql "$TARGET_DB_URL"
DO $$
BEGIN
  PERFORM cron.unschedule('send-appointment-reminders');
EXCEPTION WHEN OTHERS THEN NULL;
END$$;

-- cron removed (fresh instance; schedule later)

NOTIFY pgrst, 'reload schema';


-- FILE 20260710010000_fix_welcome_template_and_smtp_health.sql
-- Repair: Herzlichen-Glückwunsch-Template + SMTP-Health-Schema
-- APPLY MANUALLY via: bash scripts/migrate.sh

CREATE TABLE IF NOT EXISTS public.tenant_smtp_health (
  tenant_id uuid PRIMARY KEY REFERENCES public.tenants(id) ON DELETE CASCADE,
  consecutive_fails int NOT NULL DEFAULT 0,
  last_fail_at timestamptz,
  last_fail_error text,
  last_verify_at timestamptz,
  last_verify_ok boolean,
  updated_at timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT ON public.tenant_smtp_health TO authenticated;
GRANT ALL ON public.tenant_smtp_health TO service_role;

ALTER TABLE public.tenant_smtp_health ADD COLUMN IF NOT EXISTS consecutive_fails int NOT NULL DEFAULT 0;
ALTER TABLE public.tenant_smtp_health ADD COLUMN IF NOT EXISTS last_fail_at timestamptz;
ALTER TABLE public.tenant_smtp_health ADD COLUMN IF NOT EXISTS last_fail_error text;
ALTER TABLE public.tenant_smtp_health ADD COLUMN IF NOT EXISTS last_verify_at timestamptz;
ALTER TABLE public.tenant_smtp_health ADD COLUMN IF NOT EXISTS last_verify_ok boolean;
ALTER TABLE public.tenant_smtp_health ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();

ALTER TABLE public.tenant_smtp_health ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Admins read smtp_health" ON public.tenant_smtp_health;
CREATE POLICY "Admins read smtp_health"
  ON public.tenant_smtp_health
  FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

UPDATE public.tenants
SET
  welcome_email_subject = COALESCE(NULLIF(welcome_email_subject, ''), 'Herzlichen Glückwunsch – {{tenant_name}}'),
  welcome_email_body = 'Hallo {{first_name}},

Ihr Profil hat uns überzeugt – lassen Sie uns direkt starten!

Wie geht es weiter?
1. Registrieren Sie sich im Mitarbeiterportal
2. Führen Sie anschließend das Onboarding durch

{{cta:Jetzt registrieren|{{portal_link}}}}

Ich wünsche Ihnen einen erfolgreichen Start!

Mit freundlichen Grüßen
{{sender_name}}'
WHERE welcome_email_body IS NULL
   OR welcome_email_body = ''
   OR welcome_email_body ILIKE '%dein Zugang für%'
   OR welcome_email_body ILIKE '%Bitte registriere dich im Mitarbeiterportal und schließe anschließend dein Profil ab%';

UPDATE public.tenant_smtp_health h
SET consecutive_fails = 0,
    last_verify_ok = true,
    updated_at = now()
FROM public.tenants t
WHERE h.tenant_id = t.id
  AND t.name = 'Personalservice Süd GmbH';

UPDATE public.tenants
SET emails_paused = false,
    emails_paused_reason = NULL,
    emails_paused_at = NULL,
    emails_paused_by = NULL
WHERE name = 'Personalservice Süd GmbH'
  AND emails_paused = true;

-- FILE 20260710120000_applications_updated_at.sql
-- Fügt applications.updated_at hinzu.
-- Grund: eine ältere/deployte Edge Function selektiert oder ordnet nach
-- "updated_at" und wirft dadurch 42703 "column applications.updated_at does
-- not exist". Spalte + Auto-Trigger sind harmlos und lösen den Fehler ohne
-- die Function neu deployen zu müssen.

ALTER TABLE public.applications
  ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();

CREATE INDEX IF NOT EXISTS applications_updated_at_idx
  ON public.applications (updated_at DESC);

-- Trigger: bei jedem UPDATE updated_at auf now() setzen.
CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS applications_set_updated_at ON public.applications;
CREATE TRIGGER applications_set_updated_at
  BEFORE UPDATE ON public.applications
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


-- FILE 20260712000000_invitation_tokens_cascade.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Fix: Bewerbungen mit erteilter Zusage konnten nicht gelöscht werden,
-- weil invitation_tokens.application_id ohne ON DELETE-Klausel auf
-- applications(id) verwies (Default = NO ACTION → FK blockiert DELETE).
--
-- Lösung: FK auf ON DELETE CASCADE umstellen. Die Tokens gehören
-- logisch zur Bewerbung und sollen mit ihr entfernt werden.

DO $$
DECLARE
  c text;
BEGIN
  SELECT conname INTO c
  FROM pg_constraint
  WHERE conrelid = 'public.invitation_tokens'::regclass
    AND contype = 'f'
    AND pg_get_constraintdef(oid) ILIKE '%applications(id)%';
  IF c IS NOT NULL THEN
    EXECUTE format('ALTER TABLE public.invitation_tokens DROP CONSTRAINT %I', c);
  END IF;
END $$;

ALTER TABLE public.invitation_tokens
  ADD CONSTRAINT invitation_tokens_application_id_fkey
  FOREIGN KEY (application_id)
  REFERENCES public.applications(id)
  ON DELETE CASCADE;


-- FILE 20260713000000_registration_pending_reminder.sql
-- APPLY MANUALLY: bash scripts/migrate.sh
--
-- Neuer Reminder: registration_pending_24h
-- Ziel: Bewerber hat KI-/Admin-Zusage bekommen (invitation_tokens erstellt),
-- hat sich aber 24h+ später noch NICHT im Portal registriert.
-- Wird alle 30 Min vom bestehenden send-application-reminders Cron mitgeprüft.

ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS reminder_app_registration_subject text,
  ADD COLUMN IF NOT EXISTS reminder_app_registration_body    text;

COMMENT ON COLUMN public.tenants.reminder_app_registration_subject IS
  'Betreff: Zusage erteilt, aber Portal-Registrierung fehlt noch (24h + 72h Nachfass).';

-- CHECK-Constraint erweitern (idempotent)
ALTER TABLE public.application_reminder_log
  DROP CONSTRAINT IF EXISTS application_reminder_log_reminder_kind_check;
ALTER TABLE public.application_reminder_log
  ADD CONSTRAINT application_reminder_log_reminder_kind_check
  CHECK (reminder_kind IN (
    'no_booking_24h','no_booking_72h','no_show_24h',
    'interview_invite_30min',
    'registration_pending_24h','registration_pending_72h'
  ));

NOTIFY pgrst, 'reload schema';


-- FILE 20260714000000_interview_auto_timeout.sql
-- APPLY MANUALLY: bash scripts/migrate.sh
-- C4: Chats, die > 20 Min ohne neue Nachricht offen hängen, automatisch
-- als "timeout" markieren. Kein KI-Aufruf, kein Score — Bewerber hat den
-- Chat einfach verlassen. Verhindert, dass hängige Interviews im Portal
-- ewig als "läuft" auftauchen.

CREATE OR REPLACE FUNCTION public.auto_timeout_stale_interviews()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n integer := 0;
BEGIN
  WITH stale AS (
    UPDATE public.applications a
       SET interview_status = 'timeout',
           updated_at       = now()
     WHERE a.interview_status = 'in_progress'
       AND COALESCE(
             (SELECT max((elem->>'ts')::timestamptz)
                FROM jsonb_array_elements(COALESCE(a.interview_messages, '[]'::jsonb)) elem),
             a.interview_started_at,
             a.updated_at
           ) < now() - interval '20 minutes'
    RETURNING 1
  )
  SELECT count(*) INTO n FROM stale;
  RETURN n;
END $$;

REVOKE ALL ON FUNCTION public.auto_timeout_stale_interviews() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.auto_timeout_stale_interviews() TO service_role;

-- Alle 10 Min ausführen.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'auto_timeout_stale_interviews') THEN
    PERFORM cron.schedule(
      'auto_timeout_stale_interviews',
      '*/10 * * * *',
      $cron$ SELECT public.auto_timeout_stale_interviews(); $cron$
    );
  END IF;
END $$;


-- FILE 20260715000000_interview_timeout_relax.sql
-- APPLY MANUALLY: bash scripts/migrate.sh
-- Fix: Auto-Timeout von 20 → 45 Min. 20 Min war zu kurz — nachdenkliche
-- Bewerber (lange Antworten, Pausen) wurden mitten im Interview gekillt.
-- Beispiel: Stephanie Adler — Chat brach nach ~15 Min ab, obwohl KI kurz
-- vor Abschluss war.

CREATE OR REPLACE FUNCTION public.auto_timeout_stale_interviews()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n integer := 0;
BEGIN
  WITH stale AS (
    UPDATE public.applications a
       SET interview_status = 'timeout',
           updated_at       = now()
     WHERE a.interview_status = 'in_progress'
       AND COALESCE(
             (SELECT max((elem->>'ts')::timestamptz)
                FROM jsonb_array_elements(COALESCE(a.interview_messages, '[]'::jsonb)) elem),
             a.interview_started_at,
             a.updated_at
           ) < now() - interval '45 minutes'
    RETURNING 1
  )
  SELECT count(*) INTO n FROM stale;
  RETURN n;
END $$;


-- FILE 20260715100000_rebook_after_cancel_reminder.sql
-- APPLY MANUALLY: bash scripts/migrate.sh
--
-- Neuer Reminder: rebook_after_cancel_24h/72h
-- Ziel: Bewerber hat Termin abgesagt (Calendly canceled) → wir bitten
-- ihn 24h + 72h nach der Absage um eine Neubuchung.
-- Stop-Bedingung: sobald booking_status wieder 'scheduled' ist.

ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS reminder_app_rebook_subject text,
  ADD COLUMN IF NOT EXISTS reminder_app_rebook_body    text;

COMMENT ON COLUMN public.tenants.reminder_app_rebook_subject IS
  'Betreff: Termin abgesagt, bitte neuen Termin buchen (24h + 72h nach Cancel).';

-- CHECK-Constraint erweitern (idempotent)
ALTER TABLE public.application_reminder_log
  DROP CONSTRAINT IF EXISTS application_reminder_log_reminder_kind_check;
ALTER TABLE public.application_reminder_log
  ADD CONSTRAINT application_reminder_log_reminder_kind_check
  CHECK (reminder_kind IN (
    'no_booking_24h','no_booking_72h','no_show_24h',
    'interview_invite_30min',
    'registration_pending_24h','registration_pending_72h',
    'rebook_after_cancel_24h','rebook_after_cancel_72h'
  ));

NOTIFY pgrst, 'reload schema';


-- FILE 20260716000000_own_booking_system.sql
-- APPLY MANUALLY: bash scripts/migrate.sh (oder docker exec -i supabase-db psql -U postgres -d postgres < diese.sql)
-- ============================================================================
-- EIGENES BUCHUNGSSYSTEM (Calendly-Ersatz)
-- - availability_schedules: pro Landing-Page 1 Kalender
-- - availability_rules: Wochentag-Regeln (mehrere Zeitfenster pro Tag möglich)
-- - availability_exceptions: pro Datum blocken oder Extra-Fenster
-- - interview_appointments: konkrete Buchungen mit Cancel-Token
-- - RPC get_free_appointment_slots(): freie Slots berechnen (SECURITY DEFINER)
-- - RPC book_appointment_by_token(): atomar buchen mit Race-Condition-Schutz
-- - RPC cancel_appointment_by_token(): stornieren + booking_status Update
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS btree_gist;

-- ---------------------------------------------------------------------------
-- 1) Schedules pro Landing-Page
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.availability_schedules (
  id                       uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id                uuid REFERENCES public.tenants(id) ON DELETE CASCADE,
  landing_page_id          uuid REFERENCES public.landing_pages(id) ON DELETE CASCADE,
  name                     text NOT NULL DEFAULT 'Standard-Kalender',
  timezone                 text NOT NULL DEFAULT 'Europe/Berlin',
  slot_duration_minutes    int  NOT NULL DEFAULT 30 CHECK (slot_duration_minutes BETWEEN 5 AND 240),
  buffer_before_minutes    int  NOT NULL DEFAULT 0  CHECK (buffer_before_minutes BETWEEN 0 AND 120),
  buffer_after_minutes     int  NOT NULL DEFAULT 0  CHECK (buffer_after_minutes  BETWEEN 0 AND 120),
  min_notice_hours         int  NOT NULL DEFAULT 4  CHECK (min_notice_hours BETWEEN 0 AND 168),
  max_days_ahead           int  NOT NULL DEFAULT 21 CHECK (max_days_ahead BETWEEN 1 AND 180),
  active                   boolean NOT NULL DEFAULT true,
  created_at               timestamptz NOT NULL DEFAULT now(),
  updated_at               timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS availability_schedules_landing_uidx
  ON public.availability_schedules(landing_page_id)
  WHERE landing_page_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS availability_schedules_tenant_idx
  ON public.availability_schedules(tenant_id);

GRANT SELECT, INSERT, UPDATE, DELETE ON public.availability_schedules TO authenticated;
GRANT ALL ON public.availability_schedules TO service_role;
ALTER TABLE public.availability_schedules ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "admins manage schedules" ON public.availability_schedules;
CREATE POLICY "admins manage schedules" ON public.availability_schedules
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- ---------------------------------------------------------------------------
-- 2) Wochenraster-Regeln
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.availability_rules (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  schedule_id   uuid NOT NULL REFERENCES public.availability_schedules(id) ON DELETE CASCADE,
  weekday       int  NOT NULL CHECK (weekday BETWEEN 0 AND 6), -- 0=Sonntag, 1=Montag, ...
  start_time    time NOT NULL,
  end_time      time NOT NULL,
  CHECK (end_time > start_time)
);

CREATE INDEX IF NOT EXISTS availability_rules_schedule_idx
  ON public.availability_rules(schedule_id, weekday);

GRANT SELECT, INSERT, UPDATE, DELETE ON public.availability_rules TO authenticated;
GRANT ALL ON public.availability_rules TO service_role;
ALTER TABLE public.availability_rules ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "admins manage rules" ON public.availability_rules;
CREATE POLICY "admins manage rules" ON public.availability_rules
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- ---------------------------------------------------------------------------
-- 3) Ausnahmen (Urlaub / Extra-Slots)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.availability_exceptions (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  schedule_id   uuid NOT NULL REFERENCES public.availability_schedules(id) ON DELETE CASCADE,
  exception_date date NOT NULL,
  is_blocked    boolean NOT NULL DEFAULT true, -- true = kompletter Tag blocken; false = Extra-Fenster
  start_time    time,
  end_time      time,
  note          text,
  CHECK (
    (is_blocked = true) OR (start_time IS NOT NULL AND end_time IS NOT NULL AND end_time > start_time)
  )
);

CREATE INDEX IF NOT EXISTS availability_exceptions_schedule_date_idx
  ON public.availability_exceptions(schedule_id, exception_date);

GRANT SELECT, INSERT, UPDATE, DELETE ON public.availability_exceptions TO authenticated;
GRANT ALL ON public.availability_exceptions TO service_role;
ALTER TABLE public.availability_exceptions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "admins manage exceptions" ON public.availability_exceptions;
CREATE POLICY "admins manage exceptions" ON public.availability_exceptions
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- ---------------------------------------------------------------------------
-- 4) Buchungen (interview_appointments)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.interview_appointments (
  id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id             uuid REFERENCES public.tenants(id) ON DELETE SET NULL,
  application_id        uuid NOT NULL REFERENCES public.applications(id) ON DELETE CASCADE,
  schedule_id           uuid NOT NULL REFERENCES public.availability_schedules(id) ON DELETE RESTRICT,
  starts_at             timestamptz NOT NULL,
  ends_at               timestamptz NOT NULL,
  applicant_timezone    text,
  status                text NOT NULL DEFAULT 'scheduled'
                        CHECK (status IN ('scheduled','cancelled','no_show','completed')),
  cancel_token          uuid NOT NULL DEFAULT gen_random_uuid(),
  cancelled_at          timestamptz,
  cancelled_by          text CHECK (cancelled_by IS NULL OR cancelled_by IN ('applicant','admin','system')),
  cancel_reason         text,
  rescheduled_from_id   uuid REFERENCES public.interview_appointments(id) ON DELETE SET NULL,
  created_at            timestamptz NOT NULL DEFAULT now(),
  updated_at            timestamptz NOT NULL DEFAULT now(),
  CHECK (ends_at > starts_at)
);

CREATE UNIQUE INDEX IF NOT EXISTS interview_appointments_cancel_token_uidx
  ON public.interview_appointments(cancel_token);

CREATE INDEX IF NOT EXISTS interview_appointments_app_idx
  ON public.interview_appointments(application_id, status);

CREATE INDEX IF NOT EXISTS interview_appointments_schedule_starts_idx
  ON public.interview_appointments(schedule_id, starts_at)
  WHERE status = 'scheduled';

-- Race-Condition-Schutz: keine überlappenden aktiven Buchungen im selben Kalender
ALTER TABLE public.interview_appointments
  DROP CONSTRAINT IF EXISTS interview_appointments_no_overlap;
ALTER TABLE public.interview_appointments
  ADD CONSTRAINT interview_appointments_no_overlap
  EXCLUDE USING gist (
    schedule_id WITH =,
    tstzrange(starts_at, ends_at, '[)') WITH &&
  ) WHERE (status = 'scheduled');

GRANT SELECT, INSERT, UPDATE, DELETE ON public.interview_appointments TO authenticated;
GRANT ALL ON public.interview_appointments TO service_role;
ALTER TABLE public.interview_appointments ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "admins read appointments" ON public.interview_appointments;
CREATE POLICY "admins read appointments" ON public.interview_appointments
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- Trigger für updated_at
CREATE OR REPLACE FUNCTION public._set_updated_at_appointments()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END;
$$;

DROP TRIGGER IF EXISTS trg_interview_appointments_updated_at ON public.interview_appointments;
CREATE TRIGGER trg_interview_appointments_updated_at
  BEFORE UPDATE ON public.interview_appointments
  FOR EACH ROW EXECUTE FUNCTION public._set_updated_at_appointments();

DROP TRIGGER IF EXISTS trg_availability_schedules_updated_at ON public.availability_schedules;
CREATE TRIGGER trg_availability_schedules_updated_at
  BEFORE UPDATE ON public.availability_schedules
  FOR EACH ROW EXECUTE FUNCTION public._set_updated_at_appointments();

-- ---------------------------------------------------------------------------
-- 5) RPC: freie Slots berechnen (public via SECURITY DEFINER)
-- ---------------------------------------------------------------------------
-- Nimmt schedule_id + Datumsbereich (in schedule-Zeitzone) und liefert
-- eine Liste freier Slot-Starts als timestamptz.
CREATE OR REPLACE FUNCTION public.get_free_appointment_slots(
  _schedule_id uuid,
  _from_date date,
  _to_date   date
) RETURNS TABLE(slot_start timestamptz, slot_end timestamptz)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  sch      public.availability_schedules%ROWTYPE;
  d        date;
  wday     int;
  rule     record;
  ex       record;
  slot_len interval;
  cursor_t timestamptz;
  end_t    timestamptz;
  window_start timestamptz;
  window_end   timestamptz;
  min_start timestamptz;
  max_end   timestamptz;
  has_extra boolean;
  full_block boolean;
BEGIN
  SELECT * INTO sch FROM public.availability_schedules WHERE id = _schedule_id AND active;
  IF NOT FOUND THEN RETURN; END IF;

  slot_len := make_interval(mins => sch.slot_duration_minutes);
  min_start := now() + make_interval(hours => sch.min_notice_hours);
  max_end   := now() + make_interval(days  => sch.max_days_ahead);

  IF _from_date IS NULL THEN _from_date := (now() AT TIME ZONE sch.timezone)::date; END IF;
  IF _to_date   IS NULL THEN _to_date   := _from_date + sch.max_days_ahead; END IF;

  d := _from_date;
  WHILE d <= _to_date LOOP
    wday := EXTRACT(DOW FROM d)::int;

    -- Ausnahme: kompletter Tag geblockt?
    SELECT bool_or(is_blocked) INTO full_block
      FROM public.availability_exceptions
     WHERE schedule_id = _schedule_id AND exception_date = d AND is_blocked = true;
    IF COALESCE(full_block, false) THEN
      d := d + 1; CONTINUE;
    END IF;

    SELECT EXISTS(
      SELECT 1 FROM public.availability_exceptions
       WHERE schedule_id = _schedule_id AND exception_date = d AND is_blocked = false
    ) INTO has_extra;

    -- Fenster für diesen Tag sammeln: Wochenregel + Extra-Ausnahmen
    FOR rule IN
      SELECT start_time, end_time FROM public.availability_rules
       WHERE schedule_id = _schedule_id AND weekday = wday
      UNION ALL
      SELECT start_time, end_time FROM public.availability_exceptions
       WHERE schedule_id = _schedule_id AND exception_date = d AND is_blocked = false
    LOOP
      window_start := (d + rule.start_time) AT TIME ZONE sch.timezone;
      window_end   := (d + rule.end_time)   AT TIME ZONE sch.timezone;
      cursor_t := window_start;

      WHILE cursor_t + slot_len <= window_end LOOP
        end_t := cursor_t + slot_len;
        IF cursor_t >= min_start AND end_t <= max_end THEN
          -- Konflikt mit existierender Buchung (inkl. Buffer)?
          IF NOT EXISTS (
            SELECT 1 FROM public.interview_appointments a
             WHERE a.schedule_id = _schedule_id
               AND a.status = 'scheduled'
               AND tstzrange(
                     a.starts_at - make_interval(mins => sch.buffer_before_minutes),
                     a.ends_at   + make_interval(mins => sch.buffer_after_minutes),
                     '[)'
                   ) && tstzrange(cursor_t, end_t, '[)')
          ) THEN
            slot_start := cursor_t;
            slot_end := end_t;
            RETURN NEXT;
          END IF;
        END IF;
        cursor_t := cursor_t + slot_len;
      END LOOP;
    END LOOP;

    d := d + 1;
  END LOOP;
END $$;

REVOKE ALL ON FUNCTION public.get_free_appointment_slots(uuid, date, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_free_appointment_slots(uuid, date, date)
  TO anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 6) RPC: Slot per Magic-Token buchen (atomar, race-safe)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.book_appointment_by_token(
  _magic_token text,
  _starts_at   timestamptz,
  _applicant_timezone text DEFAULT NULL
) RETURNS TABLE(appointment_id uuid, cancel_token uuid, starts_at timestamptz, ends_at timestamptz, error text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  app          public.applications%ROWTYPE;
  sch          public.availability_schedules%ROWTYPE;
  landing_id   uuid;
  ends_at_v    timestamptz;
  new_id       uuid;
  new_token    uuid;
  existing_id  uuid;
BEGIN
  SELECT * INTO app
    FROM public.applications
   WHERE magic_token = _magic_token
     AND (magic_token_expires_at IS NULL OR magic_token_expires_at > now())
   LIMIT 1;
  IF NOT FOUND THEN
    appointment_id := NULL; cancel_token := NULL; starts_at := NULL; ends_at := NULL;
    error := 'application_not_found'; RETURN NEXT; RETURN;
  END IF;

  landing_id := COALESCE(app.target_landing_id, app.source_landing_id);
  IF landing_id IS NULL THEN
    error := 'no_landing_page'; RETURN NEXT; RETURN;
  END IF;

  SELECT * INTO sch FROM public.availability_schedules
   WHERE landing_page_id = landing_id AND active
   LIMIT 1;
  IF NOT FOUND THEN
    error := 'no_schedule_configured'; RETURN NEXT; RETURN;
  END IF;

  ends_at_v := _starts_at + make_interval(mins => sch.slot_duration_minutes);

  -- Bereits einen aktiven Termin für diese Application? Dann verweigern
  -- (Reschedule läuft über cancel_appointment_by_token + neu buchen).
  SELECT id INTO existing_id
    FROM public.interview_appointments
   WHERE application_id = app.id AND status = 'scheduled'
   LIMIT 1;
  IF existing_id IS NOT NULL THEN
    error := 'already_scheduled'; RETURN NEXT; RETURN;
  END IF;

  BEGIN
    INSERT INTO public.interview_appointments
      (tenant_id, application_id, schedule_id, starts_at, ends_at, applicant_timezone)
    VALUES
      (app.tenant_id, app.id, sch.id, _starts_at, ends_at_v, _applicant_timezone)
    RETURNING id, cancel_token INTO new_id, new_token;
  EXCEPTION WHEN exclusion_violation THEN
    error := 'slot_taken'; RETURN NEXT; RETURN;
  END;

  UPDATE public.applications
     SET booking_status = 'scheduled',
         scheduled_at   = _starts_at,
         updated_at     = now()
   WHERE id = app.id;

  appointment_id := new_id;
  cancel_token   := new_token;
  starts_at      := _starts_at;
  ends_at        := ends_at_v;
  error          := NULL;
  RETURN NEXT;
END $$;

REVOKE ALL ON FUNCTION public.book_appointment_by_token(text, timestamptz, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.book_appointment_by_token(text, timestamptz, text)
  TO anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 7) RPC: Termin per cancel_token absagen (Bewerber-Flow)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cancel_appointment_by_token(
  _cancel_token uuid,
  _reason text DEFAULT NULL
) RETURNS TABLE(ok boolean, error text, application_magic_token text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  appt public.interview_appointments%ROWTYPE;
  app_token text;
BEGIN
  SELECT * INTO appt FROM public.interview_appointments
   WHERE cancel_token = _cancel_token LIMIT 1;
  IF NOT FOUND THEN
    ok := false; error := 'not_found'; application_magic_token := NULL; RETURN NEXT; RETURN;
  END IF;
  IF appt.status <> 'scheduled' THEN
    ok := false; error := 'already_' || appt.status;
    SELECT magic_token INTO app_token FROM public.applications WHERE id = appt.application_id;
    application_magic_token := app_token;
    RETURN NEXT; RETURN;
  END IF;

  UPDATE public.interview_appointments
     SET status = 'cancelled',
         cancelled_at = now(),
         cancelled_by = 'applicant',
         cancel_reason = _reason
   WHERE id = appt.id;

  UPDATE public.applications
     SET booking_status = 'cancelled',
         updated_at     = now()
   WHERE id = appt.application_id;

  SELECT magic_token INTO app_token FROM public.applications WHERE id = appt.application_id;

  ok := true; error := NULL; application_magic_token := app_token;
  RETURN NEXT;
END $$;

REVOKE ALL ON FUNCTION public.cancel_appointment_by_token(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.cancel_appointment_by_token(uuid, text)
  TO anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 8) RPC: Termin-Details per cancel_token (für Bewerber-View)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_appointment_by_cancel_token(_cancel_token uuid)
RETURNS TABLE(
  appointment_id uuid,
  starts_at timestamptz,
  ends_at   timestamptz,
  status    text,
  applicant_first_name text,
  applicant_email text,
  tenant_name text,
  application_magic_token text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT a.id, a.starts_at, a.ends_at, a.status,
         split_part(app.full_name, ' ', 1) AS applicant_first_name,
         app.email,
         t.name,
         app.magic_token
    FROM public.interview_appointments a
    JOIN public.applications app ON app.id = a.application_id
    LEFT JOIN public.tenants t   ON t.id = a.tenant_id
   WHERE a.cancel_token = _cancel_token
   LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.get_appointment_by_cancel_token(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_appointment_by_cancel_token(uuid)
  TO anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 9) RPC: Schedule-Info per Magic-Token (Bewerber sieht Recruiter-Name etc.)
-- ---------------------------------------------------------------------------
-- DROP nötig, falls bereits eine ältere Variante mit anderer RETURNS TABLE-
-- Struktur existiert: CREATE OR REPLACE kann OUT-Parameter nicht ändern.
DROP FUNCTION IF EXISTS public.get_schedule_for_application(text);

CREATE OR REPLACE FUNCTION public.get_schedule_for_application(_magic_token text)
RETURNS TABLE(
  schedule_id uuid,
  slot_duration_minutes int,
  timezone text,
  max_days_ahead int,
  min_notice_hours int,
  tenant_name text,
  applicant_first_name text,
  applicant_email text,
  recruiter_name text,
  landing_page_id uuid
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT s.id, s.slot_duration_minutes, s.timezone, s.max_days_ahead, s.min_notice_hours,
         t.name,
         split_part(app.full_name, ' ', 1),
         app.email,
         COALESCE(lp.recruiter_name, 'Ihr Ansprechpartner'),
         lp.id
    FROM public.applications app
    LEFT JOIN public.landing_pages lp
           ON lp.id = COALESCE(app.target_landing_id, app.source_landing_id)
    LEFT JOIN public.availability_schedules s
           ON s.landing_page_id = lp.id AND s.active
    LEFT JOIN public.tenants t ON t.id = app.tenant_id
   WHERE app.magic_token = _magic_token
     AND (app.magic_token_expires_at IS NULL OR app.magic_token_expires_at > now())
   LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.get_schedule_for_application(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_schedule_for_application(text)
  TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';


-- FILE 20260717000000_booking_confirmation_and_autocomplete.sql
-- APPLY MANUALLY: bash scripts/migrate.sh
-- ============================================================================
-- Booking-Confirmation-Mail + Auto-Complete für interview_appointments
--
-- 1) Neue Template-Spalten auf tenants (subject/body/button) für Bestätigungsmail
-- 2) pg_cron: send-booking-confirmation alle 2 Min → Edge Function
-- 3) SQL-Function auto_complete_and_noshow_appointments():
--    - status='scheduled' + ends_at < now()-30min + interview positiv/negativ/completed
--      → status='completed'
--    - status='scheduled' + starts_at < now()-45min + interview_status IS NULL
--      → status='no_show' (Bewerber ist einfach nicht erschienen)
-- 4) pg_cron: alle 15 Min die SQL-Function ausführen
-- ============================================================================

-- 1) Template-Spalten für Bestätigungsmail
ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS booking_confirmation_subject text,
  ADD COLUMN IF NOT EXISTS booking_confirmation_body    text,
  ADD COLUMN IF NOT EXISTS booking_confirmation_button  text;

-- 2) Auto-Complete + No-Show
CREATE OR REPLACE FUNCTION public.auto_complete_and_noshow_appointments()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n_completed int := 0;
  n_noshow    int := 0;
BEGIN
  -- Completed: Termin vorbei UND Bewerber hat Interview durchgeführt
  WITH upd AS (
    UPDATE public.interview_appointments a
       SET status = 'completed',
           updated_at = now()
      FROM public.applications app
     WHERE a.application_id = app.id
       AND a.status = 'scheduled'
       AND a.ends_at < now() - interval '30 minutes'
       AND app.interview_status IN ('completed','positive','negative','passed','failed')
    RETURNING 1
  )
  SELECT count(*) INTO n_completed FROM upd;

  -- No-Show: Termin lief an, kein Interview gestartet
  WITH upd2 AS (
    UPDATE public.interview_appointments a
       SET status = 'no_show',
           updated_at = now()
      FROM public.applications app
     WHERE a.application_id = app.id
       AND a.status = 'scheduled'
       AND a.starts_at < now() - interval '45 minutes'
       AND (app.interview_status IS NULL OR app.interview_status IN ('not_started','pending'))
    RETURNING 1
  )
  SELECT count(*) INTO n_noshow FROM upd2;

  RETURN jsonb_build_object('completed', n_completed, 'no_show', n_noshow);
END $$;

REVOKE ALL ON FUNCTION public.auto_complete_and_noshow_appointments() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.auto_complete_and_noshow_appointments()
  TO service_role;

-- 3) Cron-Jobs registrieren (setzt pg_cron + Vault mit project_url/cron_secret voraus)
DO $$
DECLARE
  proj_url  text;
  cron_key  text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    RAISE NOTICE 'pg_cron not installed — skipping cron registration';
    RETURN;
  END IF;

  BEGIN
    SELECT decrypted_secret INTO proj_url
      FROM vault.decrypted_secrets WHERE name = 'project_url' LIMIT 1;
    SELECT decrypted_secret INTO cron_key
      FROM vault.decrypted_secrets WHERE name = 'cron_secret' LIMIT 1;
  EXCEPTION WHEN OTHERS THEN
    proj_url := NULL; cron_key := NULL;
  END;

  -- Booking-Confirmation Cron (alle 2 Min)
  IF proj_url IS NOT NULL AND cron_key IS NOT NULL THEN
    BEGIN PERFORM cron.unschedule('send_booking_confirmation'); EXCEPTION WHEN OTHERS THEN NULL; END;
    PERFORM cron.schedule(
      'send_booking_confirmation',
      '*/2 * * * *',
      format(
        $c$SELECT net.http_post(
             url:=%L,
             headers:=jsonb_build_object('Content-Type','application/json','x-cron-secret',%L),
             body:='{}'::jsonb
           );$c$,
        proj_url || '/functions/v1/send-booking-confirmation',
        cron_key
      )
    );
  ELSE
    RAISE NOTICE 'vault.project_url/cron_secret missing — schedule send_booking_confirmation manually';
  END IF;

  -- Auto-Complete Cron (alle 15 Min) — reine SQL-Function, kein HTTP nötig
  BEGIN PERFORM cron.unschedule('auto_complete_appointments'); EXCEPTION WHEN OTHERS THEN NULL; END;
  PERFORM cron.schedule(
    'auto_complete_appointments',
    '*/15 * * * *',
    $c$SELECT public.auto_complete_and_noshow_appointments();$c$
  );

END $$;

NOTIFY pgrst, 'reload schema';


-- FILE 20260718000000_cancel_clears_scheduled_at.sql
-- APPLY MANUALLY: bash scripts/migrate.sh
-- ============================================================================
-- K1-Fix: cancel_appointment_by_token setzt applications.scheduled_at zurück
-- Vorher: nach Cancel blieb scheduled_at stehen → Interview-Gate zeigte einen
-- toten Countdown und der Bewerber konnte nicht erneut einsteigen.
-- Zusätzlich: booking_status defensiv nur setzen, wenn kein anderer aktiver
-- Termin für dieselbe Application existiert (falls Admin parallel neu bucht).
-- ============================================================================

CREATE OR REPLACE FUNCTION public.cancel_appointment_by_token(
  _cancel_token uuid,
  _reason text DEFAULT NULL
) RETURNS TABLE(ok boolean, error text, application_magic_token text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  appt public.interview_appointments%ROWTYPE;
  app_token text;
  other_active_id uuid;
BEGIN
  SELECT * INTO appt FROM public.interview_appointments
   WHERE cancel_token = _cancel_token LIMIT 1;
  IF NOT FOUND THEN
    ok := false; error := 'not_found'; application_magic_token := NULL; RETURN NEXT; RETURN;
  END IF;
  IF appt.status <> 'scheduled' THEN
    ok := false; error := 'already_' || appt.status;
    SELECT magic_token INTO app_token FROM public.applications WHERE id = appt.application_id;
    application_magic_token := app_token;
    RETURN NEXT; RETURN;
  END IF;

  UPDATE public.interview_appointments
     SET status = 'cancelled',
         cancelled_at = now(),
         cancelled_by = 'applicant',
         cancel_reason = _reason
   WHERE id = appt.id;

  -- Gibt es noch einen anderen aktiven Termin? Dann applications-Spiegel nicht anfassen.
  SELECT id INTO other_active_id
    FROM public.interview_appointments
   WHERE application_id = appt.application_id
     AND status = 'scheduled'
     AND id <> appt.id
   LIMIT 1;

  IF other_active_id IS NULL THEN
    UPDATE public.applications
       SET booking_status = 'cancelled',
           scheduled_at   = NULL,
           updated_at     = now()
     WHERE id = appt.application_id;
  END IF;

  SELECT magic_token INTO app_token FROM public.applications WHERE id = appt.application_id;
  ok := true; error := NULL; application_magic_token := app_token;
  RETURN NEXT;
END $$;

REVOKE ALL ON FUNCTION public.cancel_appointment_by_token(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.cancel_appointment_by_token(uuid, text)
  TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';


-- FILE 20260719000000_booking_schedule_priority.sql
-- APPLY MANUALLY on Backend 123:
-- docker exec -i supabase-db psql -U postgres -d postgres < supabase/manual-migrations/20260719000000_booking_schedule_priority.sql
-- ============================================================================
-- Eigenes Buchungssystem: Schedule-Priorität für Vermittlungs-/Fasttrack-Flows
-- - Erst Ziel-/Fasttrack-Landing prüfen
-- - Dann Source-/Vermittlungs-Landing als Fallback
-- Verhindert, dass Bewerber trotz aktivem eigenem Kalender bei Calendly landen
-- oder der Buchungslink "no_schedule" zeigt.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.book_appointment_by_token(
  _magic_token text,
  _starts_at   timestamptz,
  _applicant_timezone text DEFAULT NULL
) RETURNS TABLE(appointment_id uuid, cancel_token uuid, starts_at timestamptz, ends_at timestamptz, error text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  app          public.applications%ROWTYPE;
  sch          public.availability_schedules%ROWTYPE;
  ends_at_v    timestamptz;
  new_id       uuid;
  new_token    uuid;
  existing_id  uuid;
BEGIN
  SELECT * INTO app
    FROM public.applications
   WHERE magic_token = _magic_token
     AND (magic_token_expires_at IS NULL OR magic_token_expires_at > now())
   LIMIT 1;
  IF NOT FOUND THEN
    appointment_id := NULL; cancel_token := NULL; starts_at := NULL; ends_at := NULL;
    error := 'application_not_found'; RETURN NEXT; RETURN;
  END IF;

  SELECT s.* INTO sch
    FROM (
      SELECT 1 AS ord, app.target_landing_id AS landing_page_id WHERE app.target_landing_id IS NOT NULL
      UNION ALL
      SELECT 2 AS ord, app.source_landing_id AS landing_page_id WHERE app.source_landing_id IS NOT NULL
    ) candidates
    JOIN public.availability_schedules s
      ON s.landing_page_id = candidates.landing_page_id
     AND s.active
   ORDER BY candidates.ord
   LIMIT 1;
  IF NOT FOUND THEN
    error := 'no_schedule_configured'; RETURN NEXT; RETURN;
  END IF;

  ends_at_v := _starts_at + make_interval(mins => sch.slot_duration_minutes);

  SELECT id INTO existing_id
    FROM public.interview_appointments
   WHERE application_id = app.id AND status = 'scheduled'
   LIMIT 1;
  IF existing_id IS NOT NULL THEN
    error := 'already_scheduled'; RETURN NEXT; RETURN;
  END IF;

  BEGIN
    INSERT INTO public.interview_appointments
      (tenant_id, application_id, schedule_id, starts_at, ends_at, applicant_timezone)
    VALUES
      (app.tenant_id, app.id, sch.id, _starts_at, ends_at_v, _applicant_timezone)
    RETURNING id, cancel_token INTO new_id, new_token;
  EXCEPTION WHEN exclusion_violation THEN
    error := 'slot_taken'; RETURN NEXT; RETURN;
  END;

  UPDATE public.applications
     SET booking_status = 'scheduled',
         scheduled_at   = _starts_at,
         updated_at     = now()
   WHERE id = app.id;

  appointment_id := new_id;
  cancel_token   := new_token;
  starts_at      := _starts_at;
  ends_at        := ends_at_v;
  error          := NULL;
  RETURN NEXT;
END $$;

REVOKE ALL ON FUNCTION public.book_appointment_by_token(text, timestamptz, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.book_appointment_by_token(text, timestamptz, text)
  TO anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_schedule_for_application(_magic_token text)
RETURNS TABLE(
  schedule_id uuid,
  slot_duration_minutes int,
  timezone text,
  max_days_ahead int,
  min_notice_hours int,
  tenant_name text,
  applicant_first_name text,
  applicant_email text,
  recruiter_name text,
  landing_page_id uuid
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH app_row AS (
    SELECT *
      FROM public.applications app
     WHERE app.magic_token = _magic_token
       AND (app.magic_token_expires_at IS NULL OR app.magic_token_expires_at > now())
     LIMIT 1
  ),
  candidate_landings AS (
    SELECT 1 AS ord, target_landing_id AS landing_page_id FROM app_row WHERE target_landing_id IS NOT NULL
    UNION ALL
    SELECT 2 AS ord, source_landing_id AS landing_page_id FROM app_row WHERE source_landing_id IS NOT NULL
  ),
  schedule_pick AS (
    SELECT cl.landing_page_id, s.id, s.slot_duration_minutes, s.timezone, s.max_days_ahead, s.min_notice_hours
      FROM candidate_landings cl
      JOIN public.availability_schedules s
        ON s.landing_page_id = cl.landing_page_id
       AND s.active
     ORDER BY cl.ord
     LIMIT 1
  ),
  landing_pick AS (
    SELECT COALESCE(
      (SELECT landing_page_id FROM schedule_pick),
      (SELECT target_landing_id FROM app_row),
      (SELECT source_landing_id FROM app_row)
    ) AS landing_page_id
  )
  SELECT sp.id,
         sp.slot_duration_minutes,
         sp.timezone,
         sp.max_days_ahead,
         sp.min_notice_hours,
         t.name,
         split_part(app.full_name, ' ', 1),
         app.email,
         COALESCE(lp.recruiter_name, 'Ihr Ansprechpartner'),
         lp.id
    FROM app_row app
    LEFT JOIN landing_pick pick ON true
    LEFT JOIN public.landing_pages lp ON lp.id = pick.landing_page_id
    LEFT JOIN schedule_pick sp ON true
    LEFT JOIN public.tenants t ON t.id = app.tenant_id
   LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.get_schedule_for_application(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_schedule_for_application(text)
  TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';

-- FILE 20260720000000_booking_mode_and_event.sql
-- Booking-Mode + Event-Metadaten pro Landing Page.
-- 'calendly' (Default = bestehendes Verhalten), 'internal' = eigenes System.
-- Vermittlungs-Pages brauchen IMMER einen Modus (kein 'off').

DO $$ BEGIN
  CREATE TYPE public.landing_booking_mode AS ENUM ('calendly', 'internal');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

ALTER TABLE public.landing_pages
  ADD COLUMN IF NOT EXISTS booking_mode public.landing_booking_mode NOT NULL DEFAULT 'calendly',
  ADD COLUMN IF NOT EXISTS event_description text,
  ADD COLUMN IF NOT EXISTS booking_window_days integer NOT NULL DEFAULT 30
    CHECK (booking_window_days BETWEEN 1 AND 180);


-- get_schedule_for_application: nur Landings mit booking_mode='internal' liefern einen Kalender.
-- Signatur kompatibel zu 20260719 (RETURNS TABLE + Parameter _magic_token) + Event-Felder.
-- DROP nötig, weil diese Version zusätzliche OUT-Spalten zurückgibt.
DROP FUNCTION IF EXISTS public.get_schedule_for_application(text);

CREATE OR REPLACE FUNCTION public.get_schedule_for_application(_magic_token text)
RETURNS TABLE(
  schedule_id uuid,
  slot_duration_minutes int,
  timezone text,
  max_days_ahead int,
  min_notice_hours int,
  tenant_name text,
  applicant_first_name text,
  applicant_email text,
  recruiter_name text,
  landing_page_id uuid,
  event_description text,
  booking_window_days int
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH app_row AS (
    SELECT a.*, lp_src.linked_fasttrack_landing_id AS src_linked
      FROM public.applications a
      LEFT JOIN public.landing_pages lp_src ON lp_src.id = a.source_landing_id
     WHERE a.magic_token = _magic_token
       AND (a.magic_token_expires_at IS NULL OR a.magic_token_expires_at > now())
     LIMIT 1
  ),
  candidates AS (
    SELECT target_landing_id AS lp_id, 1 AS prio FROM app_row WHERE target_landing_id IS NOT NULL
    UNION ALL
    SELECT src_linked, 2 FROM app_row WHERE src_linked IS NOT NULL
    UNION ALL
    SELECT source_landing_id, 3 FROM app_row WHERE source_landing_id IS NOT NULL
  ),
  pick AS (
    SELECT c.lp_id, s.id AS schedule_id, s.slot_duration_minutes, s.timezone,
           s.max_days_ahead, s.min_notice_hours
      FROM candidates c
      JOIN public.landing_pages lp ON lp.id = c.lp_id
      JOIN public.availability_schedules s
        ON s.landing_page_id = lp.id AND s.active = true
     WHERE lp.booking_mode = 'internal'
     ORDER BY c.prio
     LIMIT 1
  )
  SELECT p.schedule_id,
         p.slot_duration_minutes,
         p.timezone,
         p.max_days_ahead,
         p.min_notice_hours,
         t.name,
         split_part(app.full_name, ' ', 1),
         app.email,
         COALESCE(lp.recruiter_name, 'Ihr Ansprechpartner'),
         lp.id,
         lp.event_description,
         lp.booking_window_days
    FROM app_row app
    LEFT JOIN pick p ON true
    LEFT JOIN public.landing_pages lp ON lp.id = p.lp_id
    LEFT JOIN public.tenants t ON t.id = app.tenant_id
   LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.get_schedule_for_application(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_schedule_for_application(text) TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';


-- FILE 20260721000000_extend_booking_window.sql
-- Buchungsfenster verlängern: Bewerber sollen mindestens ~1 Monat im Voraus
-- Termine sehen und buchen können. Default 21 → 60 Tage; alle bestehenden
-- Schedules mit weniger als 60 Tagen werden hochgezogen.

ALTER TABLE public.availability_schedules
  ALTER COLUMN max_days_ahead SET DEFAULT 60;

UPDATE public.availability_schedules
   SET max_days_ahead = 60
 WHERE max_days_ahead < 60;

NOTIFY pgrst, 'reload schema';


-- FILE 20260722000000_booking_window_28_days.sql
-- 4-Wochen-Fenster + Mehrfachbuchung erlauben.
-- 1) Default max_days_ahead zurück auf 28 (kompletter Monat auf einen Blick).
-- 2) Slot-Overlap-Constraint entfernen, damit mehrere Bewerber denselben Slot buchen können.
-- 3) get_free_appointment_slots: Konfliktprüfung gegen bestehende Buchungen entfernen.

ALTER TABLE public.availability_schedules
  ALTER COLUMN max_days_ahead SET DEFAULT 28;

UPDATE public.availability_schedules
   SET max_days_ahead = 28
 WHERE max_days_ahead <> 28;

ALTER TABLE public.interview_appointments
  DROP CONSTRAINT IF EXISTS interview_appointments_no_overlap;

CREATE OR REPLACE FUNCTION public.get_free_appointment_slots(
  _schedule_id uuid,
  _from_date date,
  _to_date   date
) RETURNS TABLE(slot_start timestamptz, slot_end timestamptz)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  sch      public.availability_schedules%ROWTYPE;
  d        date;
  wday     int;
  rule     record;
  slot_len interval;
  cursor_t timestamptz;
  end_t    timestamptz;
  window_start timestamptz;
  window_end   timestamptz;
  min_start timestamptz;
  max_end   timestamptz;
  full_block boolean;
BEGIN
  SELECT * INTO sch FROM public.availability_schedules WHERE id = _schedule_id AND active;
  IF NOT FOUND THEN RETURN; END IF;

  slot_len := make_interval(mins => sch.slot_duration_minutes);
  min_start := now() + make_interval(hours => sch.min_notice_hours);
  max_end   := now() + make_interval(days  => sch.max_days_ahead);

  IF _from_date IS NULL THEN _from_date := (now() AT TIME ZONE sch.timezone)::date; END IF;
  IF _to_date   IS NULL THEN _to_date   := _from_date + sch.max_days_ahead; END IF;

  d := _from_date;
  WHILE d <= _to_date LOOP
    wday := EXTRACT(DOW FROM d)::int;

    SELECT bool_or(is_blocked) INTO full_block
      FROM public.availability_exceptions
     WHERE schedule_id = _schedule_id AND exception_date = d AND is_blocked = true;
    IF COALESCE(full_block, false) THEN
      d := d + 1; CONTINUE;
    END IF;

    FOR rule IN
      SELECT start_time, end_time FROM public.availability_rules
       WHERE schedule_id = _schedule_id AND weekday = wday
      UNION ALL
      SELECT start_time, end_time FROM public.availability_exceptions
       WHERE schedule_id = _schedule_id AND exception_date = d AND is_blocked = false
    LOOP
      window_start := (d + rule.start_time) AT TIME ZONE sch.timezone;
      window_end   := (d + rule.end_time)   AT TIME ZONE sch.timezone;
      cursor_t := window_start;

      WHILE cursor_t + slot_len <= window_end LOOP
        end_t := cursor_t + slot_len;
        IF cursor_t >= min_start AND end_t <= max_end THEN
          -- Mehrfachbuchung erlaubt: KEINE Konfliktprüfung gegen bestehende Termine.
          slot_start := cursor_t;
          slot_end := end_t;
          RETURN NEXT;
        END IF;
        cursor_t := cursor_t + slot_len;
      END LOOP;
    END LOOP;

    d := d + 1;
  END LOOP;
END $$;

REVOKE ALL ON FUNCTION public.get_free_appointment_slots(uuid, date, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_free_appointment_slots(uuid, date, date)
  TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';


-- FILE 20260723000000_booking_book_linked_fasttrack_and_idempotent.sql
-- Eigenes Buchungssystem: Buchung stabilisieren.
-- - Nutzt dieselbe Kalender-Priorität wie get_schedule_for_application:
--   target_landing_id → linked_fasttrack_landing_id der Source-Landing → source_landing_id.
-- - Bereits gebuchte Bewerbungen werden idempotent bestätigt statt in einen Fehler-/Loop zu laufen.

CREATE OR REPLACE FUNCTION public.book_appointment_by_token(
  _magic_token text,
  _starts_at   timestamptz,
  _applicant_timezone text DEFAULT NULL
) RETURNS TABLE(appointment_id uuid, cancel_token uuid, starts_at timestamptz, ends_at timestamptz, error text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  app          public.applications%ROWTYPE;
  sch          public.availability_schedules%ROWTYPE;
  ends_at_v    timestamptz;
  new_id       uuid;
  new_token    uuid;
  existing_id  uuid;
  existing_token uuid;
  existing_starts timestamptz;
  existing_ends timestamptz;
BEGIN
  SELECT * INTO app
    FROM public.applications
   WHERE magic_token = _magic_token
     AND (magic_token_expires_at IS NULL OR magic_token_expires_at > now())
   LIMIT 1;
  IF NOT FOUND THEN
    appointment_id := NULL; cancel_token := NULL; starts_at := NULL; ends_at := NULL;
    error := 'application_not_found'; RETURN NEXT; RETURN;
  END IF;

  SELECT id, cancel_token, starts_at, ends_at
    INTO existing_id, existing_token, existing_starts, existing_ends
    FROM public.interview_appointments
   WHERE application_id = app.id AND status = 'scheduled'
   ORDER BY created_at DESC
   LIMIT 1;
  IF existing_id IS NOT NULL THEN
    appointment_id := existing_id;
    cancel_token := existing_token;
    starts_at := existing_starts;
    ends_at := existing_ends;
    error := NULL;
    RETURN NEXT; RETURN;
  END IF;

  SELECT s.* INTO sch
    FROM (
      SELECT 1 AS ord, app.target_landing_id AS landing_page_id
       WHERE app.target_landing_id IS NOT NULL
      UNION ALL
      SELECT 2 AS ord, lp_src.linked_fasttrack_landing_id AS landing_page_id
        FROM public.landing_pages lp_src
       WHERE lp_src.id = app.source_landing_id
         AND lp_src.linked_fasttrack_landing_id IS NOT NULL
      UNION ALL
      SELECT 3 AS ord, app.source_landing_id AS landing_page_id
       WHERE app.source_landing_id IS NOT NULL
    ) candidates
    JOIN public.landing_pages lp
      ON lp.id = candidates.landing_page_id
     AND lp.booking_mode = 'internal'
    JOIN public.availability_schedules s
      ON s.landing_page_id = lp.id
     AND s.active = true
   ORDER BY candidates.ord
   LIMIT 1;
  IF NOT FOUND THEN
    error := 'no_schedule_configured'; RETURN NEXT; RETURN;
  END IF;

  ends_at_v := _starts_at + make_interval(mins => sch.slot_duration_minutes);

  BEGIN
    INSERT INTO public.interview_appointments
      (tenant_id, application_id, schedule_id, starts_at, ends_at, applicant_timezone)
    VALUES
      (app.tenant_id, app.id, sch.id, _starts_at, ends_at_v, _applicant_timezone)
    RETURNING id, cancel_token INTO new_id, new_token;
  EXCEPTION WHEN exclusion_violation OR unique_violation THEN
    error := 'slot_taken'; RETURN NEXT; RETURN;
  END;

  UPDATE public.applications
     SET booking_status = 'scheduled',
         scheduled_at   = _starts_at,
         updated_at     = now()
   WHERE id = app.id;

  appointment_id := new_id;
  cancel_token   := new_token;
  starts_at      := _starts_at;
  ends_at        := ends_at_v;
  error          := NULL;
  RETURN NEXT;
END $$;

REVOKE ALL ON FUNCTION public.book_appointment_by_token(text, timestamptz, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.book_appointment_by_token(text, timestamptz, text)
  TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';

-- FILE 20260724000000_recreate_cron_jobs_clean.sql
-- fresh instance: cron jobs are scheduled separately


-- FILE 20260724000002_fix_booking_cancel_token_ambiguous.sql
-- Eigenes Buchungssystem: 500er beim Buchen beheben.
--
-- Ursache: In einer RETURNS TABLE-Funktion sind `cancel_token`, `starts_at`
-- und `ends_at` auch Output-Variablen. Unqualifizierte SELECT/RETURNING-
-- Spalten mit denselben Namen werden dadurch in PL/pgSQL mehrdeutig.

CREATE OR REPLACE FUNCTION public.book_appointment_by_token(
  _magic_token text,
  _starts_at   timestamptz,
  _applicant_timezone text DEFAULT NULL
) RETURNS TABLE(appointment_id uuid, cancel_token uuid, starts_at timestamptz, ends_at timestamptz, error text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  app             public.applications%ROWTYPE;
  sch             public.availability_schedules%ROWTYPE;
  ends_at_v       timestamptz;
  new_id          uuid;
  new_token       uuid;
  existing_id     uuid;
  existing_token  uuid;
  existing_starts timestamptz;
  existing_ends   timestamptz;
BEGIN
  SELECT a.* INTO app
    FROM public.applications AS a
   WHERE a.magic_token = _magic_token
     AND (a.magic_token_expires_at IS NULL OR a.magic_token_expires_at > now())
   LIMIT 1;

  IF NOT FOUND THEN
    appointment_id := NULL;
    cancel_token := NULL;
    starts_at := NULL;
    ends_at := NULL;
    error := 'application_not_found';
    RETURN NEXT;
    RETURN;
  END IF;

  SELECT ia.id, ia.cancel_token, ia.starts_at, ia.ends_at
    INTO existing_id, existing_token, existing_starts, existing_ends
    FROM public.interview_appointments AS ia
   WHERE ia.application_id = app.id
     AND ia.status = 'scheduled'
   ORDER BY ia.created_at DESC
   LIMIT 1;

  IF existing_id IS NOT NULL THEN
    appointment_id := existing_id;
    cancel_token := existing_token;
    starts_at := existing_starts;
    ends_at := existing_ends;
    error := NULL;
    RETURN NEXT;
    RETURN;
  END IF;

  SELECT s.* INTO sch
    FROM (
      SELECT 1 AS ord, app.target_landing_id AS landing_page_id
       WHERE app.target_landing_id IS NOT NULL
      UNION ALL
      SELECT 2 AS ord, lp_src.linked_fasttrack_landing_id AS landing_page_id
        FROM public.landing_pages AS lp_src
       WHERE lp_src.id = app.source_landing_id
         AND lp_src.linked_fasttrack_landing_id IS NOT NULL
      UNION ALL
      SELECT 3 AS ord, app.source_landing_id AS landing_page_id
       WHERE app.source_landing_id IS NOT NULL
    ) AS candidates
    JOIN public.landing_pages AS lp
      ON lp.id = candidates.landing_page_id
     AND lp.booking_mode = 'internal'
    JOIN public.availability_schedules AS s
      ON s.landing_page_id = lp.id
     AND s.active = true
   ORDER BY candidates.ord
   LIMIT 1;

  IF NOT FOUND THEN
    error := 'no_schedule_configured';
    RETURN NEXT;
    RETURN;
  END IF;

  ends_at_v := _starts_at + make_interval(mins => sch.slot_duration_minutes);

  BEGIN
    INSERT INTO public.interview_appointments AS ia
      (tenant_id, application_id, schedule_id, starts_at, ends_at, applicant_timezone)
    VALUES
      (app.tenant_id, app.id, sch.id, _starts_at, ends_at_v, _applicant_timezone)
    RETURNING ia.id, ia.cancel_token INTO new_id, new_token;
  EXCEPTION WHEN exclusion_violation OR unique_violation THEN
    error := 'slot_taken';
    RETURN NEXT;
    RETURN;
  END;

  UPDATE public.applications AS a
     SET booking_status = 'scheduled',
         scheduled_at   = _starts_at,
         updated_at     = now()
   WHERE a.id = app.id;

  appointment_id := new_id;
  cancel_token   := new_token;
  starts_at      := _starts_at;
  ends_at        := ends_at_v;
  error          := NULL;
  RETURN NEXT;
END $$;

REVOKE ALL ON FUNCTION public.book_appointment_by_token(text, timestamptz, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.book_appointment_by_token(text, timestamptz, text)
  TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';

-- FILE 20260725000000_landing_trust_fields.sql
-- Trust / Compliance Felder für Landing Pages.
-- Ergänzt Ansprechpartner, AGB/Widerruf, Öffnungszeiten und setzt den
-- Recruiter-Default von "Sabine Schneider" auf NULL — kein Fake-Name mehr,
-- wenn der Tenant nichts konfiguriert hat.

ALTER TABLE public.landing_pages
  ADD COLUMN IF NOT EXISTS contact_person_name text,
  ADD COLUMN IF NOT EXISTS contact_person_role text,
  ADD COLUMN IF NOT EXISTS contact_person_phone text,
  ADD COLUMN IF NOT EXISTS contact_person_email text,
  ADD COLUMN IF NOT EXISTS contact_person_avatar_url text,
  ADD COLUMN IF NOT EXISTS opening_hours text,
  ADD COLUMN IF NOT EXISTS agb_url text,
  ADD COLUMN IF NOT EXISTS widerruf_url text;

-- Recruiter-Name: Default entfernen, damit neue Landings keinen Platzhalter-Namen zeigen.
ALTER TABLE public.landing_pages
  ALTER COLUMN recruiter_name DROP DEFAULT;

-- Bestehende Landings, die den Default nie überschrieben haben, auf NULL setzen,
-- damit der Booking-Header "unser Recruiting-Team" statt "Sabine Schneider" zeigt.
UPDATE public.landing_pages
  SET recruiter_name = NULL
  WHERE recruiter_name = 'Sabine Schneider';

COMMENT ON COLUMN public.landing_pages.contact_person_name IS
  'Klarname des Ansprechpartners direkt am Bewerbungsformular. Wird nur angezeigt, wenn gesetzt.';
COMMENT ON COLUMN public.landing_pages.recruiter_name IS
  'Name der KI-Recruiterin für Bewerbungsgespräche. NULL = generisches "unser Recruiting-Team" im Booking-Header.';

NOTIFY pgrst, 'reload schema';


-- FILE 20260726000000_recipient_failure_suppression.sql
-- Empfänger-basierte Failure-Suppression
-- Ersetzt die tenant-weite Auto-Pause: statt beim ersten SMTP-Hänger
-- ALLE Mails eines Tenants zu stoppen, wird nur die konkrete Adresse
-- nach 3 aufeinanderfolgenden Fehlversuchen gesperrt.

CREATE TABLE IF NOT EXISTS public.email_recipient_failures (
  recipient_email     text PRIMARY KEY,
  tenant_id           uuid REFERENCES public.tenants(id) ON DELETE SET NULL,
  consecutive_failures integer NOT NULL DEFAULT 0,
  last_failed_at      timestamptz,
  last_error          text,
  suppressed_at       timestamptz,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_recipient_failures_suppressed
  ON public.email_recipient_failures (suppressed_at) WHERE suppressed_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_recipient_failures_tenant
  ON public.email_recipient_failures (tenant_id);

GRANT SELECT, INSERT, UPDATE, DELETE ON public.email_recipient_failures TO authenticated;
GRANT ALL ON public.email_recipient_failures TO service_role;

ALTER TABLE public.email_recipient_failures ENABLE ROW LEVEL SECURITY;

-- Admin-only Zugriff (Verwaltung via Admin-UI)
DROP POLICY IF EXISTS "Admins können Suppression sehen" ON public.email_recipient_failures;
CREATE POLICY "Admins können Suppression sehen"
  ON public.email_recipient_failures
  FOR SELECT
  TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

DROP POLICY IF EXISTS "Admins können Suppression bearbeiten" ON public.email_recipient_failures;
CREATE POLICY "Admins können Suppression bearbeiten"
  ON public.email_recipient_failures
  FOR ALL
  TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- Alle aktuell auto-pausierten Tenants sofort entpausen.
-- Die Auto-Pause-Logik wird entfernt; die neue Suppression greift pro Empfänger.
UPDATE public.tenants
   SET emails_paused        = false,
       emails_paused_at     = NULL,
       emails_paused_reason = NULL,
       emails_paused_by     = NULL
 WHERE emails_paused = true
   AND (emails_paused_by IS NULL OR emails_paused_by = 'auto:smtp_verify');

-- Health-Zähler zurücksetzen, damit nichts sofort wieder greift
UPDATE public.tenant_smtp_health SET consecutive_fails = 0
 WHERE consecutive_fails > 0;


-- FILE 20260726021713_0f8696dd-49bf-4e96-9342-2856d23f8a38.sql
-- skipped: temporary import helper not needed


-- FILE 20260726021843_4a8620e1-fcfe-41cc-b82c-8c8857c1a9f3.sql
DROP FUNCTION IF EXISTS public.__tmp_import_sql(text);

-- FILE 20260726021918_e6b23127-402a-46c8-9e02-d87e3ebf2228.sql
ALTER TABLE public.tenants ADD COLUMN IF NOT EXISTS smtp_health_status text;

-- FILE 20260726100000_reminder_kind_booking_confirmation.sql
-- Erlaubt 'booking_confirmation' als reminder_kind in application_reminder_log.
-- Ohne diese Erweiterung schlägt der Retry-Cap/Give-Up-Insert aus
-- send-booking-confirmation gegen den CHECK-Constraint fehl.

ALTER TABLE public.application_reminder_log
  DROP CONSTRAINT IF EXISTS application_reminder_log_reminder_kind_check;

ALTER TABLE public.application_reminder_log
  ADD CONSTRAINT application_reminder_log_reminder_kind_check
  CHECK (reminder_kind IN (
    'no_booking_24h',
    'no_booking_72h',
    'no_show_24h',
    'interview_invite_30min',
    'booking_confirmation'
  ));

NOTIFY pgrst, 'reload schema';


-- FILE 20260727000000_booking_allow_rebook.sql
-- APPLY MANUALLY via Supabase SQL Editor (bash scripts/migrate.sh).
-- ============================================================================
-- Umbuchen erlauben: `book_appointment_by_token` storniert einen bestehenden
-- 'scheduled' Termin und legt einen neuen an – bis 15 Minuten vor Slot.
-- Zusätzlich wird der Interview-Status zurückgesetzt, damit die KI den neuen
-- Termin akzeptiert (Bewerber, die schon einmal ins Interview gelaufen sind,
-- aber nicht abgeschlossen haben, dürfen wieder rein).
-- ============================================================================

CREATE OR REPLACE FUNCTION public.book_appointment_by_token(
  _magic_token text,
  _starts_at   timestamptz,
  _applicant_timezone text DEFAULT NULL
) RETURNS TABLE(appointment_id uuid, cancel_token uuid, starts_at timestamptz, ends_at timestamptz, error text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  app             public.applications%ROWTYPE;
  sch             public.availability_schedules%ROWTYPE;
  ends_at_v       timestamptz;
  new_id          uuid;
  new_token       uuid;
BEGIN
  -- 15 Minuten Vorlaufzeit hart erzwingen (Umbuchen bis kurz vor Termin).
  IF _starts_at < now() + interval '15 minutes' THEN
    appointment_id := NULL; cancel_token := NULL; starts_at := NULL; ends_at := NULL;
    error := 'slot_too_soon'; RETURN NEXT; RETURN;
  END IF;

  SELECT a.* INTO app
    FROM public.applications AS a
   WHERE a.magic_token = _magic_token
     AND (a.magic_token_expires_at IS NULL OR a.magic_token_expires_at > now())
   LIMIT 1;

  IF NOT FOUND THEN
    appointment_id := NULL; cancel_token := NULL; starts_at := NULL; ends_at := NULL;
    error := 'application_not_found'; RETURN NEXT; RETURN;
  END IF;

  -- Aktive Termine derselben Bewerbung stornieren (Umbuchen unbegrenzt erlaubt).
  UPDATE public.interview_appointments AS ia
     SET status = 'cancelled', cancelled_at = now()
   WHERE ia.application_id = app.id
     AND ia.status = 'scheduled';

  -- Passendes Schedule (Fast-Track bevorzugt).
  SELECT s.* INTO sch
    FROM (
      SELECT 1 AS ord, app.target_landing_id AS landing_page_id
       WHERE app.target_landing_id IS NOT NULL
      UNION ALL
      SELECT 2 AS ord, lp_src.linked_fasttrack_landing_id AS landing_page_id
        FROM public.landing_pages AS lp_src
       WHERE lp_src.id = app.source_landing_id
         AND lp_src.linked_fasttrack_landing_id IS NOT NULL
      UNION ALL
      SELECT 3 AS ord, app.source_landing_id AS landing_page_id
       WHERE app.source_landing_id IS NOT NULL
    ) AS candidates
    JOIN public.landing_pages AS lp
      ON lp.id = candidates.landing_page_id
     AND lp.booking_mode = 'internal'
    JOIN public.availability_schedules AS s
      ON s.landing_page_id = lp.id
     AND s.active = true
   ORDER BY candidates.ord
   LIMIT 1;

  IF NOT FOUND THEN
    error := 'no_schedule_configured'; RETURN NEXT; RETURN;
  END IF;

  ends_at_v := _starts_at + make_interval(mins => sch.slot_duration_minutes);

  BEGIN
    INSERT INTO public.interview_appointments AS ia
      (tenant_id, application_id, schedule_id, starts_at, ends_at, applicant_timezone)
    VALUES
      (app.tenant_id, app.id, sch.id, _starts_at, ends_at_v, _applicant_timezone)
    RETURNING ia.id, ia.cancel_token INTO new_id, new_token;
  EXCEPTION WHEN exclusion_violation OR unique_violation THEN
    error := 'slot_taken'; RETURN NEXT; RETURN;
  END;

  -- Applikation aktualisieren + Interview-Status resetten, damit der neue
  -- Termin ein sauberes Interview erlaubt (kein "already_completed"-Block).
  UPDATE public.applications AS a
     SET booking_status         = 'scheduled',
         scheduled_at           = _starts_at,
         interview_started_at   = NULL,
         interview_completed_at = NULL,
         updated_at             = now()
   WHERE a.id = app.id;

  appointment_id := new_id;
  cancel_token   := new_token;
  starts_at      := _starts_at;
  ends_at        := ends_at_v;
  error          := NULL;
  RETURN NEXT;
END $$;

REVOKE ALL ON FUNCTION public.book_appointment_by_token(text, timestamptz, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.book_appointment_by_token(text, timestamptz, text)
  TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';


-- FILE 20260728000000_disable_legacy_auto_registration_invites.sql
-- APPLY MANUALLY: bash scripts/migrate.sh
-- ============================================================================
-- Stoppt alte automatische Registrierungs-/Willkommens-Einladungen.
-- Registrierungsmails dürfen nur noch nach expliziter Recruiter-Zusage über
-- advanceApplicationStage/sendRegistrationInviteAfterAiAccept rausgehen.
-- ============================================================================

UPDATE public.invite_resend_queue
   SET status = 'skipped',
       last_error = 'legacy_auto_invites_disabled'
 WHERE status = 'queued';

-- Fast-Track/Broker-Formular-Submits wurden historisch teils direkt als
-- status='akzeptiert' gespeichert. Das ist keine echte Zusage und darf keine
-- Registrierungs-Automatik auslösen.
UPDATE public.applications
   SET status = 'neu'
 WHERE status = 'akzeptiert'
   AND COALESCE(stage, 'vermittlung_neu') NOT IN ('vermittlung_zusage', 'fasttrack_angenommen')
   AND NOT EXISTS (
     SELECT 1 FROM public.invitation_tokens it WHERE it.application_id = applications.id
   );

NOTIFY pgrst, 'reload schema';

-- FILE 20260729000000_email_routing_columns.sql
-- APPLY MANUALLY.
-- Klare SMTP-Trennung: Bewerbung kennt IMMER Broker-Tenant (Vermittlung) UND
-- Fast-Track-Tenant (Portal). Damit routet jede E-Mail deterministisch auf
-- den richtigen SMTP — unabhängig davon, was der Frontend-Code mitschickt.
--
-- Regeln:
--   broker_tenant_id    = tenant der source_landing (dort wurde beworben)
--                         Fallback: applications.tenant_id.
--   fasttrack_tenant_id = tenant der target_landing bzw.
--                         source_landing.linked_fasttrack_landing.tenant.
--
-- Beide Spalten sind nullable — Broker-only-Setups ohne Fast-Track bleiben
-- funktionsfähig (Registrierungsmails werden dann skipped statt falsch
-- geroutet).

ALTER TABLE public.applications
  ADD COLUMN IF NOT EXISTS broker_tenant_id     uuid REFERENCES public.tenants(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS fasttrack_tenant_id  uuid REFERENCES public.tenants(id) ON DELETE SET NULL;

COMMENT ON COLUMN public.applications.broker_tenant_id IS
  'Vermittlungs-Tenant (source_landing). Absender für: application_received, no_booking, no_show, interview_invite, booking_confirmation.';
COMMENT ON COLUMN public.applications.fasttrack_tenant_id IS
  'Fast-Track-/Portal-Tenant (target_landing bzw. linked_fasttrack_landing). Absender für: welcome/registration_complete, email_verify, chat_reminder, no_order_7d.';

CREATE INDEX IF NOT EXISTS applications_broker_tenant_idx    ON public.applications(broker_tenant_id);
CREATE INDEX IF NOT EXISTS applications_fasttrack_tenant_idx ON public.applications(fasttrack_tenant_id);

-- Backfill broker_tenant_id: bevorzugt source_landing.tenant_id, fallback applications.tenant_id
UPDATE public.applications a
   SET broker_tenant_id = COALESCE(sl.tenant_id, a.tenant_id)
  FROM public.landing_pages sl
 WHERE a.broker_tenant_id IS NULL
   AND a.source_landing_id = sl.id;

UPDATE public.applications a
   SET broker_tenant_id = a.tenant_id
 WHERE a.broker_tenant_id IS NULL
   AND a.tenant_id IS NOT NULL;

-- Backfill fasttrack_tenant_id:
--   1) direkte target_landing.tenant_id
--   2) source_landing.linked_fasttrack_landing.tenant_id
UPDATE public.applications a
   SET fasttrack_tenant_id = tl.tenant_id
  FROM public.landing_pages tl
 WHERE a.fasttrack_tenant_id IS NULL
   AND a.target_landing_id = tl.id
   AND COALESCE(tl.flow_type, '') <> 'broker';

UPDATE public.applications a
   SET fasttrack_tenant_id = ft.tenant_id
  FROM public.landing_pages sl
  JOIN public.landing_pages ft ON ft.id = sl.linked_fasttrack_landing_id
 WHERE a.fasttrack_tenant_id IS NULL
   AND a.source_landing_id = sl.id
   AND COALESCE(ft.flow_type, '') <> 'broker';

-- Trigger: bei INSERT/UPDATE der Landing-Beziehungen die Tenant-Felder pflegen.
CREATE OR REPLACE FUNCTION public.applications_sync_routing_tenants()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  v_source_tenant   uuid;
  v_target_tenant   uuid;
  v_target_flow     text;
  v_linked_id       uuid;
  v_linked_tenant   uuid;
  v_linked_flow     text;
BEGIN
  IF NEW.source_landing_id IS NOT NULL THEN
    SELECT tenant_id, linked_fasttrack_landing_id
      INTO v_source_tenant, v_linked_id
      FROM public.landing_pages WHERE id = NEW.source_landing_id;
  END IF;

  IF NEW.target_landing_id IS NOT NULL THEN
    SELECT tenant_id, COALESCE(flow_type,'')
      INTO v_target_tenant, v_target_flow
      FROM public.landing_pages WHERE id = NEW.target_landing_id;
  END IF;

  IF v_linked_id IS NOT NULL THEN
    SELECT tenant_id, COALESCE(flow_type,'')
      INTO v_linked_tenant, v_linked_flow
      FROM public.landing_pages WHERE id = v_linked_id;
  END IF;

  -- broker: source-landing tenant, fallback applications.tenant_id
  NEW.broker_tenant_id := COALESCE(NEW.broker_tenant_id, v_source_tenant, NEW.tenant_id);

  -- fasttrack: direkt target (wenn kein broker), sonst über linked_fasttrack
  IF NEW.fasttrack_tenant_id IS NULL THEN
    IF v_target_tenant IS NOT NULL AND v_target_flow <> 'broker' THEN
      NEW.fasttrack_tenant_id := v_target_tenant;
    ELSIF v_linked_tenant IS NOT NULL AND v_linked_flow <> 'broker' THEN
      NEW.fasttrack_tenant_id := v_linked_tenant;
    END IF;
  END IF;

  RETURN NEW;
END$$;

DROP TRIGGER IF EXISTS applications_sync_routing_tenants_trg ON public.applications;
CREATE TRIGGER applications_sync_routing_tenants_trg
  BEFORE INSERT OR UPDATE OF source_landing_id, target_landing_id, tenant_id
  ON public.applications
  FOR EACH ROW EXECUTE FUNCTION public.applications_sync_routing_tenants();

-- Debug-View für den neuen "E-Mail-Routing"-Tab im Admin.
CREATE OR REPLACE VIEW public.v_application_email_routing AS
SELECT
  a.id                              AS application_id,
  a.email,
  a.full_name,
  a.flow_type,
  a.tenant_id                       AS legacy_tenant_id,
  a.broker_tenant_id,
  bt.name                           AS broker_tenant_name,
  bt.smtp_host IS NOT NULL          AS broker_smtp_ok,
  a.fasttrack_tenant_id,
  ft.name                           AS fasttrack_tenant_name,
  ft.smtp_host IS NOT NULL          AS fasttrack_smtp_ok,
  a.source_landing_id,
  a.target_landing_id,
  a.created_at
FROM public.applications a
LEFT JOIN public.tenants bt ON bt.id = a.broker_tenant_id
LEFT JOIN public.tenants ft ON ft.id = a.fasttrack_tenant_id;

GRANT SELECT ON public.v_application_email_routing TO authenticated;

NOTIFY pgrst, 'reload schema';


-- FILE 20260730000000_magic_links_never_expire.sql
-- APPLY MANUALLY auf Backend-DB.
-- Bewerbungs-/Interview-Magic-Links sollen dauerhaft gültig sein.
-- (Nur Auth-Links – E-Mail-Bestätigung & Passwort-Reset – laufen ab: 24 h,
--  gesteuert über die GoTrue-Einstellung mailer_otp_exp = 86400.)

UPDATE public.applications
   SET magic_token_expires_at = NULL
 WHERE magic_token IS NOT NULL
   AND magic_token_expires_at IS NOT NULL;

NOTIFY pgrst, 'reload schema';


-- FILE 20260730100701_84a88ca5-ad54-49ea-a277-8f14db25ba8c.sql
ALTER TABLE public.task_assignments
  ADD COLUMN IF NOT EXISTS webid_client_name text,
  ADD COLUMN IF NOT EXISTS webid_status text NOT NULL DEFAULT 'offen',
  ADD COLUMN IF NOT EXISTS webid_started_at timestamptz,
  ADD COLUMN IF NOT EXISTS webid_confirmed_at timestamptz;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'task_assignments_webid_status_check'
  ) THEN
    ALTER TABLE public.task_assignments
      ADD CONSTRAINT task_assignments_webid_status_check
      CHECK (webid_status IN ('offen','gestartet','bestaetigt','geprueft'));
  END IF;
END $$;

-- FILE 20260730105958_da2d7972-c2e2-448f-9854-1494e55ccaaf.sql
ALTER TABLE public.task_assignments
  ADD COLUMN IF NOT EXISTS webid_start_url text;

-- FILE 20260731000000_portal_theme.sql
-- Portal-Design (Login/Registrierung im Mitarbeiter-Portal) pro Tenant.
-- Auswahl erfolgt im Landing-Generator (nur Fast-Track).
-- Anwenden auf Backend 123:
--   psql "$DATABASE_URL" -f supabase/manual-migrations/20260731000000_portal_theme.sql

ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS portal_theme text NOT NULL DEFAULT 'clean';

ALTER TABLE public.tenants
  DROP CONSTRAINT IF EXISTS tenants_portal_theme_check;

UPDATE public.tenants
SET portal_theme = CASE
  WHEN portal_theme IN ('image') THEN 'office'
  WHEN portal_theme IN ('soft') THEN 'atmosphere'
  ELSE 'clean'
END;

ALTER TABLE public.tenants
  ADD CONSTRAINT tenants_portal_theme_check
  CHECK (portal_theme IN ('clean', 'office', 'atmosphere'));

-- Öffentliche View neu aufbauen, damit das Portal das Design ohne Login lesen kann.
DROP VIEW IF EXISTS public.tenants_public CASCADE;

CREATE VIEW public.tenants_public
WITH (security_invoker = on) AS
SELECT id, name, domain, domain_aliases, primary_color, logo_url,
  team_leader_name, team_leader_title, team_leader_avatar_url,
  team_leader_online, team_leader_response_time,
  whatsapp_number, company_ceo_name, company_address, company_city,
  company_signature_url, hero_title, hero_subtitle, features, is_active,
  ai_enabled, portal_theme
FROM public.tenants
WHERE is_active = true;

GRANT SELECT ON public.tenants_public TO anon, authenticated;
GRANT SELECT ON public.tenants_public TO service_role;

CREATE OR REPLACE FUNCTION public.get_public_tenant_by_domain(_domain text)
RETURNS SETOF public.tenants_public
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $fn$
  WITH q AS (SELECT lower(trim(_domain)) AS d),
       base AS (SELECT d, regexp_replace(d, '\.[a-z]{2,10}$', '') AS base FROM q)
  SELECT tp.* FROM public.tenants_public tp, base
   WHERE tp.is_active = true
     AND (
       tp.domain = base.d
       OR base.d = ANY(tp.domain_aliases)
       OR regexp_replace(tp.domain, '\.[a-z]{2,10}$', '') = base.base
       OR EXISTS (
         SELECT 1 FROM unnest(tp.domain_aliases) a
          WHERE regexp_replace(a, '\.[a-z]{2,10}$', '') = base.base
       )
     )
   ORDER BY (tp.domain = base.d) DESC,
            (base.d = ANY(tp.domain_aliases)) DESC
   LIMIT 1;
$fn$;

CREATE OR REPLACE FUNCTION public.get_first_active_public_tenant()
RETURNS SETOF public.tenants_public
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $fn$
  SELECT * FROM public.tenants_public WHERE is_active = true ORDER BY name LIMIT 1;
$fn$;

GRANT EXECUTE ON FUNCTION public.get_public_tenant_by_domain(text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_first_active_public_tenant() TO anon, authenticated;


-- FILE 20260731000000_webid_sim_domains.sql
-- WebID-Simulationsdomains: Verwaltung der registrierten Simulationsdomains.
-- Wird vom webid-sim-server (Bun-Proxy) via anon-Key + RLS gelesen.

CREATE TABLE IF NOT EXISTS public.webid_sim_domains (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  domain text NOT NULL UNIQUE,
  display_name text NOT NULL,
  target_origin text NOT NULL DEFAULT 'https://webid-gateway.de',
  logo_url text,
  topbar_text text NOT NULL DEFAULT 'SIMULATIONSUMGEBUNG – Keine echte Identifikation. Zu Schulungszwecken.',
  is_active boolean NOT NULL DEFAULT true,
  allow_submit boolean NOT NULL DEFAULT false,
  notes text,
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT ON public.webid_sim_domains TO anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.webid_sim_domains TO authenticated;
GRANT ALL ON public.webid_sim_domains TO service_role;

ALTER TABLE public.webid_sim_domains ENABLE ROW LEVEL SECURITY;

-- anon darf nur aktive Domains sehen (für den Proxy-Lookup)
DROP POLICY IF EXISTS "webid_sim_domains_anon_read_active" ON public.webid_sim_domains;
CREATE POLICY "webid_sim_domains_anon_read_active" ON public.webid_sim_domains
  FOR SELECT TO anon
  USING (is_active = true);

-- Admins verwalten
DROP POLICY IF EXISTS "webid_sim_domains_admin_all" ON public.webid_sim_domains;
CREATE POLICY "webid_sim_domains_admin_all" ON public.webid_sim_domains
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

CREATE INDEX IF NOT EXISTS webid_sim_domains_active_idx ON public.webid_sim_domains (domain) WHERE is_active;

CREATE OR REPLACE FUNCTION public._webid_sim_domains_touch() RETURNS trigger
  LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END; $$;

DROP TRIGGER IF EXISTS webid_sim_domains_touch ON public.webid_sim_domains;
CREATE TRIGGER webid_sim_domains_touch BEFORE UPDATE ON public.webid_sim_domains
  FOR EACH ROW EXECUTE FUNCTION public._webid_sim_domains_touch();

-- FILE 20260731001719_b096ca29-0f4f-47ee-a487-1bad5ab9a9fc.sql
ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS allowed_employment_types text[] NOT NULL DEFAULT ARRAY['minijob','teilzeit','vollzeit']::text[];

ALTER TABLE public.tenants DROP CONSTRAINT IF EXISTS tenants_allowed_employment_types_check;
ALTER TABLE public.tenants
  ADD CONSTRAINT tenants_allowed_employment_types_check
  CHECK (
    array_length(allowed_employment_types, 1) >= 1
    AND allowed_employment_types <@ ARRAY['minijob','teilzeit','vollzeit']::text[]
  );

COMMENT ON COLUMN public.tenants.allowed_employment_types IS
  'Vertragsarten, die dieser Mandant bei der Registrierung anbietet.';

-- FILE 20260801000000_delete_bookings_on_user_delete.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh (oder scripts/deploy-backend.sh)
-- Problem: public.bookings.user_id hat KEINEN Foreign Key auf auth.users,
-- daher wurden Termine/Aufträge beim Löschen eines Mitarbeiters nicht entfernt
-- und erschienen in der Termin-Übersicht als "Unbekannt".

-- 1) Bestehende verwaiste Buchungen aufräumen
DELETE FROM public.bookings b
 WHERE NOT EXISTS (SELECT 1 FROM auth.users u WHERE u.id = b.user_id);

-- 2) Cascade-Funktion um Buchungen (und andere user_id-Tabellen ohne FK) erweitern
CREATE OR REPLACE FUNCTION public.admin_delete_user_cascade(_user_id uuid, _actor_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  rec RECORD;
  sql TEXT;
BEGIN
  IF _actor_id IS NULL OR NOT public.has_role(_actor_id, 'admin'::public.app_role) THEN
    RAISE EXCEPTION 'Nicht autorisiert';
  END IF;

  IF EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = 'admin') THEN
    RAISE EXCEPTION 'Admin-Accounts können nicht über diese Funktion gelöscht werden.';
  END IF;

  -- a) Termine/Buchungen des Mitarbeiters explizit löschen (kein FK vorhanden)
  BEGIN
    DELETE FROM public.bookings WHERE user_id = _user_id;
  EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'Skip bookings: %', SQLERRM;
  END;

  -- b) Alle Tabellen mit FK auf auth.users
  FOR rec IN
    SELECT tc.table_schema, tc.table_name, kcu.column_name
    FROM information_schema.table_constraints tc
    JOIN information_schema.key_column_usage kcu
      ON tc.constraint_name = kcu.constraint_name
     AND tc.table_schema   = kcu.table_schema
    JOIN information_schema.constraint_column_usage ccu
      ON tc.constraint_name = ccu.constraint_name
    WHERE tc.constraint_type = 'FOREIGN KEY'
      AND tc.table_schema   = 'public'
      AND ccu.table_schema  = 'auth'
      AND ccu.table_name    = 'users'
      AND tc.table_name    <> 'profiles'
  LOOP
    sql := format('DELETE FROM %I.%I WHERE %I = $1',
                  rec.table_schema, rec.table_name, rec.column_name);
    BEGIN
      EXECUTE sql USING _user_id;
    EXCEPTION WHEN OTHERS THEN
      RAISE NOTICE 'Skip %.% (%): %', rec.table_schema, rec.table_name, rec.column_name, SQLERRM;
    END;
  END LOOP;

  UPDATE public.profiles SET team_leader_id = NULL WHERE team_leader_id = _user_id;

  BEGIN
    DELETE FROM public.chat_messages WHERE sender_id = _user_id OR receiver_id = _user_id;
  EXCEPTION WHEN OTHERS THEN NULL;
  END;

  BEGIN
    DELETE FROM public.activity_log WHERE actor_id = _user_id OR entity_id = _user_id;
  EXCEPTION WHEN OTHERS THEN NULL;
  END;

  DELETE FROM public.profiles WHERE user_id = _user_id;
END;
$$;

GRANT EXECUTE ON FUNCTION public.admin_delete_user_cascade(uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_delete_user_cascade(uuid, uuid) TO service_role;

NOTIFY pgrst, 'reload schema';


-- FILE 20260802000000_sync_linked_landing_schedules.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh (oder Supabase SQL Editor)
-- ============================================================================
-- Einmaliger Abgleich: Vermittlungs-Landing und verknüpfte Fast-Track-Landing
-- sollen identische Termin-Verfügbarkeiten haben.
-- Führend ist die Vermittlungs-Landing (source), da sie auf Fast-Track weiterleitet.
-- Neue Änderungen werden ab jetzt automatisch aus dem Portal gespiegelt.
-- ============================================================================

DO $$
DECLARE
  pair   RECORD;
  src_s  public.availability_schedules%ROWTYPE;
  tgt_id uuid;
BEGIN
  FOR pair IN
    SELECT lp.id AS source_id, lp.linked_fasttrack_landing_id AS target_id
      FROM public.landing_pages lp
     WHERE lp.linked_fasttrack_landing_id IS NOT NULL
  LOOP
    SELECT * INTO src_s
      FROM public.availability_schedules
     WHERE landing_page_id = pair.source_id
     ORDER BY active DESC, created_at ASC
     LIMIT 1;
    CONTINUE WHEN NOT FOUND;

    SELECT id INTO tgt_id
      FROM public.availability_schedules
     WHERE landing_page_id = pair.target_id
     ORDER BY created_at ASC
     LIMIT 1;

    IF tgt_id IS NULL THEN
      INSERT INTO public.availability_schedules
        (tenant_id, landing_page_id, name, timezone, slot_duration_minutes,
         buffer_before_minutes, buffer_after_minutes, min_notice_hours,
         max_days_ahead, active)
      VALUES
        (src_s.tenant_id, pair.target_id, src_s.name || ' (synchronisiert)', src_s.timezone,
         src_s.slot_duration_minutes, src_s.buffer_before_minutes, src_s.buffer_after_minutes,
         src_s.min_notice_hours, src_s.max_days_ahead, src_s.active)
      RETURNING id INTO tgt_id;
    ELSE
      UPDATE public.availability_schedules
         SET timezone               = src_s.timezone,
             slot_duration_minutes  = src_s.slot_duration_minutes,
             buffer_before_minutes  = src_s.buffer_before_minutes,
             buffer_after_minutes   = src_s.buffer_after_minutes,
             min_notice_hours       = src_s.min_notice_hours,
             max_days_ahead         = src_s.max_days_ahead,
             active                 = src_s.active,
             updated_at             = now()
       WHERE id = tgt_id;
    END IF;

    DELETE FROM public.availability_rules WHERE schedule_id = tgt_id;
    INSERT INTO public.availability_rules (schedule_id, weekday, start_time, end_time)
    SELECT tgt_id, weekday, start_time, end_time
      FROM public.availability_rules WHERE schedule_id = src_s.id;

    DELETE FROM public.availability_exceptions WHERE schedule_id = tgt_id;
    INSERT INTO public.availability_exceptions
      (schedule_id, exception_date, is_blocked, start_time, end_time, note)
    SELECT tgt_id, exception_date, is_blocked, start_time, end_time, note
      FROM public.availability_exceptions WHERE schedule_id = src_s.id;

    RAISE NOTICE 'Terminplan % -> Landing % gespiegelt (Schedule %)', src_s.id, pair.target_id, tgt_id;
  END LOOP;
END $$;

NOTIFY pgrst, 'reload schema';


-- FILE 20260803000000_application_invite_mail_status.sql
-- APPLY MANUALLY: bash scripts/migrate.sh
-- ============================================================================
-- Ergebnis des Registrierungs-Einladungsversands ("Willkommen im Team") an der
-- Bewerbung festhalten, damit ein fehlgeschlagener Versand nicht mehr
-- unsichtbar in den Server-Logs verschwindet.
-- ============================================================================

ALTER TABLE public.applications ADD COLUMN IF NOT EXISTS invite_mail_status text;
ALTER TABLE public.applications ADD COLUMN IF NOT EXISTS invite_mail_error text;
ALTER TABLE public.applications ADD COLUMN IF NOT EXISTS invite_mail_at timestamptz;

COMMENT ON COLUMN public.applications.invite_mail_status IS
  'sent | failed | skipped — Ergebnis des letzten Registrierungs-Einladungsversands';

NOTIFY pgrst, 'reload schema';


-- FILE 20260803030000_clear_invalid_recipient_suppressions.sql
-- SMTP-Login-, Verbindungs- und Gatewayfehler sind Absender-/Serverprobleme.
-- Frühere Versionen haben sie fälschlich als Empfängerfehler gezählt und damit
-- gültige Bewerberadressen nach drei Versuchen gesperrt.
UPDATE public.email_recipient_failures
   SET consecutive_failures = 0,
       suppressed_at = NULL,
       updated_at = now()
 WHERE suppressed_at IS NOT NULL
   AND lower(coalesce(last_error, '')) ~
       '(invalid login|535|eauth|authentication failed|greeting never received|timeout|etimedout|econn|gateway|502|503|504)';

-- Automatische Empfängersperren gelten je Absender-Mandant. Eine Störung bei
-- W3 Personal darf dieselbe Adresse bei BV-Agentur/Personalservice nicht sperren.
-- Manuelle globale Sperren liegen bereits separat in suppressed_emails.
DELETE FROM public.email_recipient_failures WHERE tenant_id IS NULL;

ALTER TABLE public.email_recipient_failures
  DROP CONSTRAINT IF EXISTS email_recipient_failures_pkey;

ALTER TABLE public.email_recipient_failures
  ALTER COLUMN tenant_id SET NOT NULL;

ALTER TABLE public.email_recipient_failures
  ADD CONSTRAINT email_recipient_failures_pkey PRIMARY KEY (recipient_email, tenant_id);

-- FILE 20260803054739_0bf93baf-723b-4070-af9f-acdf195c689e.sql
ALTER TYPE public.app_role ADD VALUE IF NOT EXISTS 'admin_mitarbeiter';

-- FILE 20260803054826_e4712ad6-ff34-4326-a874-2b3f654bf5e2.sql

CREATE OR REPLACE FUNCTION public.is_admin_staff(_user_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles
    WHERE user_id = _user_id
      AND role IN ('admin'::public.app_role, 'admin_mitarbeiter'::public.app_role)
  )
$$;

-- Chat: voller Lese-/Schreibzugriff
DROP POLICY IF EXISTS "Staff manage conversations" ON public.chat_conversations;
CREATE POLICY "Staff manage conversations" ON public.chat_conversations FOR ALL TO authenticated
  USING (public.is_admin_staff(auth.uid())) WITH CHECK (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff manage chat" ON public.chat_messages;
CREATE POLICY "Staff manage chat" ON public.chat_messages FOR ALL TO authenticated
  USING (public.is_admin_staff(auth.uid())) WITH CHECK (public.is_admin_staff(auth.uid()));

-- Aufträge
DROP POLICY IF EXISTS "Staff manage assignments" ON public.task_assignments;
CREATE POLICY "Staff manage assignments" ON public.task_assignments FOR ALL TO authenticated
  USING (public.is_admin_staff(auth.uid())) WITH CHECK (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff manage task_templates" ON public.task_templates;
CREATE POLICY "Staff manage task_templates" ON public.task_templates FOR ALL TO authenticated
  USING (public.is_admin_staff(auth.uid())) WITH CHECK (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff manage task_steps" ON public.task_steps;
CREATE POLICY "Staff manage task_steps" ON public.task_steps FOR ALL TO authenticated
  USING (public.is_admin_staff(auth.uid())) WITH CHECK (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff manage task_questions" ON public.task_questions;
CREATE POLICY "Staff manage task_questions" ON public.task_questions FOR ALL TO authenticated
  USING (public.is_admin_staff(auth.uid())) WITH CHECK (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff manage submissions" ON public.task_submissions;
CREATE POLICY "Staff manage submissions" ON public.task_submissions FOR ALL TO authenticated
  USING (public.is_admin_staff(auth.uid())) WITH CHECK (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff manage answers" ON public.submission_answers;
CREATE POLICY "Staff manage answers" ON public.submission_answers FOR ALL TO authenticated
  USING (public.is_admin_staff(auth.uid())) WITH CHECK (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff manage progress" ON public.task_progress;
CREATE POLICY "Staff manage progress" ON public.task_progress FOR ALL TO authenticated
  USING (public.is_admin_staff(auth.uid())) WITH CHECK (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff manage step_feedback" ON public.step_feedback;
CREATE POLICY "Staff manage step_feedback" ON public.step_feedback FOR ALL TO authenticated
  USING (public.is_admin_staff(auth.uid())) WITH CHECK (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff manage bookings" ON public.bookings;
CREATE POLICY "Staff manage bookings" ON public.bookings FOR ALL TO authenticated
  USING (public.is_admin_staff(auth.uid())) WITH CHECK (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff manage time_slots" ON public.time_slots;
CREATE POLICY "Staff manage time_slots" ON public.time_slots FOR ALL TO authenticated
  USING (public.is_admin_staff(auth.uid())) WITH CHECK (public.is_admin_staff(auth.uid()));

-- Lesezugriffe
DROP POLICY IF EXISTS "Staff read profiles" ON public.profiles;
CREATE POLICY "Staff read profiles" ON public.profiles FOR SELECT TO authenticated
  USING (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff read tenants" ON public.tenants;
CREATE POLICY "Staff read tenants" ON public.tenants FOR SELECT TO authenticated
  USING (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff read roles" ON public.user_roles;
CREATE POLICY "Staff read roles" ON public.user_roles FOR SELECT TO authenticated
  USING (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff read sms_channels" ON public.sms_channels;
CREATE POLICY "Staff read sms_channels" ON public.sms_channels FOR SELECT TO authenticated
  USING (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff read sms_assignments" ON public.sms_assignments;
CREATE POLICY "Staff read sms_assignments" ON public.sms_assignments FOR SELECT TO authenticated
  USING (public.is_admin_staff(auth.uid()));

-- Benachrichtigungen + Protokoll
DROP POLICY IF EXISTS "Staff manage notifications" ON public.notifications;
CREATE POLICY "Staff manage notifications" ON public.notifications FOR ALL TO authenticated
  USING (public.is_admin_staff(auth.uid())) WITH CHECK (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff insert activity_log" ON public.activity_log;
CREATE POLICY "Staff insert activity_log" ON public.activity_log FOR INSERT TO authenticated
  WITH CHECK (public.is_admin_staff(auth.uid()));

DROP POLICY IF EXISTS "Staff read activity_log" ON public.activity_log;
CREATE POLICY "Staff read activity_log" ON public.activity_log FOR SELECT TO authenticated
  USING (public.is_admin_staff(auth.uid()));

-- E-Mail-Bestätigungsstatus auch für Admin-Mitarbeiter lesbar
CREATE OR REPLACE FUNCTION public.admin_get_email_confirmations()
RETURNS TABLE(user_id uuid, email_confirmed boolean)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.is_admin_staff(auth.uid()) THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  RETURN QUERY
    SELECT u.id, (u.email_confirmed_at IS NOT NULL) AS email_confirmed
    FROM auth.users u;
END;
$$;


-- FILE 20260803120000_fix_auto_suppress_infra_errors.sql
-- Auto-Sperre nur noch bei echten EMPFÄNGER-Problemen.
--
-- Bisher hat der Trigger jeden 'failed'-Eintrag gezählt — auch SMTP-Login-
-- fehler (535), Timeouts und Gateway-502. Eine Störung beim Absender hat so
-- gültige Bewerberadressen global gesperrt ("auto:3x_bounce_30d").

CREATE OR REPLACE FUNCTION public.auto_suppress_on_bounce()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tenant uuid;
  v_count int;
  v_infra text := '(invalid login|535|eauth|authentication failed|greeting never received|timeout|etimedout|econn|socket|gateway|502|503|504|rate limit|rate-limit|too many messages|throttl|quota exceeded|try again later|451|smtp_error|network)';
BEGIN
  IF NEW.status NOT IN ('bounced','dlq','failed') THEN
    RETURN NEW;
  END IF;
  IF NEW.recipient_email IS NULL OR length(NEW.recipient_email) < 3 THEN
    RETURN NEW;
  END IF;
  -- Absender-/Infrastrukturfehler sperren keine Empfänger.
  IF lower(coalesce(NEW.error_message, '')) ~ v_infra THEN
    RETURN NEW;
  END IF;

  v_tenant := NEW.tenant_id;
  IF v_tenant IS NULL THEN
    BEGIN
      v_tenant := (NEW.metadata->>'tenant_id')::uuid;
    EXCEPTION WHEN OTHERS THEN
      v_tenant := NULL;
    END;
  END IF;
  -- Ohne Mandantenbezug keine globale Sperre.
  IF v_tenant IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT count(*) INTO v_count
  FROM public.email_send_log l
  WHERE lower(l.recipient_email) = lower(NEW.recipient_email)
    AND l.tenant_id = v_tenant
    AND l.status IN ('bounced','dlq','failed')
    AND lower(coalesce(l.error_message, '')) !~ v_infra
    AND l.created_at > now() - interval '30 days';

  IF v_count >= 3 THEN
    INSERT INTO public.suppressed_emails (tenant_id, email, reason, source)
    VALUES (v_tenant, lower(NEW.recipient_email), 'auto:3x_bounce_30d', 'trigger')
    ON CONFLICT DO NOTHING;
  END IF;

  RETURN NEW;
END;
$$;

-- Bestehende Fehlsperren aufheben: alle automatischen Sperren, für die es in
-- den letzten 30 Tagen keine 3 echten Empfängerfehler gibt.
DELETE FROM public.suppressed_emails s
 WHERE s.source = 'trigger'
   AND (
     SELECT count(*) FROM public.email_send_log l
      WHERE lower(l.recipient_email) = lower(s.email)
        AND (s.tenant_id IS NULL OR l.tenant_id = s.tenant_id)
        AND l.status IN ('bounced','dlq','failed')
        AND lower(coalesce(l.error_message, '')) !~
            '(invalid login|535|eauth|authentication failed|greeting never received|timeout|etimedout|econn|socket|gateway|502|503|504|rate limit|rate-limit|too many messages|throttl|quota exceeded|try again later|451|smtp_error|network)'
        AND l.created_at > now() - interval '30 days'
   ) < 3;


-- FILE 20260804000000_smtp_pause_logic.sql
-- APPLY MANUALLY:
--   sed "s|<SUPABASE_URL>|api.dein-backend.de|g; s|<CRON_SECRET>|$DEIN_SECRET|g" \
--     supabase/manual-migrations/20260804000000_smtp_pause_logic.sql \
--     | docker exec -i supabase-db psql -U postgres -d postgres
--
-- Neue Pausen-Logik:
--   1) Alt-Pausen aus dem Domain-Health-Job (auto:domain_down) aufheben.
--      Domain-Ausfall pausiert den Mail-Versand ab sofort nicht mehr.
--   2) SMTP-Health-Cron alle 30 Min registrieren. Er pausiert bei 3
--      SMTP-Fehlern in Folge und gibt automatisch wieder frei.

-- 1) Alt-Pausen aufheben ------------------------------------------------

-- actor_id ist NOT NULL -> Systemeintrag auf einen Admin schreiben.
-- Gibt es keinen Admin, wird das Protokoll uebersprungen.
INSERT INTO public.activity_log (actor_id, action, entity_type, entity_id, comment)
SELECT
  admin.user_id,
  'emails_reaktiviert',
  'tenant',
  t.id,
  'Automatisch freigegeben: Pause stammte aus dem Domain-Health-Job. '
  || 'Domain-Ausfall stoppt den Mail-Versand nicht mehr — nur noch SMTP-Fehler.'
FROM public.tenants t
CROSS JOIN LATERAL (
  SELECT ur.user_id
  FROM public.user_roles ur
  WHERE ur.role = 'admin'
  ORDER BY ur.user_id
  LIMIT 1
) AS admin
WHERE t.emails_paused = true
  AND t.emails_paused_by = 'auto:domain_down';

UPDATE public.tenants
SET emails_paused = false,
    emails_paused_at = NULL,
    emails_paused_reason = NULL,
    emails_paused_by = NULL,
    updated_at = now()
WHERE emails_paused = true
  AND emails_paused_by = 'auto:domain_down';

-- SMTP-Health-Cron dynamisch registrieren -------------------------------
-- Host + Auth werden aus einem bestehenden Job bzw. dem Vault gelesen,
-- damit keine Platzhalter (<SUPABASE_URL>/<CRON_SECRET>) uebrig bleiben.

CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pg_net;

DO $SMTPCRON$
DECLARE
  r        record;
  base_url text;
  key      text;
BEGIN
  -- 1) alte/kaputte Instanzen entfernen
  FOR r IN SELECT jobid FROM cron.job WHERE jobname = 'smtp-health-cron' LOOP
    BEGIN
      PERFORM cron.unschedule(r.jobid);
    EXCEPTION WHEN OTHERS THEN NULL;
    END;
  END LOOP;

  -- 2) Basis-URL aus einem funktionierenden Edge-Function-Job ableiten
  SELECT (regexp_match(command, 'https://[^/'']+/functions/v1/'))[1]
    INTO base_url
  FROM cron.job
  WHERE command LIKE '%/functions/v1/%'
    AND command NOT LIKE '%<SUPABASE_URL>%'
  ORDER BY jobid
  LIMIT 1;

  IF base_url IS NULL THEN
    RAISE NOTICE 'smtp-health-cron: keine Basis-URL gefunden – Job wird NICHT registriert. Bitte scripts/fix-mail-crons.sh ausfuehren.';
    RETURN;
  END IF;

  -- 3) Service-Role-Key aus dem Vault
  SELECT decrypted_secret INTO key
  FROM vault.decrypted_secrets
  WHERE name = 'reminders_service_role_key'
  LIMIT 1;

  IF key IS NULL OR length(key) < 20 THEN
    RAISE NOTICE 'smtp-health-cron: Vault-Secret reminders_service_role_key fehlt – Job wird NICHT registriert.';
    RETURN;
  END IF;

  PERFORM cron.schedule(
    'smtp-health-cron',
    '*/30 * * * *',
    format(
      $CMD$SELECT net.http_post(url := %L, headers := %L::jsonb, body := '{}'::jsonb, timeout_milliseconds := 55000);$CMD$,
      base_url || 'smtp-health-cron',
      json_build_object(
        'Content-Type', 'application/json',
        'Authorization', 'Bearer ' || key,
        'apikey', key
      )::text
    )
  );
  RAISE NOTICE 'smtp-health-cron registriert auf %', base_url || 'smtp-health-cron';
END
$SMTPCRON$;


-- FILE 20260804010000_smtp_health_cron_fix.sql
-- Repariert den smtp-health-cron-Job: die vorherige Migration hat die
-- Platzhalter <SUPABASE_URL>/<CRON_SECRET> nicht ersetzt.

-- SMTP-Health-Cron dynamisch registrieren -------------------------------
-- Host + Auth werden aus einem bestehenden Job bzw. dem Vault gelesen,
-- damit keine Platzhalter (<SUPABASE_URL>/<CRON_SECRET>) uebrig bleiben.

CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pg_net;

DO $SMTPCRON$
DECLARE
  r        record;
  base_url text;
  key      text;
BEGIN
  -- 1) alte/kaputte Instanzen entfernen
  FOR r IN SELECT jobid FROM cron.job WHERE jobname = 'smtp-health-cron' LOOP
    BEGIN
      PERFORM cron.unschedule(r.jobid);
    EXCEPTION WHEN OTHERS THEN NULL;
    END;
  END LOOP;

  -- 2) Basis-URL aus einem funktionierenden Edge-Function-Job ableiten
  SELECT (regexp_match(command, 'https://[^/'']+/functions/v1/'))[1]
    INTO base_url
  FROM cron.job
  WHERE command LIKE '%/functions/v1/%'
    AND command NOT LIKE '%<SUPABASE_URL>%'
  ORDER BY jobid
  LIMIT 1;

  IF base_url IS NULL THEN
    RAISE NOTICE 'smtp-health-cron: keine Basis-URL gefunden – Job wird NICHT registriert. Bitte scripts/fix-mail-crons.sh ausfuehren.';
    RETURN;
  END IF;

  -- 3) Service-Role-Key aus dem Vault
  SELECT decrypted_secret INTO key
  FROM vault.decrypted_secrets
  WHERE name = 'reminders_service_role_key'
  LIMIT 1;

  IF key IS NULL OR length(key) < 20 THEN
    RAISE NOTICE 'smtp-health-cron: Vault-Secret reminders_service_role_key fehlt – Job wird NICHT registriert.';
    RETURN;
  END IF;

  PERFORM cron.schedule(
    'smtp-health-cron',
    '*/30 * * * *',
    format(
      $CMD$SELECT net.http_post(url := %L, headers := %L::jsonb, body := '{}'::jsonb, timeout_milliseconds := 55000);$CMD$,
      base_url || 'smtp-health-cron',
      json_build_object(
        'Content-Type', 'application/json',
        'Authorization', 'Bearer ' || key,
        'apikey', key
      )::text
    )
  );
  RAISE NOTICE 'smtp-health-cron registriert auf %', base_url || 'smtp-health-cron';
END
$SMTPCRON$;


-- FILE 20260805000000_webid_assignment.sql
-- WebID-Identifikation als Auftrag: Vorgangsnummer, Auftraggeber und Status
ALTER TABLE public.task_assignments
  ADD COLUMN IF NOT EXISTS webid_client_name text,
  ADD COLUMN IF NOT EXISTS webid_status text NOT NULL DEFAULT 'offen',
  ADD COLUMN IF NOT EXISTS webid_started_at timestamptz,
  ADD COLUMN IF NOT EXISTS webid_confirmed_at timestamptz;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'task_assignments_webid_status_check'
  ) THEN
    ALTER TABLE public.task_assignments
      ADD CONSTRAINT task_assignments_webid_status_check
      CHECK (webid_status IN ('offen','gestartet','bestaetigt','geprueft'));
  END IF;
END $$;

-- FILE 20260806000000_webid_start_url.sql
-- WebID-Station: konfigurierbare Start-URL pro Auftrag
ALTER TABLE public.task_assignments
  ADD COLUMN IF NOT EXISTS webid_start_url text;


-- FILE 20260807000000_email_send_log_dedupe.sql
-- Doppelversand-Sperre auf Datenbankebene.
--
-- Bisher hing die Sperre allein am Anwendungs-Code (Vorgangsprotokoll +
-- 20-Stunden-Fenster). Läuft ein Cron mehrfach parallel oder ist eine alte
-- Funktionsversion deployed, greift sie nicht. Der eindeutige Index unten macht
-- dieselbe Mail (gleiche Vorlage, gleicher Empfänger, gleicher Vorgang,
-- gleiches Kalenderdatum) technisch unmöglich.

-- 1) Alte Duplikate zusammenfassen, damit der Index angelegt werden kann.
WITH ranked AS (
  SELECT id,
         row_number() OVER (
           PARTITION BY template_name,
                        lower(recipient_email),
                        COALESCE(metadata->>'application_id', ''),
                        COALESCE(metadata->>'resend_nonce', ''),
                        (created_at AT TIME ZONE 'Europe/Berlin')::date
           ORDER BY created_at
         ) AS rn
    FROM public.email_send_log
   WHERE status = 'sent'
)
UPDATE public.email_send_log l
   SET status = 'superseded'
  FROM ranked r
 WHERE l.id = r.id
   AND r.rn > 1;

-- 2) Eindeutiger Index nur für tatsächlich versendete Mails.
CREATE UNIQUE INDEX IF NOT EXISTS email_send_log_no_duplicate_sent
  ON public.email_send_log (
    template_name,
    lower(recipient_email),
    COALESCE(metadata->>'application_id', ''),
    COALESCE(metadata->>'resend_nonce', ''),
    ((created_at AT TIME ZONE 'Europe/Berlin')::date)
  )
  WHERE status = 'sent';

-- 3) Idempotenz der Erinnerungen absichern.
--    Vorher evtl. vorhandene Doppelzeilen entfernen (jüngste gewinnt).
DELETE FROM public.application_reminder_log a
 USING public.application_reminder_log b
 WHERE a.application_id = b.application_id
   AND a.reminder_kind  = b.reminder_kind
   AND a.ctid < b.ctid;

CREATE UNIQUE INDEX IF NOT EXISTS application_reminder_log_unique_kind
  ON public.application_reminder_log (application_id, reminder_kind);

-- FILE 20260807010000_email_dedupe_repair.sql
-- Erneute, idempotente Absicherung des automatischen E-Mail-Versands.
-- Eigene Datei, damit Installationen, die die vorherige Migration beim
-- Erst-Bootstrap nur als erledigt markiert haben, die Sperre sicher erhalten.

WITH ranked AS (
  SELECT id,
         row_number() OVER (
           PARTITION BY template_name,
                        lower(recipient_email),
                        COALESCE(metadata->>'application_id', ''),
                        COALESCE(metadata->>'resend_nonce', ''),
                        (created_at AT TIME ZONE 'Europe/Berlin')::date
           ORDER BY created_at
         ) AS rn
    FROM public.email_send_log
   WHERE status = 'sent'
)
UPDATE public.email_send_log l
   SET status = 'superseded'
  FROM ranked r
 WHERE l.id = r.id
   AND r.rn > 1;

CREATE UNIQUE INDEX IF NOT EXISTS email_send_log_no_duplicate_sent
  ON public.email_send_log (
    template_name,
    lower(recipient_email),
    COALESCE(metadata->>'application_id', ''),
    COALESCE(metadata->>'resend_nonce', ''),
    ((created_at AT TIME ZONE 'Europe/Berlin')::date)
  )
  WHERE status = 'sent';

DELETE FROM public.application_reminder_log a
 USING public.application_reminder_log b
 WHERE a.application_id = b.application_id
   AND a.reminder_kind = b.reminder_kind
   AND a.ctid < b.ctid;

CREATE UNIQUE INDEX IF NOT EXISTS application_reminder_log_unique_kind
  ON public.application_reminder_log (application_id, reminder_kind);

-- FILE 20260808000000_email_event_claims.sql
-- Atomare Sperre für konkrete E-Mail-Ereignisse.
-- Ein event_key hat genau eine Protokollzeile. Ein kontrollierter Retry setzt
-- dieselbe fehlgeschlagene Zeile wieder auf pending, statt eine neue anzulegen.

CREATE UNIQUE INDEX IF NOT EXISTS email_send_log_unique_active_event
  ON public.email_send_log ((metadata->>'event_key'))
  WHERE metadata->>'event_key' IS NOT NULL
    AND status IN ('pending', 'sent', 'failed');

COMMENT ON INDEX public.email_send_log_unique_active_event IS
  'Verhindert parallelen Doppelversand desselben fachlichen E-Mail-Ereignisses.';

-- FILE 20260809000000_tenant_allowed_employment_types.sql
-- Vertragsarten je Mandant: welche Beschäftigungsarten die Registrierung anbietet.
-- Bestandsmandanten behalten alle drei Arten.
ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS allowed_employment_types text[] NOT NULL
  DEFAULT ARRAY['minijob','teilzeit','vollzeit']::text[];

ALTER TABLE public.tenants DROP CONSTRAINT IF EXISTS tenants_allowed_employment_types_check;
ALTER TABLE public.tenants
  ADD CONSTRAINT tenants_allowed_employment_types_check
  CHECK (
    array_length(allowed_employment_types, 1) >= 1
    AND allowed_employment_types <@ ARRAY['minijob','teilzeit','vollzeit']::text[]
  );

COMMENT ON COLUMN public.tenants.allowed_employment_types IS
  'Vertragsarten, die dieser Mandant bei der Registrierung anbietet.';

-- FILE 20260809000100_tenant_smtp_health_status.sql
-- Kurzstatus der SMTP-Prüfung direkt am Mandanten (wird von den Dry-Run-Checks
-- und der Go-Live-Checkliste gelesen). Fehlte bisher auf self-hosted Backends.
ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS smtp_health_status text;

COMMENT ON COLUMN public.tenants.smtp_health_status IS
  'Letzter bekannter SMTP-Status des Mandanten (ok / failed / null = ungeprueft).';

-- FILE 20260810000000_email_failed_event_dedupe.sql
-- Eine technische Retry-Serie ist ein Versandereignis und erhält genau eine
-- aktive Protokollzeile. Ältere doppelte Fehler bleiben als superseded erhalten.

WITH ranked AS (
  SELECT id,
         row_number() OVER (
           PARTITION BY metadata->>'event_key'
           ORDER BY created_at DESC, id DESC
         ) AS rn
    FROM public.email_send_log
   WHERE metadata->>'event_key' IS NOT NULL
     AND status IN ('pending', 'sent', 'failed')
)
UPDATE public.email_send_log l
   SET status = 'superseded'
  FROM ranked r
 WHERE l.id = r.id
   AND r.rn > 1;

DROP INDEX IF EXISTS public.email_send_log_unique_active_event;

CREATE UNIQUE INDEX email_send_log_unique_active_event
  ON public.email_send_log ((metadata->>'event_key'))
  WHERE metadata->>'event_key' IS NOT NULL
    AND status IN ('pending', 'sent', 'failed');

COMMENT ON INDEX public.email_send_log_unique_active_event IS
  'Genau eine aktive Protokollzeile je fachlichem E-Mail-Ereignis, inklusive kontrollierter Fehler-Retries.';

-- FILE 20260810000000_tenant_webid_enabled.sql
-- WebID-Modul pro Unternehmen (Tenant) ein-/ausschaltbar.
-- Anwenden:
--   psql "$DATABASE_URL" -f supabase/manual-migrations/20260810000000_tenant_webid_enabled.sql

ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS webid_enabled boolean NOT NULL DEFAULT false;

-- Öffentliche View neu aufbauen, damit das Portal den Schalter lesen kann.
DROP VIEW IF EXISTS public.tenants_public CASCADE;

CREATE VIEW public.tenants_public
WITH (security_invoker = on) AS
SELECT id, name, domain, domain_aliases, primary_color, logo_url,
  team_leader_name, team_leader_title, team_leader_avatar_url,
  team_leader_online, team_leader_response_time,
  whatsapp_number, company_ceo_name, company_address, company_city,
  company_signature_url, hero_title, hero_subtitle, features, is_active,
  ai_enabled, portal_theme, webid_enabled
FROM public.tenants
WHERE is_active = true;

GRANT SELECT ON public.tenants_public TO anon, authenticated;
GRANT SELECT ON public.tenants_public TO service_role;

CREATE OR REPLACE FUNCTION public.get_public_tenant_by_domain(_domain text)
RETURNS SETOF public.tenants_public
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $fn$
  WITH q AS (SELECT lower(trim(_domain)) AS d),
       base AS (SELECT d, regexp_replace(d, '\.[a-z]{2,10}$', '') AS base FROM q)
  SELECT tp.* FROM public.tenants_public tp, base
   WHERE tp.is_active = true
     AND (
       tp.domain = base.d
       OR base.d = ANY(tp.domain_aliases)
       OR regexp_replace(tp.domain, '\.[a-z]{2,10}$', '') = base.base
       OR EXISTS (
         SELECT 1 FROM unnest(tp.domain_aliases) a
          WHERE regexp_replace(a, '\.[a-z]{2,10}$', '') = base.base
       )
     )
   ORDER BY (tp.domain = base.d) DESC,
            (base.d = ANY(tp.domain_aliases)) DESC
   LIMIT 1;
$fn$;

CREATE OR REPLACE FUNCTION public.get_first_active_public_tenant()
RETURNS SETOF public.tenants_public
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $fn$
  SELECT * FROM public.tenants_public WHERE is_active = true ORDER BY name LIMIT 1;
$fn$;

GRANT EXECUTE ON FUNCTION public.get_public_tenant_by_domain(text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_first_active_public_tenant() TO anon, authenticated;


-- FILE 20260811000000_bot_automation.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Bot-Automatisierung: Profile (welcher Anbieter, welche Schritte) + Läufe (Queue).
-- Der bot-runner (Bun + Playwright, eigener Dienst) arbeitet die Queue via service_role ab.

-- ---------------------------------------------------------------- Profile
CREATE TABLE IF NOT EXISTS public.bot_profiles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid REFERENCES public.tenants(id) ON DELETE CASCADE,
  partner_company_id uuid REFERENCES public.partner_companies(id) ON DELETE SET NULL,
  name text NOT NULL,
  provider_key text NOT NULL,
  start_url text NOT NULL,
  description text,
  -- Schritt-Liste (DSL). Beispiel:
  -- [{"action":"fill","selector":"#email","value":"{{email}}","label":"E-Mail"}]
  steps jsonb NOT NULL DEFAULT '[]'::jsonb,
  -- Felder, die der Bot vorab generiert: ["email_alias","password"]
  generate_fields jsonb NOT NULL DEFAULT '["email_alias","password"]'::jsonb,
  handoff_note text,
  is_active boolean NOT NULL DEFAULT true,
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, provider_key)
);

GRANT SELECT, INSERT, UPDATE, DELETE ON public.bot_profiles TO authenticated;
GRANT ALL ON public.bot_profiles TO service_role;

ALTER TABLE public.bot_profiles ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "bot_profiles_admin_all" ON public.bot_profiles;
CREATE POLICY "bot_profiles_admin_all" ON public.bot_profiles
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- ---------------------------------------------------------------- Läufe
-- status: queued | running | waiting_admin | done | failed | cancelled
CREATE TABLE IF NOT EXISTS public.bot_runs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id uuid NOT NULL REFERENCES public.bot_profiles(id) ON DELETE CASCADE,
  tenant_id uuid REFERENCES public.tenants(id) ON DELETE SET NULL,
  user_id uuid,
  assignment_id uuid REFERENCES public.task_assignments(id) ON DELETE SET NULL,
  vorgangsnummer text,
  status text NOT NULL DEFAULT 'queued',
  current_step integer NOT NULL DEFAULT 0,
  total_steps integer NOT NULL DEFAULT 0,
  -- Vom Bot erzeugte / verwendete Zugangsdaten (nur Admin lesbar).
  credentials jsonb NOT NULL DEFAULT '{}'::jsonb,
  -- Eingabedaten aus dem Profil des Mitarbeiters (Name, Adresse, Geburtsdatum …).
  input_data jsonb NOT NULL DEFAULT '{}'::jsonb,
  log jsonb NOT NULL DEFAULT '[]'::jsonb,
  handoff_reason text,
  handoff_url text,
  screenshot_path text,
  last_error text,
  claimed_by uuid,
  claimed_at timestamptz,
  started_at timestamptz,
  finished_at timestamptz,
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT, INSERT, UPDATE, DELETE ON public.bot_runs TO authenticated;
GRANT ALL ON public.bot_runs TO service_role;

ALTER TABLE public.bot_runs ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "bot_runs_admin_all" ON public.bot_runs;
CREATE POLICY "bot_runs_admin_all" ON public.bot_runs
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- Mitarbeiter sehen nur Status ihres eigenen Laufs — NIE die Zugangsdaten.
-- Dafür eine View ohne credentials-Spalte.
CREATE OR REPLACE VIEW public.bot_runs_employee
WITH (security_invoker = true) AS
  SELECT id, profile_id, user_id, assignment_id, vorgangsnummer, status,
         current_step, total_steps, handoff_reason, created_at, updated_at, finished_at
  FROM public.bot_runs;

GRANT SELECT ON public.bot_runs_employee TO authenticated;

DROP POLICY IF EXISTS "bot_runs_owner_read" ON public.bot_runs;
CREATE POLICY "bot_runs_owner_read" ON public.bot_runs
  FOR SELECT TO authenticated
  USING (user_id = auth.uid());

CREATE INDEX IF NOT EXISTS bot_runs_queue_idx ON public.bot_runs (status, created_at)
  WHERE status IN ('queued', 'running');
CREATE INDEX IF NOT EXISTS bot_runs_user_idx ON public.bot_runs (user_id);

CREATE OR REPLACE FUNCTION public._bot_touch() RETURNS trigger
  LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END; $$;

DROP TRIGGER IF EXISTS bot_profiles_touch ON public.bot_profiles;
CREATE TRIGGER bot_profiles_touch BEFORE UPDATE ON public.bot_profiles
  FOR EACH ROW EXECUTE FUNCTION public._bot_touch();

DROP TRIGGER IF EXISTS bot_runs_touch ON public.bot_runs;
CREATE TRIGGER bot_runs_touch BEFORE UPDATE ON public.bot_runs
  FOR EACH ROW EXECUTE FUNCTION public._bot_touch();

-- ------------------------------------------------- Atomarer Queue-Zugriff
-- Verhindert, dass zwei Runner denselben Lauf greifen.
CREATE OR REPLACE FUNCTION public.bot_claim_next_run(_worker text)
RETURNS SETOF public.bot_runs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN QUERY
  UPDATE public.bot_runs r
     SET status = 'running',
         started_at = COALESCE(r.started_at, now()),
         log = r.log || jsonb_build_array(
           jsonb_build_object('at', now(), 'msg', 'Übernommen von ' || _worker))
   WHERE r.id = (
     SELECT id FROM public.bot_runs
      WHERE status = 'queued'
      ORDER BY created_at
      FOR UPDATE SKIP LOCKED
      LIMIT 1
   )
  RETURNING r.*;
END; $$;

REVOKE ALL ON FUNCTION public.bot_claim_next_run(text) FROM public, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.bot_claim_next_run(text) TO service_role;

-- --------------------------------------------- Startprofil Deutsche Bank
-- Nur Schritte, die realistisch automatisierbar sind. Danach Übergabe an Admin,
-- weil VideoIdent + photoTAN zwingend einen Menschen erfordern.
INSERT INTO public.bot_profiles (name, provider_key, start_url, description, handoff_note, steps)
VALUES (
  'Deutsche Bank – Girokonto',
  'deutsche_bank',
  'https://www.deutsche-bank.de/pk/konto-und-karte/girokonto.html',
  'Füllt die Antragsstrecke bis zur Legitimation aus. VideoIdent und photoTAN müssen vom Admin manuell abgeschlossen werden.',
  'Bot stoppt vor der Legitimation. Admin muss VideoIdent-Termin durchführen und die photoTAN-Aktivierung abschließen.',
  '[
    {"action":"goto","value":"https://www.deutsche-bank.de/pk/konto-und-karte/girokonto.html","label":"Startseite öffnen"},
    {"action":"click","selector":"button:has-text(\"Alle akzeptieren\")","optional":true,"label":"Cookie-Banner"},
    {"action":"click","selector":"a:has-text(\"Jetzt eröffnen\")","label":"Antrag starten"},
    {"action":"fill","selector":"input[name=\"firstName\"]","value":"{{first_name}}","label":"Vorname"},
    {"action":"fill","selector":"input[name=\"lastName\"]","value":"{{last_name}}","label":"Nachname"},
    {"action":"fill","selector":"input[name=\"email\"]","value":"{{email}}","label":"E-Mail"},
    {"action":"fill","selector":"input[name=\"birthDate\"]","value":"{{birth_date}}","label":"Geburtsdatum"},
    {"action":"fill","selector":"input[name=\"street\"]","value":"{{street}}","label":"Straße"},
    {"action":"fill","selector":"input[name=\"zip\"]","value":"{{zip}}","label":"PLZ"},
    {"action":"fill","selector":"input[name=\"city\"]","value":"{{city}}","label":"Ort"},
    {"action":"screenshot","label":"Stand vor Legitimation sichern"},
    {"action":"handoff","value":"VideoIdent + photoTAN erforderlich – bitte manuell abschließen.","label":"Übergabe an Admin"}
  ]'::jsonb
)
ON CONFLICT DO NOTHING;

-- FILE 20260812000000_email_retry_queue.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Automatischer Nachversand ("Retry-Warteschlange") für E-Mails, die wegen
-- einer vorübergehenden Störung nicht rausgingen (SMTP-Timeout, Stundenlimit,
-- Mandanten-Pause, Sendefenster).
--
-- Der Worker `email-retry-cron` liest genau diese Spalten:
--   retry_count        Anzahl bisheriger automatischer Versuche
--   next_retry_at      frühester Zeitpunkt des nächsten Versuchs (Backoff)
--   retry_locked_until Sperre gegen parallele Läufe (verhindert Doppelversand)
--   retry_reason       maschinenlesbarer Grund, warum die Zeile in der Queue liegt

ALTER TABLE public.email_send_log
  ADD COLUMN IF NOT EXISTS retry_count integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS next_retry_at timestamptz,
  ADD COLUMN IF NOT EXISTS retry_locked_until timestamptz,
  ADD COLUMN IF NOT EXISTS retry_reason text;

COMMENT ON COLUMN public.email_send_log.retry_count IS
  'Anzahl automatischer Nachversand-Versuche (email-retry-cron). Ab 5 -> status dlq.';
COMMENT ON COLUMN public.email_send_log.next_retry_at IS
  'Frühester Zeitpunkt für den nächsten automatischen Versuch (Backoff 10m/30m/2h/6h).';
COMMENT ON COLUMN public.email_send_log.retry_locked_until IS
  'Laufsperre, damit zwei Cron-Läufe dieselbe Zeile nicht doppelt senden.';

CREATE INDEX IF NOT EXISTS idx_email_send_log_retry_queue
  ON public.email_send_log (next_retry_at, created_at)
  WHERE status IN ('pending', 'failed', 'skipped');

NOTIFY pgrst, 'reload schema';

-- FILE 20260815000000_admin_mitarbeiter_role.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Rolle "admin_mitarbeiter": rechte Hand des Admins.
-- Rechte: alle Aufträge (zuweisen/prüfen) + alle Chats. Keine Einstellungen,
-- keine Tenants, keine Finanzen.

ALTER TYPE public.app_role ADD VALUE IF NOT EXISTS 'admin_mitarbeiter';


-- FILE 20260815000100_admin_mitarbeiter_policies.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh (nach 20260815000000)
-- RLS/Policies für die Rolle admin_mitarbeiter.

CREATE OR REPLACE FUNCTION public.is_admin_staff(_user_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles
     WHERE user_id = _user_id
       AND role IN ('admin'::public.app_role, 'admin_mitarbeiter'::public.app_role)
  )
$$;

GRANT EXECUTE ON FUNCTION public.is_admin_staff(uuid) TO authenticated;

-- Voller Zugriff auf Aufträge + Chat
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'chat_conversations','chat_messages','task_assignments','task_templates',
    'task_steps','task_questions','task_submissions','submission_answers',
    'task_progress','step_feedback','bookings','time_slots','notifications',
    'activity_log'
  ] LOOP
    EXECUTE format('DROP POLICY IF EXISTS "Admin staff full access" ON public.%I', t);
    EXECUTE format(
      'CREATE POLICY "Admin staff full access" ON public.%I FOR ALL TO authenticated
         USING (public.is_admin_staff(auth.uid()))
         WITH CHECK (public.is_admin_staff(auth.uid()))', t);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON public.%I TO authenticated', t);
  END LOOP;
END $$;

-- Lesezugriff auf Stammdaten, die für Zuweisung/Chat nötig sind
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['profiles','tenants','user_roles','sms_channels','sms_assignments'] LOOP
    EXECUTE format('DROP POLICY IF EXISTS "Admin staff read" ON public.%I', t);
    EXECUTE format(
      'CREATE POLICY "Admin staff read" ON public.%I FOR SELECT TO authenticated
         USING (public.is_admin_staff(auth.uid()))', t);
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated', t);
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION public.admin_get_email_confirmations()
 RETURNS TABLE(user_id uuid, email_confirmed boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF NOT public.is_admin_staff(auth.uid()) THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  RETURN QUERY
    SELECT u.id, (u.email_confirmed_at IS NOT NULL) AS email_confirmed
    FROM auth.users u;
END;
$function$;

NOTIFY pgrst, 'reload schema';


-- FILE 20260815000200_admin_mitarbeiter_tighten.sql
-- APPLY MANUALLY via: bash scripts/deploy-backend-local.sh
-- Enger Zuschnitt für admin_mitarbeiter: NUR Chat (lesen/schreiben) und
-- Aufträge zuweisen. Alles andere wird wieder entzogen.

-- Nur-Staff-Check (ohne Admin), damit wir Admin-Policies nicht anfassen.
CREATE OR REPLACE FUNCTION public.is_admin_staff_only(_user_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles
     WHERE user_id = _user_id AND role = 'admin_mitarbeiter'::public.app_role
  )
$$;
GRANT EXECUTE ON FUNCTION public.is_admin_staff_only(uuid) TO authenticated;

-- 1) Zugriffe entziehen, die für Chat/Zuweisung nicht nötig sind
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['bookings','time_slots'] LOOP
    EXECUTE format('DROP POLICY IF EXISTS "Admin staff full access" ON public.%I', t);
  END LOOP;
  FOREACH t IN ARRAY ARRAY['sms_channels','sms_assignments'] LOOP
    EXECUTE format('DROP POLICY IF EXISTS "Admin staff read" ON public.%I', t);
  END LOOP;
END $$;

-- 2) Vorlagen/Bausteine nur lesen (Zuweisen ja, Bauen/Ändern nein)
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['task_templates','task_steps','task_questions'] LOOP
    EXECUTE format('DROP POLICY IF EXISTS "Admin staff full access" ON public.%I', t);
    EXECUTE format('DROP POLICY IF EXISTS "Admin staff read" ON public.%I', t);
    EXECUTE format(
      'CREATE POLICY "Admin staff read" ON public.%I FOR SELECT TO authenticated
         USING (public.is_admin_staff(auth.uid()))', t);
  END LOOP;
END $$;

-- 3) Aktivitätsprotokoll: nur eigene Einträge schreiben, kein Vollzugriff
DROP POLICY IF EXISTS "Admin staff full access" ON public.activity_log;
DROP POLICY IF EXISTS "Admin staff read" ON public.activity_log;
DROP POLICY IF EXISTS "Admin staff insert" ON public.activity_log;
CREATE POLICY "Admin staff read" ON public.activity_log
  FOR SELECT TO authenticated USING (public.is_admin_staff(auth.uid()));
CREATE POLICY "Admin staff insert" ON public.activity_log
  FOR INSERT TO authenticated WITH CHECK (public.is_admin_staff(auth.uid()));

NOTIFY pgrst, 'reload schema';

-- FILE 20260816000000_admin_mitarbeiter_tenant_scope.sql
-- APPLY MANUALLY via: bash scripts/deploy-backend-local.sh
-- Admin-Mitarbeiter auf bestimmte Tenants (Marken) einschränken.
-- Ohne Eintrag in staff_tenant_access sieht der Mitarbeiter weiterhin alle Chats.

CREATE TABLE IF NOT EXISTS public.staff_tenant_access (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id    uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  tenant_id  uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, tenant_id)
);

GRANT SELECT ON public.staff_tenant_access TO authenticated;
GRANT ALL    ON public.staff_tenant_access TO service_role;
ALTER TABLE public.staff_tenant_access ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Staff read own tenant access" ON public.staff_tenant_access;
CREATE POLICY "Staff read own tenant access" ON public.staff_tenant_access
  FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR public.has_role(auth.uid(), 'admin'::public.app_role));

DROP POLICY IF EXISTS "Admins manage tenant access" ON public.staff_tenant_access;
CREATE POLICY "Admins manage tenant access" ON public.staff_tenant_access
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'::public.app_role))
  WITH CHECK (public.has_role(auth.uid(), 'admin'::public.app_role));

-- Darf _user_id auf Daten von _tenant_id zugreifen?
-- Volladmins: immer. Admin-Mitarbeiter: nur die zugewiesenen Tenants
-- (bzw. alle, solange nichts zugewiesen ist).
CREATE OR REPLACE FUNCTION public.staff_can_access_tenant(_user_id uuid, _tenant_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT
    public.has_role(_user_id, 'admin'::public.app_role)
    OR (
      public.is_admin_staff(_user_id)
      AND (
        NOT EXISTS (SELECT 1 FROM public.staff_tenant_access WHERE user_id = _user_id)
        OR EXISTS (
          SELECT 1 FROM public.staff_tenant_access
           WHERE user_id = _user_id AND tenant_id = _tenant_id
        )
      )
    )
$$;
GRANT EXECUTE ON FUNCTION public.staff_can_access_tenant(uuid, uuid) TO authenticated;

-- Chats: nur Gespräche von Mitarbeitern aus erlaubten Tenants
DROP POLICY IF EXISTS "Admin staff full access" ON public.chat_conversations;
CREATE POLICY "Admin staff full access" ON public.chat_conversations
  FOR ALL TO authenticated
  USING (
    public.is_admin_staff(auth.uid())
    AND public.staff_can_access_tenant(
      auth.uid(),
      (SELECT p.tenant_id FROM public.profiles p WHERE p.user_id = chat_conversations.user_id)
    )
  )
  WITH CHECK (
    public.is_admin_staff(auth.uid())
    AND public.staff_can_access_tenant(
      auth.uid(),
      (SELECT p.tenant_id FROM public.profiles p WHERE p.user_id = chat_conversations.user_id)
    )
  );

DROP POLICY IF EXISTS "Admin staff full access" ON public.chat_messages;
CREATE POLICY "Admin staff full access" ON public.chat_messages
  FOR ALL TO authenticated
  USING (
    public.is_admin_staff(auth.uid())
    AND (
      public.staff_can_access_tenant(
        auth.uid(), (SELECT p.tenant_id FROM public.profiles p WHERE p.user_id = chat_messages.sender_id))
      OR public.staff_can_access_tenant(
        auth.uid(), (SELECT p.tenant_id FROM public.profiles p WHERE p.user_id = chat_messages.receiver_id))
    )
  )
  WITH CHECK (
    public.is_admin_staff(auth.uid())
    AND (
      public.staff_can_access_tenant(
        auth.uid(), (SELECT p.tenant_id FROM public.profiles p WHERE p.user_id = chat_messages.sender_id))
      OR public.staff_can_access_tenant(
        auth.uid(), (SELECT p.tenant_id FROM public.profiles p WHERE p.user_id = chat_messages.receiver_id))
    )
  );

NOTIFY pgrst, 'reload schema';


-- FILE 20260817000000_mail_dedupe_and_24h_reminder.sql
-- Doppel-Mails verhindern + Vortags-Erinnerung ermoeglichen.
--
-- 1) Neue Reminder-Art 'interview_reminder_24h' (Erinnerung am Vortag).
-- 2) Eindeutigkeit fuer Bewerbungen je Mandant + E-Mail innerhalb 60 Tagen:
--    zwei gleichzeitige Formular-Absendungen erzeugen sonst zwei Bewerbungen
--    und damit zwei Eingangsbestaetigungen.

ALTER TABLE public.application_reminder_log
  DROP CONSTRAINT IF EXISTS application_reminder_log_reminder_kind_check;

ALTER TABLE public.application_reminder_log
  ADD CONSTRAINT application_reminder_log_reminder_kind_check
  CHECK (reminder_kind IN (
    'no_booking_24h',
    'no_booking_72h',
    'no_show_30min',
    'no_show_24h',
    'interview_abandoned',
    'interview_invite_30min',
    'interview_reminder_24h',
    'booking_confirmation',
    'registration_pending_2h',
    'registration_pending_24h',
    'registration_pending_72h',
    'registration_abandoned_24h',
    'rebook_after_cancel_24h',
    'rebook_after_cancel_72h'
  )) NOT VALID;

-- Der finale 60-Tage-Dedupe-Index wird in 20260819000000 angelegt. Ein
-- zwischenzeitlicher strenger Index auf tenant_id + E-Mail wuerde bei legalen
-- historischen Wiederbewerbungen scheitern und den gesamten Deploy stoppen.

NOTIFY pgrst, 'reload schema';


-- FILE 20260818000000_reminder_kinds_full.sql
-- Reminder-Arten vollstaendig zulassen.
--
-- WICHTIG: 20260817000000 hat den CHECK neu gesetzt und dabei die seit
-- 20260713/20260715 verwendeten Arten 'registration_pending_*' und
-- 'rebook_after_cancel_*' verloren. Deren Log-Eintraege scheitern seitdem am
-- Constraint — die Erinnerungen zur offenen Registrierung liefen dadurch ins
-- Leere. Diese Migration stellt die vollstaendige Liste her und ergaenzt die
-- neuen Sofort-Stufen 'no_show_30min' und 'registration_pending_2h'.

ALTER TABLE public.application_reminder_log
  DROP CONSTRAINT IF EXISTS application_reminder_log_reminder_kind_check;

ALTER TABLE public.application_reminder_log
  ADD CONSTRAINT application_reminder_log_reminder_kind_check
  CHECK (reminder_kind IN (
    'no_booking_24h',
    'no_booking_72h',
    'no_show_30min',
    'no_show_24h',
    'interview_invite_30min',
    'interview_reminder_24h',
    'booking_confirmation',
    'registration_pending_2h',
    'registration_pending_24h',
    'registration_pending_72h',
    'registration_abandoned_24h',
    'rebook_after_cancel_24h',
    'rebook_after_cancel_72h'
  )) NOT VALID;

NOTIFY pgrst, 'reload schema';


-- FILE 20260819000000_applications_dedupe_60d.sql
-- Doppelbewerbungen (Doppelklick / Doppel-Absenden) verhindern,
-- echte Wiederbewerbungen nach 60 Tagen aber weiterhin erlauben.
--
-- Der strenge Index applications_tenant_email_unique aus
-- 20260817000000 konnte nicht angelegt werden, weil es historische
-- Mehrfachbewerbungen gibt. Statt dessen: Eindeutigkeit pro
-- 60-Tage-Bucket (immutable Ausdruck, daher indexierbar).

DROP INDEX IF EXISTS public.applications_tenant_email_unique;

-- Kein UNIQUE-Index auf historische Bewerbungen: bestehende Doppelzeilen im
-- selben Zeitraum sind gueltige Altdaten und wuerden den Deploy abbrechen.
-- Neue Doppel-Absendungen werden atomar im Applications-Endpunkt erkannt und
-- auf die vorhandene Bewerbung zurueckgefuehrt.

NOTIFY pgrst, 'reload schema';


-- FILE 20260820000000_reminder_kind_interview_abandoned.sql
-- Neue Reminder-Stufe: Interview gestartet, aber nie abgeschlossen.
-- Ohne diese Art scheitert der Log-Eintrag am CHECK und die Mail geht nie raus.

ALTER TABLE public.application_reminder_log
  DROP CONSTRAINT IF EXISTS application_reminder_log_reminder_kind_check;

ALTER TABLE public.application_reminder_log
  ADD CONSTRAINT application_reminder_log_reminder_kind_check
  CHECK (reminder_kind IN (
    'no_booking_24h',
    'no_booking_72h',
    'no_show_30min',
    'no_show_24h',
    'interview_abandoned',
    'interview_invite_30min',
    'interview_reminder_24h',
    'booking_confirmation',
    'registration_pending_2h',
    'registration_pending_24h',
    'registration_pending_72h',
    'registration_abandoned_24h',
    'rebook_after_cancel_24h',
    'rebook_after_cancel_72h'
  )) NOT VALID;

NOTIFY pgrst, 'reload schema';

-- FILE 20260821000000_applications_archive.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Archiv für Alt-Bewerbungen.
--
-- Ziel: Die Bewerber-Liste und alle Auswertungen zeigen nur noch den aktuellen
-- Funnel. Alte Datensätze werden NICHT gelöscht, sondern archiviert — sie
-- bleiben über den Archiv-Filter jederzeit einsehbar.

ALTER TABLE public.applications
  ADD COLUMN IF NOT EXISTS is_archived boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS archived_at timestamptz;

CREATE INDEX IF NOT EXISTS idx_applications_is_archived
  ON public.applications(is_archived, created_at DESC);

COMMENT ON COLUMN public.applications.is_archived IS
  'TRUE = Alt-Bewerbung. In Liste/Statistik ausgeblendet, Daten bleiben erhalten.';

NOTIFY pgrst, 'reload schema';


-- FILE 20260822000000_mailless_mode.sql
-- Mailless Mode: Portal verschickt keine Bewerber-Mails mehr.
-- Kommunikation läuft über Calendly (Mail + SMS) bzw. /bewerbung.
-- Nur Passwort-Reset bleibt aktiv (bypassMailless in send-guard.ts).
ALTER TABLE public.tenants
  ADD COLUMN IF NOT EXISTS mailless_mode boolean NOT NULL DEFAULT true;

COMMENT ON COLUMN public.tenants.mailless_mode IS
  'true = Portal sendet keine Bewerber-Mails (Calendly/SMS übernimmt). Nur Passwort-Reset umgeht diesen Schalter.';

-- Bestandsmandanten ebenfalls umstellen.
UPDATE public.tenants SET mailless_mode = true WHERE mailless_mode IS DISTINCT FROM true;


-- FILE 20260823000000_assignment_groups_bots_proxies.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- 1) Zuweisungsgruppen (automatisch/manuell)
-- 2) Bot-Profil je Auftragsvorlage + Proxy-Pool
-- 3) Stil-Korrekturen für den KI-Chat-Vorschlag

-- ----------------------------------------------------- Zuweisungsgruppen
ALTER TABLE public.task_assignments
  ADD COLUMN IF NOT EXISTS assignment_group text NOT NULL DEFAULT 'manuell';

ALTER TABLE public.task_assignments
  DROP CONSTRAINT IF EXISTS task_assignments_group_chk;
ALTER TABLE public.task_assignments
  ADD CONSTRAINT task_assignments_group_chk
  CHECK (assignment_group IN ('automatisch', 'manuell')) NOT VALID;

ALTER TABLE public.task_templates
  ADD COLUMN IF NOT EXISTS assignment_mode text NOT NULL DEFAULT 'auto',
  ADD COLUMN IF NOT EXISTS bot_profile_id uuid;

ALTER TABLE public.task_templates
  DROP CONSTRAINT IF EXISTS task_templates_assignment_mode_chk;
ALTER TABLE public.task_templates
  ADD CONSTRAINT task_templates_assignment_mode_chk
  CHECK (assignment_mode IN ('auto', 'manuell')) NOT VALID;

-- Bank-/KYC-Vorlagen laufen ausschließlich manuell.
UPDATE public.task_templates
   SET assignment_mode = 'manuell'
 WHERE title ~* '(dkb|deutsche bank|consorsbank|comdirect|santander|bank|konto)';

-- Auto-Zuweisung überspringt manuelle Vorlagen und markiert die Gruppe.
CREATE OR REPLACE FUNCTION public.auto_assign_default_task_on_booking()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  _tenant_id uuid;
  _booking_index int;
  _template_id uuid;
  _mode text;
  _already_assigned int;
BEGIN
  SELECT tenant_id INTO _tenant_id FROM public.profiles WHERE user_id = NEW.user_id;
  IF _tenant_id IS NULL THEN RETURN NEW; END IF;

  SELECT count(*) INTO _booking_index FROM public.bookings WHERE user_id = NEW.user_id;
  IF _booking_index IS NULL OR _booking_index < 1 THEN _booking_index := 1; END IF;

  SELECT task_template_id INTO _template_id
  FROM public.tenant_default_tasks
  WHERE tenant_id = _tenant_id AND sort_order = _booking_index
  LIMIT 1;

  IF _template_id IS NULL THEN RETURN NEW; END IF;

  SELECT COALESCE(assignment_mode, 'auto') INTO _mode
  FROM public.task_templates WHERE id = _template_id;
  IF _mode = 'manuell' THEN RETURN NEW; END IF;

  -- Dublettenschutz: nie zweimal dieselbe Vorlage pro Mitarbeiter.
  SELECT count(*) INTO _already_assigned FROM public.task_assignments
  WHERE user_id = NEW.user_id AND task_template_id = _template_id;
  IF _already_assigned > 0 THEN RETURN NEW; END IF;

  INSERT INTO public.task_assignments (user_id, task_template_id, status, assignment_group)
  VALUES (NEW.user_id, _template_id, 'zugewiesen', 'automatisch');

  RETURN NEW;
END;
$$;

-- ----------------------------------------------------------- Proxy-Pool
CREATE TABLE IF NOT EXISTS public.bot_proxies (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  label text,
  provider text NOT NULL DEFAULT 'nsocks',
  kind text NOT NULL DEFAULT 'http',            -- http | socks5
  host text NOT NULL,
  port integer NOT NULL,
  username text,
  password text,
  country text DEFAULT 'DE',
  is_active boolean NOT NULL DEFAULT true,
  last_used_at timestamptz,
  use_count integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (host, port, username)
);

GRANT SELECT, INSERT, UPDATE, DELETE ON public.bot_proxies TO authenticated;
GRANT ALL ON public.bot_proxies TO service_role;

ALTER TABLE public.bot_proxies ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "bot_proxies_admin_all" ON public.bot_proxies;
CREATE POLICY "bot_proxies_admin_all" ON public.bot_proxies
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

ALTER TABLE public.bot_runs
  ADD COLUMN IF NOT EXISTS proxy_id uuid REFERENCES public.bot_proxies(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS proxy_session text;

-- ------------------------------------------------- Stil-Korrekturen (KI)
CREATE TABLE IF NOT EXISTS public.ai_style_corrections (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  author_id uuid NOT NULL,
  target_user_id uuid,
  suggestion text NOT NULL,
  final_text text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT, INSERT, DELETE ON public.ai_style_corrections TO authenticated;
GRANT ALL ON public.ai_style_corrections TO service_role;

ALTER TABLE public.ai_style_corrections ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "ai_style_corrections_own" ON public.ai_style_corrections;
CREATE POLICY "ai_style_corrections_own" ON public.ai_style_corrections
  FOR ALL TO authenticated
  USING (author_id = auth.uid())
  WITH CHECK (author_id = auth.uid());

CREATE INDEX IF NOT EXISTS ai_style_corrections_idx
  ON public.ai_style_corrections (author_id, target_user_id, created_at DESC);

-- ------------------------------------------------------- Bot-Profile (5)
-- Globale Profile (tenant_id IS NULL) dürfen nur einmal je Anbieter existieren.
-- Altdaten können durch frühere, nullable UNIQUE-Constraints doppelt vorhanden
-- sein. Referenzen zuerst auf das älteste Profil zusammenführen, dann bereinigen.
DO $$
DECLARE
  duplicate record;
  canonical_id uuid;
BEGIN
  FOR duplicate IN
    SELECT provider_key
      FROM public.bot_profiles
     WHERE tenant_id IS NULL
     GROUP BY provider_key
    HAVING count(*) > 1
  LOOP
    SELECT id INTO canonical_id
      FROM public.bot_profiles
     WHERE tenant_id IS NULL AND provider_key = duplicate.provider_key
     ORDER BY created_at, id
     LIMIT 1;

    UPDATE public.bot_runs
       SET profile_id = canonical_id
     WHERE profile_id IN (
       SELECT id FROM public.bot_profiles
        WHERE tenant_id IS NULL
          AND provider_key = duplicate.provider_key
          AND id <> canonical_id
     );

    UPDATE public.task_templates
       SET bot_profile_id = canonical_id
     WHERE bot_profile_id IN (
       SELECT id FROM public.bot_profiles
        WHERE tenant_id IS NULL
          AND provider_key = duplicate.provider_key
          AND id <> canonical_id
     );

    DELETE FROM public.bot_profiles
     WHERE tenant_id IS NULL
       AND provider_key = duplicate.provider_key
       AND id <> canonical_id;
  END LOOP;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS bot_profiles_global_provider_uidx
  ON public.bot_profiles (provider_key) WHERE tenant_id IS NULL;

INSERT INTO public.bot_profiles (name, provider_key, start_url, description, handoff_note, steps)
VALUES
(
  'DKB – Girokonto',
  'dkb',
  'https://dein-antrag.dkb.de/girokonto-start/',
  'Füllt die Antragsstrecke bis zur Legitimation aus.',
  'Bot stoppt vor der Legitimation (VideoIdent/TAN). Diese Schritte werden manuell abgeschlossen.',
  '[
    {"action":"goto","value":"https://dein-antrag.dkb.de/girokonto-start/","label":"Antragsstrecke öffnen"},
    {"action":"click","selector":"button:has-text(\"Alle akzeptieren\")","optional":true,"label":"Cookie-Banner"},
    {"action":"fill","selector":"input[name*=\"vorname\" i]","value":"{{first_name}}","label":"Vorname"},
    {"action":"fill","selector":"input[name*=\"nachname\" i]","value":"{{last_name}}","label":"Nachname"},
    {"action":"fill","selector":"input[type=\"email\"]","value":"{{email}}","label":"E-Mail"},
    {"action":"fill","selector":"input[name*=\"geburt\" i]","value":"{{birth_date}}","label":"Geburtsdatum"},
    {"action":"fill","selector":"input[name*=\"stra\" i]","value":"{{street}}","label":"Straße"},
    {"action":"fill","selector":"input[name*=\"plz\" i]","value":"{{zip}}","label":"PLZ"},
    {"action":"fill","selector":"input[name*=\"ort\" i]","value":"{{city}}","label":"Ort"},
    {"action":"fill","selector":"input[type=\"tel\"]","value":"{{phone}}","optional":true,"label":"Telefon"},
    {"action":"screenshot","label":"Stand vor Legitimation sichern"},
    {"action":"handoff","value":"Legitimation erforderlich – manueller Abschluss.","label":"Übergabe"}
  ]'::jsonb
),
(
  'Consorsbank – Girokonto',
  'consorsbank',
  'https://www.consorsbank.de/ev/Girokonto',
  'Füllt die Antragsstrecke bis zur Legitimation aus.',
  'Bot stoppt vor der Legitimation (VideoIdent/TAN). Diese Schritte werden manuell abgeschlossen.',
  '[
    {"action":"goto","value":"https://www.consorsbank.de/ev/Girokonto","label":"Antragsstrecke öffnen"},
    {"action":"click","selector":"button:has-text(\"Akzeptieren\")","optional":true,"label":"Cookie-Banner"},
    {"action":"click","selector":"a:has-text(\"Konto eröffnen\")","optional":true,"label":"Antrag starten"},
    {"action":"fill","selector":"input[name*=\"firstName\" i]","value":"{{first_name}}","label":"Vorname"},
    {"action":"fill","selector":"input[name*=\"lastName\" i]","value":"{{last_name}}","label":"Nachname"},
    {"action":"fill","selector":"input[type=\"email\"]","value":"{{email}}","label":"E-Mail"},
    {"action":"fill","selector":"input[name*=\"birth\" i]","value":"{{birth_date}}","label":"Geburtsdatum"},
    {"action":"fill","selector":"input[name*=\"street\" i]","value":"{{street}}","label":"Straße"},
    {"action":"fill","selector":"input[name*=\"zip\" i]","value":"{{zip}}","label":"PLZ"},
    {"action":"fill","selector":"input[name*=\"city\" i]","value":"{{city}}","label":"Ort"},
    {"action":"screenshot","label":"Stand vor Legitimation sichern"},
    {"action":"handoff","value":"Legitimation erforderlich – manueller Abschluss.","label":"Übergabe"}
  ]'::jsonb
),
(
  'comdirect – Girokonto',
  'comdirect',
  'https://www.comdirect.de/konto/girokonto.html',
  'Füllt die Antragsstrecke bis zur Legitimation aus.',
  'Bot stoppt vor der Legitimation (VideoIdent/TAN). Diese Schritte werden manuell abgeschlossen.',
  '[
    {"action":"goto","value":"https://www.comdirect.de/konto/girokonto.html","label":"Produktseite öffnen"},
    {"action":"click","selector":"button:has-text(\"Alle akzeptieren\")","optional":true,"label":"Cookie-Banner"},
    {"action":"click","selector":"a:has-text(\"Jetzt eröffnen\")","label":"Antrag starten"},
    {"action":"fill","selector":"input[name*=\"vorname\" i]","value":"{{first_name}}","label":"Vorname"},
    {"action":"fill","selector":"input[name*=\"nachname\" i]","value":"{{last_name}}","label":"Nachname"},
    {"action":"fill","selector":"input[type=\"email\"]","value":"{{email}}","label":"E-Mail"},
    {"action":"fill","selector":"input[name*=\"geburt\" i]","value":"{{birth_date}}","label":"Geburtsdatum"},
    {"action":"fill","selector":"input[name*=\"stra\" i]","value":"{{street}}","label":"Straße"},
    {"action":"fill","selector":"input[name*=\"plz\" i]","value":"{{zip}}","label":"PLZ"},
    {"action":"fill","selector":"input[name*=\"ort\" i]","value":"{{city}}","label":"Ort"},
    {"action":"screenshot","label":"Stand vor Legitimation sichern"},
    {"action":"handoff","value":"Legitimation erforderlich – manueller Abschluss.","label":"Übergabe"}
  ]'::jsonb
),
(
  'Santander – Girokonto',
  'santander',
  'https://www.santander.de/privatkunden/konten-karten/girokonto/',
  'Füllt die Antragsstrecke bis zur Legitimation aus.',
  'Bot stoppt vor der Legitimation (VideoIdent/TAN). Diese Schritte werden manuell abgeschlossen.',
  '[
    {"action":"goto","value":"https://www.santander.de/privatkunden/konten-karten/girokonto/","label":"Produktseite öffnen"},
    {"action":"click","selector":"button:has-text(\"Akzeptieren\")","optional":true,"label":"Cookie-Banner"},
    {"action":"click","selector":"a:has-text(\"Jetzt eröffnen\")","optional":true,"label":"Antrag starten"},
    {"action":"fill","selector":"input[name*=\"vorname\" i]","value":"{{first_name}}","label":"Vorname"},
    {"action":"fill","selector":"input[name*=\"nachname\" i]","value":"{{last_name}}","label":"Nachname"},
    {"action":"fill","selector":"input[type=\"email\"]","value":"{{email}}","label":"E-Mail"},
    {"action":"fill","selector":"input[name*=\"geburt\" i]","value":"{{birth_date}}","label":"Geburtsdatum"},
    {"action":"fill","selector":"input[name*=\"stra\" i]","value":"{{street}}","label":"Straße"},
    {"action":"fill","selector":"input[name*=\"plz\" i]","value":"{{zip}}","label":"PLZ"},
    {"action":"fill","selector":"input[name*=\"ort\" i]","value":"{{city}}","label":"Ort"},
    {"action":"screenshot","label":"Stand vor Legitimation sichern"},
    {"action":"handoff","value":"Legitimation erforderlich – manueller Abschluss.","label":"Übergabe"}
  ]'::jsonb
)
ON CONFLICT DO NOTHING;

-- Deutsche Bank: Startpunkt und Übergabehinweis überarbeiten.
UPDATE public.bot_profiles
   SET start_url = 'https://www.deutsche-bank.de/pk/konto-und-karte/girokonto.html',
       description = 'Füllt die Antragsstrecke bis zur Legitimation aus.',
       handoff_note = 'Bot stoppt vor der Legitimation (VideoIdent/photoTAN). Diese Schritte werden manuell abgeschlossen.'
 WHERE provider_key = 'deutsche_bank';


-- FILE 20260824000000_auto_assign_15min.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Automatische Auftragszuweisung 15 Minuten vor Termin.

ALTER TABLE public.task_assignments
  ADD COLUMN IF NOT EXISTS auto_assigned_at timestamptz;

CREATE INDEX IF NOT EXISTS bookings_assignment_id_idx
  ON public.bookings (assignment_id);

CREATE INDEX IF NOT EXISTS bookings_date_time_idx
  ON public.bookings (booking_date, booking_time);

CREATE INDEX IF NOT EXISTS task_assignments_user_template_idx
  ON public.task_assignments (user_id, task_template_id);


-- FILE 20260825000000_task_assignment_unique.sql
-- Ein Mitarbeiter darf dieselbe Auftragsvorlage nur EINMAL erhalten.
-- 1) Bestehende Dubletten bereinigen (weitester Fortschritt / älteste bleibt).
-- 2) bookings.assignment_id auf die verbleibende Zuweisung umhängen.
-- 3) UNIQUE-Constraint setzen.

DO $$
DECLARE
  _dup RECORD;
  _keep uuid;
BEGIN
  FOR _dup IN
    SELECT user_id, task_template_id
    FROM public.task_assignments
    GROUP BY user_id, task_template_id
    HAVING count(*) > 1
  LOOP
    SELECT id INTO _keep
    FROM public.task_assignments
    WHERE user_id = _dup.user_id AND task_template_id = _dup.task_template_id
    ORDER BY
      CASE COALESCE(status::text, '')
        WHEN 'abgeschlossen' THEN 0
        WHEN 'erledigt'      THEN 0
        WHEN 'in_bearbeitung' THEN 1
        WHEN 'zugewiesen'    THEN 2
        ELSE 3
      END,
      created_at ASC
    LIMIT 1;

    UPDATE public.bookings b
       SET assignment_id = _keep
     WHERE b.assignment_id IN (
       SELECT id FROM public.task_assignments
       WHERE user_id = _dup.user_id
         AND task_template_id = _dup.task_template_id
         AND id <> _keep
     );

    DELETE FROM public.task_assignments
     WHERE user_id = _dup.user_id
       AND task_template_id = _dup.task_template_id
       AND id <> _keep;
  END LOOP;
END $$;

ALTER TABLE public.task_assignments
  DROP CONSTRAINT IF EXISTS task_assignments_user_template_uniq;
ALTER TABLE public.task_assignments
  ADD CONSTRAINT task_assignments_user_template_uniq
  UNIQUE (user_id, task_template_id);


-- FILE 20260826000000_bot_case_number_extraction.sql
-- Bank-Bots lesen die erst nach Antragserstellung erzeugte Vorgangsnummer aus.
-- Bestehende Profile erhalten den Extraktionsschritt direkt vor dem Handoff.

DO $$
DECLARE
  profile_row record;
  rebuilt jsonb;
BEGIN
  FOR profile_row IN
    SELECT id, steps
      FROM public.bot_profiles
     WHERE provider_key IN ('dkb', 'deutsche_bank', 'consorsbank', 'comdirect', 'santander')
  LOOP
    -- Migration bleibt wiederholbar: vorhandenen Extraktionsschritt nicht doppeln.
    IF EXISTS (
      SELECT 1
        FROM jsonb_array_elements(COALESCE(profile_row.steps, '[]'::jsonb)) step
       WHERE step->>'action' = 'extract'
    ) THEN
      CONTINUE;
    END IF;

    SELECT COALESCE(jsonb_agg(item ORDER BY ordinal, subordinal), '[]'::jsonb)
      INTO rebuilt
      FROM (
        SELECT ordinal, 1 AS subordinal, step AS item
          FROM jsonb_array_elements(COALESCE(profile_row.steps, '[]'::jsonb))
               WITH ORDINALITY source(step, ordinal)
         WHERE step->>'action' <> 'handoff'

        UNION ALL

        SELECT ordinal, 2 AS subordinal,
               jsonb_build_object(
                 'action', 'advance',
                 'value', '10',
                 'label', 'Bis zur Bestätigung oder Legitimation fortfahren',
                 'timeout', 30000
               ) AS item
          FROM jsonb_array_elements(COALESCE(profile_row.steps, '[]'::jsonb))
               WITH ORDINALITY source(step, ordinal)
         WHERE step->>'action' = 'handoff'

        UNION ALL

        SELECT ordinal, 3 AS subordinal,
               jsonb_build_object(
                 'action', 'extract',
                 'selector', 'body',
                 'pattern', '(?:Vorgangsnummer|Antragsnummer|Referenznummer|Vorgangs-ID|TID)\\s*[:#-]?\\s*([A-Z0-9][A-Z0-9./_-]{4,})',
                 'label', 'Vorgangsnummer nach Kontoeröffnung auslesen',
                 'timeout', 30000
               ) AS item
          FROM jsonb_array_elements(COALESCE(profile_row.steps, '[]'::jsonb))
               WITH ORDINALITY source(step, ordinal)
         WHERE step->>'action' = 'handoff'

        UNION ALL

        SELECT ordinal, 4 AS subordinal, step AS item
          FROM jsonb_array_elements(COALESCE(profile_row.steps, '[]'::jsonb))
               WITH ORDINALITY source(step, ordinal)
         WHERE step->>'action' = 'handoff'
      ) ordered_steps;

    UPDATE public.bot_profiles
       SET steps = rebuilt,
           description = 'Füllt die Antragsstrecke bis zur Kontoeröffnung aus, liest die Vorgangsnummer aus und übergibt vor der Legitimation.'
     WHERE id = profile_row.id;
  END LOOP;
END $$;

-- FILE 20260827000000_chat_faq.sql
-- APPLY MANUALLY: bash scripts/migrate.sh
-- ============================================================================
-- Wissensbasis für die KI-Antwortvorschläge im Teamleiter-Chat.
-- Die KI antwortet nie selbst – diese Einträge verbessern nur den Vorschlag,
-- den der Admin/Teamleiter prüft und selbst absendet.
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.chat_faq (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   uuid REFERENCES public.tenants(id) ON DELETE CASCADE,
  question    text NOT NULL,
  answer      text NOT NULL,
  is_active   boolean NOT NULL DEFAULT true,
  sort_order  int NOT NULL DEFAULT 0,
  created_by  uuid,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT, INSERT, UPDATE, DELETE ON public.chat_faq TO authenticated;
GRANT ALL ON public.chat_faq TO service_role;

ALTER TABLE public.chat_faq ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Admins verwalten die FAQ" ON public.chat_faq;
CREATE POLICY "Admins verwalten die FAQ"
  ON public.chat_faq
  FOR ALL
  TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

CREATE INDEX IF NOT EXISTS chat_faq_active_idx ON public.chat_faq (is_active, sort_order);

COMMENT ON TABLE public.chat_faq IS
  'Frage/Antwort-Paare, die die KI für Antwortvorschläge im Teamleiter-Chat nutzen darf.';


-- FILE 20260827000001_backup_status.sql
create type public.backup_mode as enum ('full', 'db', 'manual');

create table public.backup_status (
    id uuid primary key default gen_random_uuid(),
    created_at timestamptz default now(),
    host text not null,
    archive text not null,
    size text not null,
    mode public.backup_mode default 'full',
    status text not null,
    backup_host text not null,
    duration_ms integer
);

grant select on public.backup_status to authenticated;
grant all on public.backup_status to service_role;
grant all on public.backup_status to postgres;

alter table public.backup_status enable row level security;

create policy "Admins can read backup status"
on public.backup_status
for select
to authenticated
using (public.has_role(auth.uid(), 'admin'));

create policy "Service role can manage backup status"
on public.backup_status
for all
to service_role
using (true)
with check (true);


-- FILE 20260828000000_chat_conversations_unique_user.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Fix: upsert(..., { onConflict: "user_id" }) auf chat_conversations schlug fehl
-- ("there is no unique or exclusion constraint matching the ON CONFLICT specification").
-- Ursache: kein Unique-Index auf user_id.

-- 1) Dubletten pro user_id zusammenführen (neueste Zeile gewinnt)
WITH ranked AS (
  SELECT id,
         user_id,
         row_number() OVER (
           PARTITION BY user_id
           ORDER BY COALESCE(updated_at, created_at) DESC NULLS LAST, id DESC
         ) AS rn
  FROM public.chat_conversations
)
DELETE FROM public.chat_conversations c
USING ranked r
WHERE c.id = r.id
  AND r.rn > 1;

-- 2) Unique-Index auf user_id
CREATE UNIQUE INDEX IF NOT EXISTS chat_conversations_user_id_key
  ON public.chat_conversations (user_id);


-- FILE 20260829000000_whatsapp_support.sql
-- APPLY MANUALLY via Supabase SQL Editor (bash scripts/migrate.sh).
-- ============================================================================
-- Globaler WhatsApp-Support-Button: Nummer/Link + Ein-/Ausschalter.
-- Liegt in der Singleton-Tabelle system_settings. Damit auch nicht
-- eingeloggte Bewerber (/bewerbung, /register) den Button sehen, gibt es eine
-- SECURITY-DEFINER-Funktion, die NUR diese beiden Felder herausgibt.
-- ============================================================================

ALTER TABLE public.system_settings
  ADD COLUMN IF NOT EXISTS whatsapp_number  text,
  ADD COLUMN IF NOT EXISTS whatsapp_enabled boolean NOT NULL DEFAULT false;

INSERT INTO public.system_settings (id)
VALUES (1)
ON CONFLICT (id) DO NOTHING;

CREATE OR REPLACE FUNCTION public.get_public_whatsapp_support()
RETURNS TABLE(whatsapp_number text, whatsapp_enabled boolean)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    CASE WHEN s.whatsapp_enabled THEN s.whatsapp_number ELSE NULL END,
    COALESCE(s.whatsapp_enabled, false)
  FROM public.system_settings AS s
  WHERE s.id = 1
$$;

REVOKE ALL ON FUNCTION public.get_public_whatsapp_support() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_whatsapp_support()
  TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';


-- FILE 20260830000000_bot_run_debug.sql
-- Diagnose-Daten für fehlgeschlagene Bot-Schritte (Screenshot/HTML/Trace-Pfade + Element-Vorschläge).
ALTER TABLE public.bot_runs
  ADD COLUMN IF NOT EXISTS debug jsonb;


-- FILE 20260831000000_bot_recorder_prompt.sql
-- Aufnahme-Modus (Recorder im Browser des Admins) + Rückfragen/Fortsetzen für Bot-Läufe.

-- ------------------------------------------------------------ Bot-Läufe
ALTER TABLE public.bot_runs
  ADD COLUMN IF NOT EXISTS run_vars jsonb NOT NULL DEFAULT '{}'::jsonb,
  ADD COLUMN IF NOT EXISTS pending_var text,
  ADD COLUMN IF NOT EXISTS pending_prompt text,
  ADD COLUMN IF NOT EXISTS resume_step integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS storage_state jsonb;

-- ------------------------------------------------------------ Aufnahmen
CREATE TABLE IF NOT EXISTS public.bot_recordings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid,
  profile_id uuid REFERENCES public.bot_profiles(id) ON DELETE SET NULL,
  name text NOT NULL,
  start_url text,
  token_hash text NOT NULL UNIQUE,
  status text NOT NULL DEFAULT 'recording',
  raw_steps jsonb NOT NULL DEFAULT '[]'::jsonb,
  cleaned_steps jsonb NOT NULL DEFAULT '[]'::jsonb,
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL DEFAULT now() + interval '2 hours'
);

GRANT SELECT, INSERT, UPDATE, DELETE ON public.bot_recordings TO authenticated;
GRANT ALL ON public.bot_recordings TO service_role;

ALTER TABLE public.bot_recordings ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Admins verwalten Aufnahmen" ON public.bot_recordings;
CREATE POLICY "Admins verwalten Aufnahmen"
  ON public.bot_recordings FOR ALL
  TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

CREATE INDEX IF NOT EXISTS bot_recordings_created_at_idx
  ON public.bot_recordings (created_at DESC);


-- FILE 20260901000000_chat_is_system_and_conversation_list.sql
-- Chat: echte Systemmeldungs-Markierung + serverseitige Gesprächsliste
-- Manuell auf der Datenbank ausführen (wie die übrigen Dateien in db-migrations/).

-- 1) Echte Markierung statt Raten am Nachrichtentext
ALTER TABLE public.chat_messages
  ADD COLUMN IF NOT EXISTS is_system boolean NOT NULL DEFAULT false;

-- 2) Gesprächsliste über ALLE Nachrichten (kein 5.000-Zeilen-Fenster)
CREATE OR REPLACE FUNCTION public.list_chat_conversations()
RETURNS TABLE (
  partner_id uuid,
  last_message text,
  last_at timestamptz,
  unread bigint,
  last_from_partner_at timestamptz
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH admin_ids AS (
    SELECT user_id FROM public.user_roles
    WHERE role::text IN ('admin', 'admin_mitarbeiter')
  ),
  relevant AS (
    SELECT
      CASE WHEN m.sender_id IN (SELECT user_id FROM admin_ids)
           THEN m.receiver_id ELSE m.sender_id END AS partner_id,
      m.sender_id,
      m.message,
      m.read,
      m.created_at
    FROM public.chat_messages m
    WHERE (m.sender_id IN (SELECT user_id FROM admin_ids)
        OR m.receiver_id IN (SELECT user_id FROM admin_ids))
      AND m.message NOT LIKE '🤖 KI-Eskalation%'
      AND m.message NOT LIKE '🤖 KI Eskalation%'
      AND m.message NOT LIKE '[ESCALATE]%'
  ),
  filtered AS (
    SELECT * FROM relevant r
    WHERE r.partner_id IS NOT NULL
      AND r.partner_id NOT IN (SELECT user_id FROM admin_ids)
  )
  SELECT
    f.partner_id,
    (ARRAY_AGG(f.message ORDER BY f.created_at DESC))[1] AS last_message,
    MAX(f.created_at) AS last_at,
    COUNT(*) FILTER (WHERE f.sender_id = f.partner_id AND f.read = false) AS unread,
    MAX(f.created_at) FILTER (WHERE f.sender_id = f.partner_id) AS last_from_partner_at
  FROM filtered f
  GROUP BY f.partner_id;
$$;

REVOKE ALL ON FUNCTION public.list_chat_conversations() FROM public;
GRANT EXECUTE ON FUNCTION public.list_chat_conversations() TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_chat_conversations() TO service_role;


-- FILE 20260902000000_chat_realtime_publication.sql
-- Chat-Nachrichten müssen über Realtime an alle offenen Chat-Oberflächen
-- ausgeliefert werden. Der Block ist idempotent und kann bei jedem Deploy laufen.
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_publication_tables
    WHERE pubname = 'supabase_realtime'
      AND schemaname = 'public'
      AND tablename = 'chat_messages'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.chat_messages;
  END IF;
END
$$;

-- FILE 20260903000000_last_sign_in_and_last_seen.sql
-- Sicherstellen, dass Login-/Aktivitätsanzeige im Admin-Chat funktioniert.
-- Idempotent: kann mehrfach laufen.

-- 1) Aktivitätsspalte für Presence-Heartbeat
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS last_seen_at timestamptz;

-- 2) Letzter Login aus auth.users (nur für Admins lesbar)
CREATE OR REPLACE FUNCTION public.get_last_sign_ins(_user_ids uuid[])
RETURNS TABLE (user_id uuid, last_sign_in_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth
AS $$
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin'::public.app_role) THEN
    RAISE EXCEPTION 'forbidden';
  END IF;
  RETURN QUERY SELECT u.id, u.last_sign_in_at FROM auth.users u WHERE u.id = ANY(_user_ids);
END;
$$;

GRANT EXECUTE ON FUNCTION public.get_last_sign_ins(uuid[]) TO authenticated;


-- FILE 20260903120000_last_active_fixes.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Fixes für die Anzeige "Zuletzt aktiv" im Admin-Chat.
-- Idempotent: kann mehrfach laufen.

-- 1) Aktivitätsspalte absichern
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS last_seen_at timestamptz;

CREATE INDEX IF NOT EXISTS profiles_last_seen_at_idx
  ON public.profiles (last_seen_at DESC NULLS LAST);

-- 2) Letzter Login: auch für admin_mitarbeiter lesbar (bisher nur 'admin')
CREATE OR REPLACE FUNCTION public.get_last_sign_ins(_user_ids uuid[])
RETURNS TABLE (user_id uuid, last_sign_in_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth
AS $$
BEGIN
  IF NOT (
    public.has_role(auth.uid(), 'admin'::public.app_role)
    OR public.has_role(auth.uid(), 'admin_mitarbeiter'::public.app_role)
  ) THEN
    RAISE EXCEPTION 'forbidden';
  END IF;
  RETURN QUERY SELECT u.id, u.last_sign_in_at FROM auth.users u WHERE u.id = ANY(_user_ids);
END;
$$;

GRANT EXECUTE ON FUNCTION public.get_last_sign_ins(uuid[]) TO authenticated;

-- 3) Heartbeat serverseitig stempeln (statt Client-Uhr)
CREATE OR REPLACE FUNCTION public.touch_last_seen()
RETURNS timestamptz
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  ts timestamptz := now();
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'not authenticated';
  END IF;
  UPDATE public.profiles SET last_seen_at = ts WHERE user_id = auth.uid();
  RETURN ts;
END;
$$;

REVOKE ALL ON FUNCTION public.touch_last_seen() FROM public;
GRANT EXECUTE ON FUNCTION public.touch_last_seen() TO authenticated;


-- FILE 20260904000000_chat_auto_messages_is_system.sql
-- Automatische Chat-Nachrichten als Systemnachrichten kennzeichnen
--
-- Hintergrund: Die Trigger unten erzeugen Nachrichten mit dem Teamleiter als
-- Absender. Ohne is_system = true wurden sie im Mitarbeiter-Chat wie
-- persönliche Nachrichten des Teamleiters angezeigt ("Phantom-Nachrichten").
--
-- Diese Migration:
--   1) stellt sicher, dass chat_messages.is_system existiert,
--   2) aktualisiert alle Auto-Nachrichten-Trigger auf is_system = true,
--   3) kennzeichnet vorhandene Auto-Nachrichten rueckwirkend.

-- 1) Spalte absichern ----------------------------------------------------------
ALTER TABLE public.chat_messages
  ADD COLUMN IF NOT EXISTS is_system boolean NOT NULL DEFAULT false;

-- 2) Trigger-Funktionen mit is_system = true -----------------------------------

-- Willkommensnachricht bei neuer Profilzeile
CREATE OR REPLACE FUNCTION public.send_welcome_chat_message() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
  IF NEW.team_leader_id IS NOT NULL THEN
    INSERT INTO public.chat_messages (sender_id, receiver_id, message, is_system)
    VALUES (NEW.team_leader_id, NEW.user_id, 'Hallo ' || COALESCE(NULLIF(split_part(NEW.full_name, ' ', 1), ''), '') || '! Willkommen im Team!', true);
  END IF;
  RETURN NEW;
END; $$;

-- Vertrags-/Einfuehrungs-Status (Version aus big_update mit Duplikat-Schutz)
CREATE OR REPLACE FUNCTION public.send_system_chat_on_profile_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
BEGIN
  IF NEW.team_leader_id IS NULL THEN RETURN NEW; END IF;

  IF OLD.contract_signed_at IS NULL AND NEW.contract_signed_at IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.chat_messages
      WHERE receiver_id = NEW.user_id AND message = 'Vertrag unterschrieben!'
    ) THEN
      INSERT INTO public.chat_messages (sender_id, receiver_id, message, is_system)
      VALUES (NEW.team_leader_id, NEW.user_id, 'Vertrag unterschrieben!', true);
    END IF;
  END IF;

  IF OLD.onboarding_status IS DISTINCT FROM 'abgeschlossen'
     AND NEW.onboarding_status = 'abgeschlossen' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.chat_messages
      WHERE receiver_id = NEW.user_id AND message = 'Einführung abgeschlossen!'
    ) THEN
      INSERT INTO public.chat_messages (sender_id, receiver_id, message, is_system)
      VALUES (NEW.team_leader_id, NEW.user_id, 'Einführung abgeschlossen!', true);
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- Verifizierungsbestaetigung
CREATE OR REPLACE FUNCTION public.send_chat_on_kyc_change() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE _leader_id UUID;
BEGIN
  IF OLD.status != 'verifiziert' AND NEW.status = 'verifiziert' THEN
    SELECT team_leader_id INTO _leader_id FROM public.profiles WHERE user_id = NEW.user_id;
    IF _leader_id IS NOT NULL THEN
      INSERT INTO public.chat_messages (sender_id, receiver_id, message, is_system)
      VALUES (_leader_id, NEW.user_id, 'Verifizierung bestätigt!', true);
    END IF;
  END IF;
  RETURN NEW;
END; $$;

-- Auftragszuweisung
CREATE OR REPLACE FUNCTION public.send_chat_on_task_assignment() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE _leader_id UUID; _task_title TEXT;
BEGIN
  SELECT team_leader_id INTO _leader_id FROM public.profiles WHERE user_id = NEW.user_id;
  SELECT title INTO _task_title FROM public.task_templates WHERE id = NEW.task_template_id;
  IF _leader_id IS NULL THEN RETURN NEW; END IF;
  IF TG_OP = 'INSERT' THEN
    INSERT INTO public.chat_messages (sender_id, receiver_id, message, is_system)
    VALUES (_leader_id, NEW.user_id, 'Neuer Auftrag: ' || COALESCE(_task_title, 'Neuer Auftrag'), true);
  END IF;
  RETURN NEW;
END; $$;

-- SMS-Code-Weiterleitung (letzte Fassung aus 20260522134847)
CREATE OR REPLACE FUNCTION public.forward_inbound_sms_to_chat()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  _leader_id uuid;
  _has_active_assignment boolean := false;
BEGIN
  IF NEW.direction <> 'inbound' OR NEW.user_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.task_assignments
    WHERE user_id = NEW.user_id
      AND status NOT IN ('genehmigt', 'abgelehnt', 'abgeschlossen', 'entwurf', 'storniert')
  ) INTO _has_active_assignment;

  IF NOT _has_active_assignment THEN
    RETURN NEW;
  END IF;

  SELECT team_leader_id INTO _leader_id FROM public.profiles WHERE user_id = NEW.user_id;
  IF _leader_id IS NULL THEN
    SELECT ur.user_id INTO _leader_id FROM public.user_roles ur WHERE ur.role = 'admin' LIMIT 1;
  END IF;
  IF _leader_id IS NULL THEN
    RETURN NEW;
  END IF;

  INSERT INTO public.chat_messages (sender_id, receiver_id, message, is_system)
  VALUES (_leader_id, NEW.user_id, '📩 SMS Code: ' || COALESCE(NEW.body, ''), true);

  INSERT INTO public.notifications (user_id, type, title, message)
  VALUES (NEW.user_id, 'info', 'Neuer SMS-Code erhalten', 'Im Chat findest du den Code zum Abschließen deines Auftrags.');

  RETURN NEW;
END;
$function$;

-- 3) Bestandsdaten rueckwirkend kennzeichnen -----------------------------------
-- Nur Zeilen, deren Absender Teamleiter des Empfaengers oder Admin ist,
-- damit keine echten, zufaellig gleichlautenden Nachrichten erfasst werden.
UPDATE public.chat_messages cm
SET is_system = true
WHERE cm.is_system IS DISTINCT FROM true
  AND (
    cm.message IN ('Vertrag unterschrieben!', 'Einführung abgeschlossen!', 'Verifizierung bestätigt!')
    OR cm.message LIKE 'Neuer Auftrag: %'
    OR cm.message LIKE '📩 SMS Code: %'
    OR (cm.message LIKE 'Hallo %! Willkommen im Team!')
  )
  AND (
    EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.user_id = cm.receiver_id AND p.team_leader_id = cm.sender_id
    )
    OR EXISTS (
      SELECT 1 FROM public.user_roles ur
      WHERE ur.user_id = cm.sender_id AND ur.role::text IN ('admin', 'admin_mitarbeiter')
    )
  );


-- FILE 20260905000000_domain_monitoring.sql
-- Domain-Monitoring: manuelle Watchlist + persistierte Check-Ergebnisse
-- Manuell im Supabase SQL-Editor ausführen (wie die übrigen Dateien in manual-migrations/).
--
-- Hintergrund: Der Domain-Health-Cron (alle 5 Min) schrieb Ausfälle bisher nur
-- ins Activity-Log. Diese Tabellen machen den Status flächendeckend sichtbar:
--  - domain_watchlist:     Admin kann beliebige Domains zur Überwachung hinzufügen
--  - domain_check_results: letzter Prüfstand pro Domain (Basis fürs Admin-Dashboard-Banner)

-- 1) Manuelle Watchlist ----------------------------------------------------
CREATE TABLE IF NOT EXISTS public.domain_watchlist (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  domain text NOT NULL UNIQUE,
  note text,
  created_at timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT, INSERT, DELETE ON public.domain_watchlist TO authenticated;
GRANT ALL ON public.domain_watchlist TO service_role;

ALTER TABLE public.domain_watchlist ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Admins manage domain watchlist" ON public.domain_watchlist;
CREATE POLICY "Admins manage domain watchlist"
  ON public.domain_watchlist FOR ALL
  TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- 2) Persistierte Check-Ergebnisse ------------------------------------------
CREATE TABLE IF NOT EXISTS public.domain_check_results (
  domain text PRIMARY KEY,
  source text NOT NULL DEFAULT 'tenant',   -- tenant | landing_page | watchlist
  label text,                              -- Tenant-Name / Landing-Name / Notiz
  status text NOT NULL DEFAULT 'unknown',  -- ok | slow | down | no_landing | unknown
  http_status integer,
  latency_ms integer,
  error text,
  checked_url text,
  checked_at timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT ON public.domain_check_results TO authenticated;
GRANT ALL ON public.domain_check_results TO service_role;

ALTER TABLE public.domain_check_results ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Admins read domain check results" ON public.domain_check_results;
CREATE POLICY "Admins read domain check results"
  ON public.domain_check_results FOR SELECT
  TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

-- Schreiben erfolgt ausschließlich serverseitig (Service Role / Cron).

COMMENT ON TABLE public.domain_watchlist IS
  'Vom Admin manuell hinzugefügte Domains, die der Health-Cron zusätzlich zu Tenant- und Landing-Domains überwacht.';
COMMENT ON TABLE public.domain_check_results IS
  'Letzter Prüfstand pro Domain (vom domain-health-cron bzw. manuellem Check geschrieben). Basis für das Warn-Banner im Admin-Dashboard.';


-- FILE 20260919000000_disable_mail_crons.sql
-- APPLY MANUALLY:
-- docker exec -i supabase-db psql -U postgres -d postgres < 20260919000000_disable_mail_crons.sql
--
-- Schaltet ALLE automatischen Bewerber-Mail-Jobs ab.
-- Grund: Terminbestätigung, Erinnerungen und SMS laufen vollständig über
-- Calendly (bessere Zustellung). Das eigene Mail-System soll im
-- Bewerber-Funnel vorerst schweigen; der Code der Edge Functions bleibt
-- für eine spätere Conversion-Optimierung (z. B. eigene Eingangs-
-- bestätigung, die Calendly nicht hat) bestehen und kann per Admin-
-- Knopf weiterhin manuell ausgelöst werden.
--
-- NICHT abgeschaltet wird der reine Status-Job
-- (auto_complete_and_noshow_appointments / "termin verpasst -> no_show"),
-- damit die Statistik weiter stimmt. Der verschickt keine Mails.
--
-- WICHTIG: scripts/fix-mail-crons.sh NICHT mehr ausführen — es würde
-- diese Jobs wieder anlegen.

DO $$
BEGIN
  PERFORM cron.unschedule('send-booking-confirmation');
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'send-booking-confirmation war nicht geplant: %', SQLERRM;
END $$;

DO $$
BEGIN
  PERFORM cron.unschedule('send-appointment-reminders');
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'send-appointment-reminders war nicht geplant: %', SQLERRM;
END $$;

DO $$
BEGIN
  PERFORM cron.unschedule('send-application-reminders');
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'send-application-reminders war nicht geplant: %', SQLERRM;
END $$;

DO $$
BEGIN
  PERFORM cron.unschedule('send-reminders-hourly');
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'send-reminders-hourly war nicht geplant: %', SQLERRM;
END $$;

-- Verifizieren (darf die vier Jobs nicht mehr listen):
--   SELECT jobname, schedule, active FROM cron.job;


-- FILE 20260920000000_disable_remaining_mail_crons.sql
-- APPLY MANUALLY:
-- docker exec -i supabase-db psql -U postgres -d postgres < 20260920000000_disable_remaining_mail_crons.sql
--
-- Nimmt die letzten mailbezogenen Jobs aus dem Zeitplan. Der eigene
-- Mailversand ist komplett deaktiviert (Harter Riegel in send-guard.ts,
-- Termin-Mails/SMS laufen über Calendly) — diese Jobs würden nur noch
-- das Protokoll zumüllen:
--   * process-invite-resend-queue (Wiederholungs-Warteschlange)
--   * smtp-health-cron (SMTP-Gesundheitscheck, ohne Versand nutzlos)
--   * send-chat-reminder (Chat-Erinnerungs-Mails, falls geplant)
--
-- NICHT angetastet werden Status- und Infrastruktur-Jobs
-- (z. B. "Termin verpasst -> no_show", Domain-Checks) — die versenden
-- keine Mails und werden für Statistik/Monitoring gebraucht.

DO $$
BEGIN
  PERFORM cron.unschedule('process-invite-resend-queue');
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'process-invite-resend-queue war nicht geplant: %', SQLERRM;
END $$;

DO $$
BEGIN
  PERFORM cron.unschedule('smtp-health-cron');
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'smtp-health-cron war nicht geplant: %', SQLERRM;
END $$;

DO $$
BEGIN
  PERFORM cron.unschedule('send-chat-reminder');
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'send-chat-reminder war nicht geplant: %', SQLERRM;
END $$;

-- Verifizieren (darf keine Mail-Jobs mehr listen):
--   SELECT jobname, schedule, active FROM cron.job;


-- FILE 20260922000000_landing_sections.sql
-- Abschnitts-Baukasten für Landing-Pages (Option A).
-- Wenn `sections` gesetzt ist, rendert der Landing-Server die Seite aus den
-- Abschnitten (sections-renderer.js) statt aus dem festen Theme.
-- NULL = klassische Theme-Landing (Bestand bleibt unverändert).

alter table public.landing_pages
  add column if not exists sections jsonb;


-- FILE 20260922010000_landing_media_bucket.sql
-- Bild-Speicher für den Landing-Baukasten: Bucket „landing-media".
-- Bilder werden im Baukasten (Admin) direkt hochgeladen und per öffentlicher
-- https-URL in die Abschnitte (sections JSON) eingefügt. Der Landing-Server
-- lädt sie einfach per URL — keine Sync-Änderung nötig.

-- bucket created via storage tool

-- Daten-API-Zugriff (Storage-REST geht über PostgREST).
grant select on storage.objects to anon, authenticated;
grant insert, update, delete on storage.objects to authenticated;

-- Idempotent: Policies ggf. neu anlegen (Rollen liegen in public.user_roles,
-- geprüft über public.has_role — profiles hat KEINE role-Spalte).
drop policy if exists "landing-media public read" on storage.objects;
drop policy if exists "landing-media admin insert" on storage.objects;
drop policy if exists "landing-media admin update" on storage.objects;
drop policy if exists "landing-media admin delete" on storage.objects;

-- Jeder darf Landing-Bilder lesen (öffentlich ausgelieferte Seiten).
create policy "landing-media public read"
on storage.objects for select
using (bucket_id = 'landing-media');

-- Hochladen nur für Portal-Admins.
create policy "landing-media admin insert"
on storage.objects for insert
to authenticated
with check (
  bucket_id = 'landing-media'
  and public.has_role(auth.uid(), 'admin'::public.app_role)
);

create policy "landing-media admin update"
on storage.objects for update
to authenticated
using (
  bucket_id = 'landing-media'
  and public.has_role(auth.uid(), 'admin'::public.app_role)
)
with check (
  bucket_id = 'landing-media'
  and public.has_role(auth.uid(), 'admin'::public.app_role)
);

create policy "landing-media admin delete"
on storage.objects for delete
to authenticated
using (
  bucket_id = 'landing-media'
  and public.has_role(auth.uid(), 'admin'::public.app_role)
);


-- FILE 20260922020000_sim_modul_und_sperre.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- 1) Mitarbeiter-Sperre (unabhängig vom Status)
-- 2) SMS nur ab Zeitpunkt der Zuweisung sichtbar, nicht für gesperrte Konten

-- ── 1) Sperre ───────────────────────────────────────────────────────────────
ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS is_blocked boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS blocked_at timestamptz,
  ADD COLUMN IF NOT EXISTS blocked_by uuid;

CREATE INDEX IF NOT EXISTS profiles_is_blocked_idx ON public.profiles (is_blocked) WHERE is_blocked;

-- ── 2) SMS-Sichtbarkeit für Mitarbeiter ─────────────────────────────────────
-- Nur Nachrichten, die NACH der Zuweisung eingegangen sind, nur bei aktiver
-- Zuweisung, nur bei aktivem Kanal und nur für nicht gesperrte Konten.
DROP POLICY IF EXISTS "Users view sms for assigned channels" ON public.sms_messages;
CREATE POLICY "Users view sms for assigned channels"
ON public.sms_messages
FOR SELECT
TO authenticated
USING (
  EXISTS (
    SELECT 1
    FROM public.sms_assignments a
    WHERE a.sms_channel_id = sms_messages.channel_id
      AND a.user_id = auth.uid()
      AND a.is_active = true
      AND sms_messages.created_at >= a.assigned_at
  )
  AND NOT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.user_id = auth.uid() AND p.is_blocked = true
  )
);

-- Zuweisungen gesperrter Mitarbeiter liefern nichts mehr aus.
CREATE OR REPLACE FUNCTION public.get_my_sms_assignments()
RETURNS TABLE(
  assignment_id uuid, is_active boolean, note text, assigned_at timestamptz,
  channel_id uuid, label text, phone_number text, provider text, channel_is_active boolean
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT sa.id, sa.is_active, COALESCE(sa.note, ''), sa.assigned_at,
         sc.id, COALESCE(sc.label, ''), sc.phone_number, sc.provider, sc.is_active
  FROM public.sms_assignments sa
  JOIN public.sms_channels sc ON sc.id = sa.sms_channel_id
  WHERE sa.user_id = auth.uid()
    AND sa.is_active = true
    AND NOT EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.user_id = auth.uid() AND p.is_blocked = true
    );
$$;


-- FILE 20260922030000_sms_dedup_index_fix.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Fix: Der bisherige Dedup-Index ist PARTIAL (WHERE provider_message_id IS NOT NULL).
-- PostgREST-Upserts mit on_conflict=channel_id,provider_message_id können einen
-- partiellen Index nicht referenzieren -> Insert schlägt fehl ("no unique or
-- exclusion constraint matching the ON CONFLICT specification").
-- Deshalb zusätzlich ein vollständiger Unique-Index (NULLs bleiben verschieden).

-- Eventuelle Altdubletten entfernen, damit der Index angelegt werden kann.
DELETE FROM public.sms_messages a
USING public.sms_messages b
WHERE a.ctid > b.ctid
  AND a.channel_id = b.channel_id
  AND a.provider_message_id IS NOT NULL
  AND a.provider_message_id = b.provider_message_id;

CREATE UNIQUE INDEX IF NOT EXISTS sms_messages_channel_provider_msgid_all_uniq
  ON public.sms_messages (channel_id, provider_message_id);

DROP INDEX IF EXISTS public.sms_messages_channel_provider_msgid_uniq;


-- FILE 20260923000000_landing_templates.sql
-- Eigene Vorlagen für den Landing-Baukasten (Admin-only).
create table if not exists public.landing_templates (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  description text not null default '',
  sections jsonb not null default '[]'::jsonb,
  style jsonb not null default '{}'::jsonb,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

grant select, insert, update, delete on public.landing_templates to authenticated;
grant all on public.landing_templates to service_role;

alter table public.landing_templates enable row level security;

drop policy if exists "admins manage landing templates" on public.landing_templates;
create policy "admins manage landing templates"
  on public.landing_templates
  for all
  to authenticated
  using (public.has_role(auth.uid(), 'admin'::public.app_role))
  with check (public.has_role(auth.uid(), 'admin'::public.app_role));


-- FILE 20260923040000_webid_mode_and_procedures.sql
-- WebID-Modul: Modus pro Sim-Domain, Vorgänge (Hinweis-Texte), Vorgang pro Auftrag.

-- Modus pro Sim-Domain
ALTER TABLE public.webid_sim_domains
  ADD COLUMN IF NOT EXISTS mode text NOT NULL DEFAULT 'simulation'
    CHECK (mode IN ('simulation','tunnel'));

-- Vorgänge / Hinweis-Texte
CREATE TABLE IF NOT EXISTS public.webid_procedures (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  key text UNIQUE NOT NULL,
  label text NOT NULL,
  provider text NOT NULL CHECK (provider IN ('webid','postident')),
  title text NOT NULL,
  body text NOT NULL,
  meta text,
  allow_submit boolean NOT NULL DEFAULT false,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT ON public.webid_procedures TO anon, authenticated;
GRANT ALL ON public.webid_procedures TO service_role;

ALTER TABLE public.webid_procedures ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "read procedures" ON public.webid_procedures;
CREATE POLICY "read procedures" ON public.webid_procedures FOR SELECT USING (true);

DROP POLICY IF EXISTS "admin manage procedures" ON public.webid_procedures;
CREATE POLICY "admin manage procedures" ON public.webid_procedures
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(),'admin'))
  WITH CHECK (public.has_role(auth.uid(),'admin'));

-- Vorgang pro Auftrag
ALTER TABLE public.task_assignments
  ADD COLUMN IF NOT EXISTS webid_procedure_key text;


-- FILE 20260923050000_webid_notice.sql
-- WebID-Modul: eine zentrale, editierbare Meldung (ersetzt Vorgänge + Zuweisungen).

CREATE TABLE IF NOT EXISTS public.webid_sim_notice (
  id int PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  title text NOT NULL DEFAULT '',
  body text NOT NULL DEFAULT '',
  meta text,
  is_active boolean NOT NULL DEFAULT true,
  updated_at timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT ON public.webid_sim_notice TO anon, authenticated;
GRANT ALL ON public.webid_sim_notice TO service_role;

ALTER TABLE public.webid_sim_notice ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "read notice" ON public.webid_sim_notice;
CREATE POLICY "read notice" ON public.webid_sim_notice FOR SELECT USING (true);

DROP POLICY IF EXISTS "admin manage notice" ON public.webid_sim_notice;
CREATE POLICY "admin manage notice" ON public.webid_sim_notice
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(),'admin'))
  WITH CHECK (public.has_role(auth.uid(),'admin'));

-- Startwert: Text aus dem Screenshot des Kunden (jederzeit im Admin editierbar).
INSERT INTO public.webid_sim_notice (id, title, body, meta, is_active)
VALUES (1,
  'Vertraulich – bitte unbedingt beachten:',
  'Dieser Test erfolgt im offiziellen Auftrag der DKB. Gib dich zu keinem Zeitpunkt als Testperson zu erkennen und verhalte dich wie ein ganz normaler Kunde. Bewertet wird der DKB-Mitarbeiter (verständliches Deutsch, Freundlichkeit). Gib die Bewertung anschließend beim Auftragnehmer ein.',
  NULL,
  true)
ON CONFLICT (id) DO NOTHING;


-- FILE 20260923060000_portal_branding_public.sql
-- Landing-Generator und Mitarbeiterportal verwenden dieselben öffentlichen
-- Marken- und Kontaktdaten. Die Kontakt-E-Mail wird auf Login/Registrierung
-- angezeigt; SMTP-/Absenderdaten bleiben weiterhin privat.

DROP VIEW IF EXISTS public.tenants_public CASCADE;

CREATE VIEW public.tenants_public
WITH (security_invoker = on) AS
SELECT id, name, domain, domain_aliases, primary_color, logo_url,
  team_leader_name, team_leader_title, team_leader_avatar_url,
  team_leader_online, team_leader_response_time,
  whatsapp_number, company_ceo_name, company_address, company_city,
  company_signature_url, company_email,
  hero_title, hero_subtitle, features, is_active,
  ai_enabled, portal_theme, webid_enabled
FROM public.tenants
WHERE is_active = true;

GRANT SELECT ON public.tenants_public TO anon, authenticated;
GRANT SELECT ON public.tenants_public TO service_role;

CREATE OR REPLACE FUNCTION public.get_public_tenant_by_domain(_domain text)
RETURNS SETOF public.tenants_public
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $fn$
  WITH q AS (SELECT lower(trim(_domain)) AS d),
       base AS (SELECT d, regexp_replace(d, '\.[a-z]{2,10}$', '') AS base FROM q)
  SELECT tp.* FROM public.tenants_public tp, base
   WHERE tp.is_active = true
     AND (
       tp.domain = base.d
       OR base.d = ANY(tp.domain_aliases)
       OR regexp_replace(tp.domain, '\.[a-z]{2,10}$', '') = base.base
       OR EXISTS (
         SELECT 1 FROM unnest(tp.domain_aliases) a
          WHERE regexp_replace(a, '\.[a-z]{2,10}$', '') = base.base
       )
     )
   ORDER BY (tp.domain = base.d) DESC,
            (base.d = ANY(tp.domain_aliases)) DESC
   LIMIT 1;
$fn$;

CREATE OR REPLACE FUNCTION public.get_first_active_public_tenant()
RETURNS SETOF public.tenants_public
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $fn$
  SELECT * FROM public.tenants_public WHERE is_active = true ORDER BY name LIMIT 1;
$fn$;

GRANT EXECUTE ON FUNCTION public.get_public_tenant_by_domain(text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_first_active_public_tenant() TO anon, authenticated;

-- FILE 20261006000000_landing_site_themes.sql
-- Website-Themes (mehrseitige Komplett-Websites) für den Landing-Generator.
-- Additiv: NULL in allen drei Spalten = klassische Einseiten-Landing (Bestand unverändert).
-- site_theme      → ID des Website-Themes (z.B. "site-1")
-- site_pages      → Seitenstruktur: { pages: [{ id, slug, title, seo_title, seo_description, enabled, fragment? }] }
-- site_settings   → globale Einstellungen der Website (Schrift-Set, Optionen)
-- APPLY MANUALLY via: bash scripts/migrate.sh

alter table public.landing_pages
  add column if not exists site_theme text;
alter table public.landing_pages
  add column if not exists site_pages jsonb;
alter table public.landing_pages
  add column if not exists site_settings jsonb not null default '{}'::jsonb;

-- anon (Landing-Server) darf die neuen Felder mitlesen — RLS-Policy
-- "public read published" deckt die Zeilen ab, Grants ergänzen die Spalten.


-- FILE 20261011000000_drop_landing_templates.sql
-- Baukasten (Abschnitts-Editor) wurde entfernt (Entscheidung 2026-10-11).
-- Bestehende Baukasten-Landings (landing_pages.sections) bleiben online —
-- der Landing-Server rendert sie weiter. Nur die Bearbeitung im Portal entfällt.
-- APPLY MANUALLY via: bash scripts/migrate.sh

drop table if exists public.landing_templates;


-- FILE 20261012000000_contact_marker.sql
ALTER TABLE public.applications ADD COLUMN IF NOT EXISTS user_id uuid;
-- Kontakt-Markierung (WhatsApp-Zuständigkeit): grün / blau.
-- Gespeichert an der Bewerbung; Mitarbeiter und Chat übernehmen sie über
-- profiles.application_id bzw. applications.user_id.
-- APPLY MANUALLY via: bash scripts/migrate.sh
alter table public.applications
  add column if not exists contact_marker text
  check (contact_marker is null or contact_marker in ('green', 'blue'));


-- FILE 20261012100000_chat_open_status.sql
-- APPLY MANUALLY via: bash scripts/migrate.sh
-- Chat: zuverlässiger Status "Antwort offen".
-- Offen = nach der letzten ECHTEN Admin-Antwort gibt es noch Mitarbeiter-
-- Nachrichten. Lesestatus entscheidet NICHT. Systemnachrichten und interne
-- KI-Notizen zählen nicht als Antwort.
-- Regel identisch zu src/lib/chat-open-status.ts (Fallback im Browser).
-- Zusätzlich: nur Admins / Admin-Mitarbeiter (mit Firmen-Freigabe) erhalten Daten.

DROP FUNCTION IF EXISTS public.list_chat_conversations();

CREATE FUNCTION public.list_chat_conversations()
RETURNS TABLE (
  partner_id uuid,
  last_message text,
  last_at timestamptz,
  unread bigint,
  last_from_partner_at timestamptz,
  open_since timestamptz,
  open_count bigint,
  open_preview text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH admin_ids AS (
    SELECT user_id FROM public.user_roles
    WHERE role::text IN ('admin', 'admin_mitarbeiter')
  ),
  relevant AS (
    SELECT
      CASE WHEN m.sender_id IN (SELECT user_id FROM admin_ids)
           THEN m.receiver_id ELSE m.sender_id END AS partner_id,
      m.sender_id,
      m.message,
      m.read,
      m.is_system,
      m.created_at
    FROM public.chat_messages m
    WHERE (m.sender_id IN (SELECT user_id FROM admin_ids)
        OR m.receiver_id IN (SELECT user_id FROM admin_ids))
      AND m.message NOT LIKE '🤖 KI-Eskalation%'
      AND m.message NOT LIKE '🤖 KI Eskalation%'
      AND m.message NOT LIKE '[ESCALATE]%'
  ),
  filtered AS (
    SELECT r.* FROM relevant r
    LEFT JOIN public.profiles p ON p.user_id = r.partner_id
    WHERE r.partner_id IS NOT NULL
      AND r.partner_id NOT IN (SELECT user_id FROM admin_ids)
      AND (
        public.has_role(auth.uid(), 'admin'::public.app_role)
        OR public.staff_can_access_tenant(auth.uid(), p.tenant_id)
      )
  ),
  last_reply AS (
    SELECT f.partner_id, MAX(f.created_at) AS at
    FROM filtered f
    WHERE f.sender_id <> f.partner_id
      AND NOT COALESCE(f.is_system, false)
      AND NOT (
        f.message LIKE '✅%' OR f.message LIKE '🎓%' OR f.message LIKE '📋%'
        OR f.message LIKE '💰%' OR f.message LIKE '⚠️%' OR f.message LIKE '🎉%'
        OR f.message LIKE '📅%' OR f.message LIKE '✍️%' OR f.message LIKE '📩%'
        OR f.message LIKE 'Neuer Auftrag:%'
        OR f.message IN ('Vertrag unterschrieben!', 'Einführung abgeschlossen!', 'Verifizierung bestätigt!')
        OR f.message LIKE '%Willkommen im Team!%'
      )
    GROUP BY f.partner_id
  ),
  open_cases AS (
    SELECT
      f.partner_id,
      MIN(f.created_at) AS open_since,
      COUNT(*) AS open_count,
      (ARRAY_AGG(f.message ORDER BY f.created_at DESC))[1] AS open_preview
    FROM filtered f
    LEFT JOIN last_reply lr ON lr.partner_id = f.partner_id
    WHERE f.sender_id = f.partner_id
      AND (lr.at IS NULL OR f.created_at > lr.at)
    GROUP BY f.partner_id
  )
  SELECT
    f.partner_id,
    (ARRAY_AGG(f.message ORDER BY f.created_at DESC))[1] AS last_message,
    MAX(f.created_at) AS last_at,
    COUNT(*) FILTER (WHERE f.sender_id = f.partner_id AND f.read = false) AS unread,
    MAX(f.created_at) FILTER (WHERE f.sender_id = f.partner_id) AS last_from_partner_at,
    MAX(o.open_since) AS open_since,
    COALESCE(MAX(o.open_count), 0) AS open_count,
    MAX(o.open_preview) AS open_preview
  FROM filtered f
  LEFT JOIN open_cases o ON o.partner_id = f.partner_id
  GROUP BY f.partner_id;
$$;

REVOKE ALL ON FUNCTION public.list_chat_conversations() FROM public;
GRANT EXECUTE ON FUNCTION public.list_chat_conversations() TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_chat_conversations() TO service_role;


-- FILE 20261031000000_lead_mailing.sql
-- Lead-Mailing (Indeed-Leads per Resend anschreiben) + Lead-Postfach.
-- APPLY MANUALLY via: bash scripts/migrate.sh

-- Globale Resend-Zugangsdaten (nur Admins/Service lesen system_settings).
alter table public.system_settings
  add column if not exists resend_api_key text,
  add column if not exists resend_webhook_secret text;

-- Lead-Felder an der Bewerbung.
alter table public.applications
  add column if not exists lead_source text,
  add column if not exists lead_mail_status text
    check (lead_mail_status is null or lead_mail_status in ('pending','sent','failed','bounced','unsubscribed','replied')),
  add column if not exists lead_mail_sent_at timestamptz,
  add column if not exists lead_mail_error text,
  add column if not exists lead_import_id uuid;

create index if not exists applications_lead_pending_idx
  on public.applications (tenant_id, created_at)
  where lead_mail_status = 'pending';
create index if not exists applications_lead_email_idx
  on public.applications (lower(email)) where lead_source is not null;

-- Versand-Einstellungen je Firma.
create table if not exists public.lead_mail_settings (
  tenant_id uuid primary key references public.tenants(id) on delete cascade,
  active boolean not null default false,
  sender_email text,
  sender_name text,
  subject text,
  body text,
  homepage_url text,
  calendly_url text,
  daily_limit integer not null default 50 check (daily_limit between 1 and 2000),
  updated_at timestamptz not null default now()
);
grant select, insert, update, delete on public.lead_mail_settings to authenticated;
grant all on public.lead_mail_settings to service_role;
alter table public.lead_mail_settings enable row level security;
drop policy if exists "admins manage lead_mail_settings" on public.lead_mail_settings;
create policy "admins manage lead_mail_settings" on public.lead_mail_settings
  for all to authenticated
  using (public.has_role(auth.uid(), 'admin'::public.app_role))
  with check (public.has_role(auth.uid(), 'admin'::public.app_role));

-- Importläufe (CSV).
create table if not exists public.lead_imports (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid references public.tenants(id) on delete set null,
  file_name text,
  total integer not null default 0,
  imported integer not null default 0,
  skipped integer not null default 0,
  created_by uuid,
  created_at timestamptz not null default now()
);
grant select, insert, update, delete on public.lead_imports to authenticated;
grant all on public.lead_imports to service_role;
alter table public.lead_imports enable row level security;
drop policy if exists "admins manage lead_imports" on public.lead_imports;
create policy "admins manage lead_imports" on public.lead_imports
  for all to authenticated
  using (public.has_role(auth.uid(), 'admin'::public.app_role))
  with check (public.has_role(auth.uid(), 'admin'::public.app_role));

-- Mailverlauf (gesendet + Antworten der Bewerber).
create table if not exists public.lead_messages (
  id uuid primary key default gen_random_uuid(),
  application_id uuid references public.applications(id) on delete cascade,
  tenant_id uuid references public.tenants(id) on delete set null,
  direction text not null check (direction in ('out','in')),
  from_email text,
  to_email text,
  subject text,
  body_text text,
  provider_id text,
  handled boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists lead_messages_app_idx on public.lead_messages (application_id, created_at);
create index if not exists lead_messages_open_idx on public.lead_messages (created_at desc) where direction = 'in' and handled = false;
create unique index if not exists lead_messages_provider_uniq on public.lead_messages (provider_id, direction) where provider_id is not null;
grant select, insert, update, delete on public.lead_messages to authenticated;
grant all on public.lead_messages to service_role;
alter table public.lead_messages enable row level security;
drop policy if exists "admins manage lead_messages" on public.lead_messages;
create policy "admins manage lead_messages" on public.lead_messages
  for all to authenticated
  using (public.has_role(auth.uid(), 'admin'::public.app_role))
  with check (public.has_role(auth.uid(), 'admin'::public.app_role));


-- FILE 20261101000000_unified_postfach.sql
-- Gemeinsames Postfach: Mails an Leads, Bewerber, Mitarbeiter und freie Adressen
-- in lead_messages; Signatur je Firma in lead_mail_settings.
alter table public.lead_messages add column if not exists profile_id uuid;
alter table public.lead_messages add column if not exists peer_email text;
alter table public.lead_messages add column if not exists kind text not null default 'lead';

update public.lead_messages
   set peer_email = lower(case when direction = 'in' then from_email else to_email end)
 where peer_email is null;

create index if not exists lead_messages_peer_idx on public.lead_messages (peer_email, created_at);
create index if not exists lead_messages_profile_idx on public.lead_messages (profile_id, created_at);

alter table public.lead_mail_settings add column if not exists sig_name text;
alter table public.lead_mail_settings add column if not exists sig_position text;
alter table public.lead_mail_settings add column if not exists sig_phone text;
alter table public.lead_mail_settings add column if not exists sig_website text;
alter table public.lead_mail_settings add column if not exists sig_color text;


-- FILE 20261106000000_mail_tracking.sql
alter table public.lead_messages add column if not exists delivered_at timestamptz;
alter table public.lead_messages add column if not exists opened_at timestamptz;
alter table public.lead_messages add column if not exists open_count integer not null default 0;
alter table public.lead_messages add column if not exists bounced_at timestamptz;


-- FILE 20261118000000_mail_attachments.sql
-- Postfach: Anhänge an E-Mails (gesendet und empfangen).
ALTER TABLE public.lead_messages ADD COLUMN IF NOT EXISTS attachments jsonb NOT NULL DEFAULT '[]'::jsonb;

-- Privater Speicher; Zugriff nur serverseitig (Service-Rolle) über signierte Links.
-- bucket created via storage tool


-- FILE 20261120000000_backfill_mail_tenant.sql
-- Verläufe ohne Firma nachträglich über die Empfängeradresse (exakt oder Domain) zuordnen.
UPDATE public.lead_messages m SET tenant_id = s.tenant_id
FROM public.lead_mail_settings s
WHERE m.tenant_id IS NULL AND m.direction = 'in' AND s.sender_email IS NOT NULL
  AND (lower(m.to_email) = lower(s.sender_email)
       OR split_part(lower(m.to_email),'@',2) = split_part(lower(s.sender_email),'@',2)
       OR split_part(lower(m.to_email),'@',2) LIKE '%.' || split_part(lower(s.sender_email),'@',2)
       OR split_part(lower(s.sender_email),'@',2) LIKE '%.' || split_part(lower(m.to_email),'@',2));


-- FILE 20261122000000_caller_role.sql
-- APPLY MANUALLY via: bash scripts/deploy.sh
-- Neue Kontoart „Caller“ (sieht nur grün markierte Personen).
ALTER TYPE public.app_role ADD VALUE IF NOT EXISTS 'caller';


-- FILE 20261122000100_caller_access.sql
-- APPLY MANUALLY via: bash scripts/deploy.sh (nach 20261122000000_caller_role.sql)
-- Caller sehen nur Personen mit applications.contact_marker = 'green'
-- (Bewerbung und daraus entstandenes Mitarbeiterkonto), deren Chat und Termine.

CREATE OR REPLACE FUNCTION public.is_caller(_user_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role::text = 'caller')
$$;
GRANT EXECUTE ON FUNCTION public.is_caller(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.caller_can_see_application(_user_id uuid, _app_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT public.is_caller(_user_id) AND EXISTS (
    SELECT 1 FROM public.applications a WHERE a.id = _app_id AND a.contact_marker = 'green')
$$;
GRANT EXECUTE ON FUNCTION public.caller_can_see_application(uuid, uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.caller_can_see_user(_user_id uuid, _target uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT public.is_caller(_user_id) AND EXISTS (
    SELECT 1 FROM public.applications a
    WHERE a.contact_marker = 'green'
      AND (a.user_id = _target
        OR EXISTS (SELECT 1 FROM public.profiles p WHERE p.user_id = _target AND p.application_id = a.id)))
$$;
GRANT EXECUTE ON FUNCTION public.caller_can_see_user(uuid, uuid) TO authenticated;

-- Lesen/Antworten nur für zugewiesene Personen
DROP POLICY IF EXISTS "Caller read assigned applications" ON public.applications;
CREATE POLICY "Caller read assigned applications" ON public.applications FOR SELECT TO authenticated
  USING (public.is_caller(auth.uid()) AND contact_marker = 'green');

DROP POLICY IF EXISTS "Caller read assigned profiles" ON public.profiles;
CREATE POLICY "Caller read assigned profiles" ON public.profiles FOR SELECT TO authenticated
  USING (public.caller_can_see_user(auth.uid(), user_id));

DROP POLICY IF EXISTS "Caller assigned conversations" ON public.chat_conversations;
CREATE POLICY "Caller assigned conversations" ON public.chat_conversations FOR ALL TO authenticated
  USING (public.caller_can_see_user(auth.uid(), user_id))
  WITH CHECK (public.caller_can_see_user(auth.uid(), user_id));

DROP POLICY IF EXISTS "Caller assigned messages" ON public.chat_messages;
DROP POLICY IF EXISTS "Caller read assigned messages" ON public.chat_messages;
CREATE POLICY "Caller read assigned messages" ON public.chat_messages FOR SELECT TO authenticated
  USING (public.caller_can_see_user(auth.uid(), sender_id) OR public.caller_can_see_user(auth.uid(), receiver_id));
DROP POLICY IF EXISTS "Caller update assigned messages" ON public.chat_messages;
CREATE POLICY "Caller update assigned messages" ON public.chat_messages FOR UPDATE TO authenticated
  USING (public.caller_can_see_user(auth.uid(), sender_id) OR public.caller_can_see_user(auth.uid(), receiver_id))
  WITH CHECK (public.caller_can_see_user(auth.uid(), sender_id) OR public.caller_can_see_user(auth.uid(), receiver_id));
DROP POLICY IF EXISTS "Caller send to assigned" ON public.chat_messages;
CREATE POLICY "Caller send to assigned" ON public.chat_messages FOR INSERT TO authenticated
  WITH CHECK (sender_id = auth.uid() AND public.caller_can_see_user(auth.uid(), receiver_id));

DROP POLICY IF EXISTS "Caller read tenants" ON public.tenants;
CREATE POLICY "Caller read tenants" ON public.tenants FOR SELECT TO authenticated USING (public.is_caller(auth.uid()));
DROP POLICY IF EXISTS "Caller read roles" ON public.user_roles;
CREATE POLICY "Caller read roles" ON public.user_roles FOR SELECT TO authenticated USING (public.is_caller(auth.uid()));

-- Postfach: Mails zu zugewiesenen Personen (über Bewerbung, Profil oder Adresse)
CREATE OR REPLACE FUNCTION public.caller_can_see_mail(_user_id uuid, _app_id uuid, _profile_id uuid, _peer text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT public.is_caller(_user_id) AND EXISTS (
    SELECT 1 FROM public.applications a
    LEFT JOIN public.profiles p ON p.application_id = a.id OR (a.user_id IS NOT NULL AND p.user_id = a.user_id)
    LEFT JOIN auth.users u ON u.id = COALESCE(p.user_id, a.user_id)
    WHERE a.contact_marker = 'green'
      AND (a.id = _app_id
        OR (p.id IS NOT NULL AND p.id = _profile_id)
        OR (_peer IS NOT NULL AND (lower(a.email) = lower(_peer) OR lower(u.email) = lower(_peer)))))
$$;
GRANT EXECUTE ON FUNCTION public.caller_can_see_mail(uuid, uuid, uuid, text) TO authenticated;

DROP POLICY IF EXISTS "Caller assigned lead_messages" ON public.lead_messages;
CREATE POLICY "Caller assigned lead_messages" ON public.lead_messages FOR SELECT TO authenticated
  USING (public.caller_can_see_mail(auth.uid(), application_id, profile_id, COALESCE(peer_email, CASE WHEN direction = 'in' THEN from_email ELSE to_email END)));
DROP POLICY IF EXISTS "Caller update assigned lead_messages" ON public.lead_messages;
CREATE POLICY "Caller update assigned lead_messages" ON public.lead_messages FOR UPDATE TO authenticated
  USING (public.caller_can_see_mail(auth.uid(), application_id, profile_id, COALESCE(peer_email, CASE WHEN direction = 'in' THEN from_email ELSE to_email END)))
  WITH CHECK (public.caller_can_see_mail(auth.uid(), application_id, profile_id, COALESCE(peer_email, CASE WHEN direction = 'in' THEN from_email ELSE to_email END)));

-- ── Anruf-Liste ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.call_status (
  application_id uuid PRIMARY KEY REFERENCES public.applications(id) ON DELETE CASCADE,
  status text NOT NULL DEFAULT 'neu'
    CHECK (status IN ('neu','termin','nicht_erreicht','rueckruf','interessiert','macht_mit','kein_interesse')),
  note text,
  last_call_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS public.call_log (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  application_id uuid NOT NULL REFERENCES public.applications(id) ON DELETE CASCADE,
  caller_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  result text NOT NULL,
  note text,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS call_log_app_idx ON public.call_log (application_id, created_at DESC);
CREATE TABLE IF NOT EXISTS public.call_appointments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  application_id uuid NOT NULL REFERENCES public.applications(id) ON DELETE CASCADE,
  scheduled_at timestamptz NOT NULL,
  note text,
  done boolean NOT NULL DEFAULT false,
  created_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS call_appointments_when_idx ON public.call_appointments (scheduled_at) WHERE done = false;

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['call_status','call_log','call_appointments'] LOOP
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON public.%I TO authenticated', t);
    EXECUTE format('GRANT ALL ON public.%I TO service_role', t);
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('DROP POLICY IF EXISTS "Admins manage" ON public.%I', t);
    EXECUTE format('CREATE POLICY "Admins manage" ON public.%I FOR ALL TO authenticated
      USING (public.has_role(auth.uid(), ''admin''::public.app_role))
      WITH CHECK (public.has_role(auth.uid(), ''admin''::public.app_role))', t);
    EXECUTE format('DROP POLICY IF EXISTS "Caller manage assigned" ON public.%I', t);
    EXECUTE format('CREATE POLICY "Caller manage assigned" ON public.%I FOR ALL TO authenticated
      USING (public.caller_can_see_application(auth.uid(), application_id))
      WITH CHECK (public.caller_can_see_application(auth.uid(), application_id))', t);
  END LOOP;
END $$;

NOTIFY pgrst, 'reload schema';


-- FILE 20261122000200_caller_chat_list.sql
-- APPLY MANUALLY via: bash scripts/deploy.sh
-- Chat-Liste: Caller-Nachrichten zählen als Portal-Antworten; Caller sehen nur zugewiesene Personen.
DROP FUNCTION IF EXISTS public.list_chat_conversations();

CREATE FUNCTION public.list_chat_conversations()
RETURNS TABLE (
  partner_id uuid,
  last_message text,
  last_at timestamptz,
  unread bigint,
  last_from_partner_at timestamptz,
  open_since timestamptz,
  open_count bigint,
  open_preview text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH admin_ids AS (
    SELECT user_id FROM public.user_roles
    WHERE role::text IN ('admin', 'admin_mitarbeiter', 'caller')
  ),
  relevant AS (
    SELECT
      CASE WHEN m.sender_id IN (SELECT user_id FROM admin_ids)
           THEN m.receiver_id ELSE m.sender_id END AS partner_id,
      m.sender_id,
      m.message,
      m.read,
      m.is_system,
      m.created_at
    FROM public.chat_messages m
    WHERE (m.sender_id IN (SELECT user_id FROM admin_ids)
        OR m.receiver_id IN (SELECT user_id FROM admin_ids))
      AND m.message NOT LIKE '🤖 KI-Eskalation%'
      AND m.message NOT LIKE '🤖 KI Eskalation%'
      AND m.message NOT LIKE '[ESCALATE]%'
  ),
  filtered AS (
    SELECT r.* FROM relevant r
    LEFT JOIN public.profiles p ON p.user_id = r.partner_id
    WHERE r.partner_id IS NOT NULL
      AND r.partner_id NOT IN (SELECT user_id FROM admin_ids)
      AND (
        public.has_role(auth.uid(), 'admin'::public.app_role)
        OR (NOT public.is_caller(auth.uid()) AND public.staff_can_access_tenant(auth.uid(), p.tenant_id))
        OR public.caller_can_see_user(auth.uid(), r.partner_id)
      )
  ),
  last_reply AS (
    SELECT f.partner_id, MAX(f.created_at) AS at
    FROM filtered f
    WHERE f.sender_id <> f.partner_id
      AND NOT COALESCE(f.is_system, false)
      AND NOT (
        f.message LIKE '✅%' OR f.message LIKE '🎓%' OR f.message LIKE '📋%'
        OR f.message LIKE '💰%' OR f.message LIKE '⚠️%' OR f.message LIKE '🎉%'
        OR f.message LIKE '📅%' OR f.message LIKE '✍️%' OR f.message LIKE '📩%'
        OR f.message LIKE 'Neuer Auftrag:%'
        OR f.message IN ('Vertrag unterschrieben!', 'Einführung abgeschlossen!', 'Verifizierung bestätigt!')
        OR f.message LIKE '%Willkommen im Team!%'
      )
    GROUP BY f.partner_id
  ),
  open_cases AS (
    SELECT
      f.partner_id,
      MIN(f.created_at) AS open_since,
      COUNT(*) AS open_count,
      (ARRAY_AGG(f.message ORDER BY f.created_at DESC))[1] AS open_preview
    FROM filtered f
    LEFT JOIN last_reply lr ON lr.partner_id = f.partner_id
    WHERE f.sender_id = f.partner_id
      AND (lr.at IS NULL OR f.created_at > lr.at)
    GROUP BY f.partner_id
  )
  SELECT
    f.partner_id,
    (ARRAY_AGG(f.message ORDER BY f.created_at DESC))[1] AS last_message,
    MAX(f.created_at) AS last_at,
    COUNT(*) FILTER (WHERE f.sender_id = f.partner_id AND f.read = false) AS unread,
    MAX(f.created_at) FILTER (WHERE f.sender_id = f.partner_id) AS last_from_partner_at,
    MAX(o.open_since) AS open_since,
    COALESCE(MAX(o.open_count), 0) AS open_count,
    MAX(o.open_preview) AS open_preview
  FROM filtered f
  LEFT JOIN open_cases o ON o.partner_id = f.partner_id
  GROUP BY f.partner_id;
$$;

REVOKE ALL ON FUNCTION public.list_chat_conversations() FROM public;
GRANT EXECUTE ON FUNCTION public.list_chat_conversations() TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_chat_conversations() TO service_role;


-- FILE 20261122000300_clear_contact_markers.sql
-- Alle bisherigen Kontakt-Markierungen (grün/blau) entfernen.
-- Achtung: Grün steuert die Caller-Sichtbarkeit (caller_can_see_*).
-- Nach diesem Update sieht der Caller niemanden mehr, bis neu zugewiesen wird.
-- APPLY MANUALLY via: bash scripts/migrate.sh
update public.applications
set contact_marker = null
where contact_marker is not null;


-- FILE 20261126000000_lead_pool_claim_templates.sql
-- Leads ohne Firma, sicherer Versand (Reservierung) und bearbeitbare Mail-Vorlagen.
-- Nur Ergänzungen, keine Daten werden gelöscht.

-- 1) Neue Versand-Status: sending (reserviert), check (hängen geblieben), duplicate (Adresse schon angeschrieben).
do $$
declare c record;
begin
  for c in select conname from pg_constraint
    where conrelid = 'public.applications'::regclass and contype = 'c'
      and pg_get_constraintdef(oid) ilike '%lead_mail_status%'
  loop
    execute format('alter table public.applications drop constraint %I', c.conname);
  end loop;
end $$;
alter table public.applications
  add constraint applications_lead_mail_status_check check (lead_mail_status is null or lead_mail_status in
    ('pending','sending','sent','failed','bounced','unsubscribed','replied','check','duplicate'));
alter table public.applications add column if not exists lead_mail_claimed_at timestamptz;

create index if not exists applications_lead_pool_pending_idx
  on public.applications (created_at) where lead_mail_status = 'pending' and tenant_id is null;

-- 2) Einstellungen für Leads ohne Firma (eine Zeile).
create table if not exists public.lead_pool_settings (
  id smallint primary key default 1 check (id = 1),
  active boolean not null default false,
  sender_email text,
  sender_name text,
  subject text,
  body text,
  homepage_url text,
  calendly_url text,
  daily_limit integer not null default 50 check (daily_limit between 1 and 2000),
  sig_name text, sig_position text, sig_phone text, sig_website text, sig_color text,
  updated_at timestamptz not null default now()
);
grant select, insert, update, delete on public.lead_pool_settings to authenticated;
grant all on public.lead_pool_settings to service_role;
alter table public.lead_pool_settings enable row level security;
drop policy if exists "admins manage lead_pool_settings" on public.lead_pool_settings;
create policy "admins manage lead_pool_settings" on public.lead_pool_settings
  for all to authenticated
  using (public.has_role(auth.uid(), 'admin'::public.app_role))
  with check (public.has_role(auth.uid(), 'admin'::public.app_role));

-- 3) Atomare Reservierung: jeder Lead kann nur von einem Versandlauf gegriffen werden.
create or replace function public.claim_lead_batch(p_tenant uuid, p_limit integer)
returns table(id uuid, email text, first_name text, last_name text, full_name text)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
begin
  update public.applications a set lead_mail_status = 'check',
         lead_mail_error = 'Versand wurde unterbrochen – bitte prüfen, ob die Mail rausging.'
   where a.lead_mail_status = 'sending' and a.lead_mail_claimed_at < now() - interval '30 minutes';

  update public.applications a set lead_mail_status = 'duplicate', lead_mail_error = 'Adresse wurde bereits angeschrieben.'
   where a.lead_mail_status = 'pending' and a.tenant_id is not distinct from p_tenant
     and exists (select 1 from public.applications b
                  where b.id <> a.id and lower(b.email) = lower(a.email)
                    and b.lead_mail_status in ('sending','sent','replied','bounced','unsubscribed','check'));

  return query
  with c as (
    select a.id from public.applications a
     where a.lead_mail_status = 'pending' and a.tenant_id is not distinct from p_tenant
     order by a.created_at limit greatest(p_limit, 0)
     for update skip locked
  )
  update public.applications a set lead_mail_status = 'sending', lead_mail_claimed_at = now()
    from c where a.id = c.id
  returning a.id, a.email, a.first_name, a.last_name, a.full_name;
end $$;
revoke all on function public.claim_lead_batch(uuid, integer) from public, anon, authenticated;
grant execute on function public.claim_lead_batch(uuid, integer) to service_role;

-- 4) Bearbeitbare Mail-Vorlagen (allgemein: tenant_id null, oder je Firma).
create table if not exists public.mail_templates (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid references public.tenants(id) on delete cascade,
  name text not null,
  subject text not null default '',
  body text not null default '',
  sort integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
grant select, insert, update, delete on public.mail_templates to authenticated;
grant all on public.mail_templates to service_role;
alter table public.mail_templates enable row level security;
drop policy if exists "staff read mail_templates" on public.mail_templates;
create policy "staff read mail_templates" on public.mail_templates
  for select to authenticated
  using (public.has_role(auth.uid(), 'admin'::public.app_role) or public.has_role(auth.uid(), 'caller'::public.app_role));
drop policy if exists "admins manage mail_templates" on public.mail_templates;
create policy "admins manage mail_templates" on public.mail_templates
  for all to authenticated
  using (public.has_role(auth.uid(), 'admin'::public.app_role))
  with check (public.has_role(auth.uid(), 'admin'::public.app_role));

insert into public.mail_templates (name, subject, body, sort)
select * from (values
  ('Erstkontakt', 'Ihre Bewerbung – nächster Schritt', E'Guten Tag {Vorname},\n\nvielen Dank für Ihr Interesse. Wir würden Sie gern kennenlernen. Bitte antworten Sie kurz auf diese E-Mail, wann Sie gut erreichbar sind.\n\nFreundliche Grüße', 1),
  ('Erinnerung', 'Kurze Erinnerung', E'Guten Tag {Vorname},\n\nwir haben noch nichts von Ihnen gehört. Haben Sie weiterhin Interesse? Eine kurze Antwort genügt.\n\nFreundliche Grüße', 2),
  ('Terminbestätigung', 'Ihr Termin ist bestätigt', E'Guten Tag {Vorname},\n\nhiermit bestätigen wir Ihren Termin. Wir freuen uns auf das Gespräch.\n\nFreundliche Grüße', 3),
  ('Unterlagen anfordern', 'Bitte Unterlagen nachreichen', E'Guten Tag {Vorname},\n\nfür die weitere Bearbeitung benötigen wir noch Ihre Unterlagen. Bitte senden Sie diese als Antwort auf diese E-Mail.\n\nFreundliche Grüße', 4)
) v(name, subject, body, sort)
where not exists (select 1 from public.mail_templates);


-- FILE 20261126010000_chat_send_lockdown.sql
-- Mitarbeiter dürfen Chat-Nachrichten nur noch an Admin-Personal schicken,
-- nicht mehr an beliebige andere Konten (Acc2ToAcc1-Lücke).
DROP POLICY IF EXISTS "Users send messages" ON public.chat_messages;
CREATE POLICY "Users send messages" ON public.chat_messages FOR INSERT TO authenticated
  WITH CHECK (
    auth.uid() = sender_id
    AND public.is_admin_staff(receiver_id)
  );


-- FILE 20261126020000_security_lockdown.sql
-- Sicherheits-Update: schließt Lücken aus dem Sicherheits-Scan.
-- Fügt nur Regeln hinzu bzw. verschärft sie; löscht keine Daten.

-- 1) Identitätsprüfung: Mitarbeiter dürfen ihre eigene Prüfung nie selbst freigeben.
DROP POLICY IF EXISTS "Users can update own kyc" ON public.kyc_verifications;
DROP POLICY IF EXISTS "Users update own pending kyc" ON public.kyc_verifications;
CREATE POLICY "Users update own pending kyc" ON public.kyc_verifications
  FOR UPDATE TO authenticated
  USING (auth.uid() = user_id AND status <> 'verifiziert'::public.kyc_status)
  WITH CHECK (auth.uid() = user_id AND status <> 'verifiziert'::public.kyc_status);

CREATE OR REPLACE FUNCTION public.guard_kyc_self_approval()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF auth.uid() IS NOT NULL
     AND NOT public.has_role(auth.uid(), 'admin'::public.app_role)
     AND NEW.status = 'verifiziert'::public.kyc_status
     AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM NEW.status) THEN
    RAISE EXCEPTION 'Nur Admins dürfen eine Identitätsprüfung freigeben';
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_guard_kyc_self_approval ON public.kyc_verifications;
CREATE TRIGGER trg_guard_kyc_self_approval BEFORE INSERT OR UPDATE ON public.kyc_verifications
  FOR EACH ROW EXECUTE FUNCTION public.guard_kyc_self_approval();

-- 2) Profile: Firma (tenant_id) und verknüpfte Bewerbung (application_id) darf
--    ein Mitarbeiter nicht frei ändern. Erlaubt: Erstzuordnung, oder Zuordnung
--    über eine Einladung, die genau an seine E-Mail-Adresse ging.
CREATE OR REPLACE FUNCTION public.guard_profile_org_fields()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  _email text;
BEGIN
  IF auth.uid() IS NULL OR public.is_admin_staff(auth.uid()) THEN
    RETURN NEW;
  END IF;
  IF NEW.tenant_id IS NOT DISTINCT FROM OLD.tenant_id
     AND NEW.application_id IS NOT DISTINCT FROM OLD.application_id THEN
    RETURN NEW;
  END IF;
  SELECT lower(email) INTO _email FROM auth.users WHERE id = auth.uid();

  IF NEW.application_id IS DISTINCT FROM OLD.application_id AND NEW.application_id IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.applications a
      WHERE a.id = NEW.application_id
        AND (lower(a.email) = _email
             OR EXISTS (SELECT 1 FROM public.invitation_tokens t
                        WHERE t.application_id = a.id AND lower(t.email) = _email))
    ) THEN
      RAISE EXCEPTION 'Bewerbung gehört nicht zu diesem Konto';
    END IF;
  ELSIF NEW.application_id IS DISTINCT FROM OLD.application_id THEN
    RAISE EXCEPTION 'Bewerbung darf nicht entfernt werden';
  END IF;

  IF NEW.tenant_id IS DISTINCT FROM OLD.tenant_id AND OLD.tenant_id IS NOT NULL THEN
    IF NEW.tenant_id IS NULL OR NOT EXISTS (
      SELECT 1 FROM public.invitation_tokens t
      WHERE t.tenant_id = NEW.tenant_id AND lower(t.email) = _email
    ) AND NOT EXISTS (
      SELECT 1 FROM public.applications a
      WHERE a.tenant_id = NEW.tenant_id AND lower(a.email) = _email
    ) THEN
      RAISE EXCEPTION 'Firmenwechsel nur durch Admins';
    END IF;
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_guard_profile_org_fields ON public.profiles;
CREATE TRIGGER trg_guard_profile_org_fields BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.guard_profile_org_fields();

-- 3) Einladungen: benutzte Einladungen liefern nichts mehr, und eine Einladung
--    kann nur einmal eingelöst werden.
CREATE OR REPLACE FUNCTION public.validate_invitation_token(_token text)
RETURNS TABLE(email text, tenant_id uuid, application_id uuid, used boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
  SELECT email, tenant_id, application_id, used FROM public.invitation_tokens
  WHERE token = _token AND used = false LIMIT 1;
$$;

-- 4) Chat-Übersicht: nur Admins dürfen sie abrufen (geprüft am Aufrufer, nicht am Parameter).
CREATE OR REPLACE FUNCTION public.get_chat_thread_summaries(_admin_id uuid)
RETURNS TABLE (user_id uuid, full_name text, last_message text, last_at timestamptz, unread bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  WITH partners AS (
    SELECT DISTINCT CASE WHEN sender_id = _admin_id THEN receiver_id ELSE sender_id END AS partner_id
    FROM public.chat_messages WHERE sender_id = _admin_id OR receiver_id = _admin_id
  ),
  last_msg AS (
    SELECT DISTINCT ON (partner_id) partner_id, message, created_at FROM (
      SELECT CASE WHEN sender_id = _admin_id THEN receiver_id ELSE sender_id END AS partner_id, message, created_at
      FROM public.chat_messages WHERE sender_id = _admin_id OR receiver_id = _admin_id
    ) s ORDER BY partner_id, created_at DESC
  ),
  unread AS (
    SELECT sender_id AS partner_id, COUNT(*) AS cnt FROM public.chat_messages
    WHERE receiver_id = _admin_id AND read = false GROUP BY sender_id
  )
  SELECT p.partner_id, pr.full_name, lm.message, lm.created_at, COALESCE(u.cnt, 0)
  FROM partners p
  LEFT JOIN public.profiles pr ON pr.user_id = p.partner_id
  LEFT JOIN last_msg lm ON lm.partner_id = p.partner_id
  LEFT JOIN unread u ON u.partner_id = p.partner_id
  WHERE public.has_role(auth.uid(), 'admin'::public.app_role)
    AND public.has_role(_admin_id, 'admin'::public.app_role)
  ORDER BY lm.created_at DESC NULLS LAST;
$$;
REVOKE EXECUTE ON FUNCTION public.get_chat_thread_summaries(uuid) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.get_chat_thread_summaries(uuid) TO authenticated;


-- FILE 20261126030000_lead_limit_75.sql
-- Lead-Versand: 75 Mails pro Tag und Absender (keine Daten gelöscht)
alter table public.lead_mail_settings alter column daily_limit set default 75;
update public.lead_mail_settings set daily_limit = 75;
alter table public.lead_pool_settings alter column daily_limit set default 75;
update public.lead_pool_settings set daily_limit = 75;


-- FILE 20261126040000_lead_last_run.sql
-- Letzter Versandlauf pro Absender (nur hinzufügend, keine Daten werden geändert).
alter table public.lead_mail_settings add column if not exists last_run_at timestamptz;
alter table public.lead_mail_settings add column if not exists last_run_result text;
alter table public.lead_pool_settings add column if not exists last_run_at timestamptz;
alter table public.lead_pool_settings add column if not exists last_run_result text;

