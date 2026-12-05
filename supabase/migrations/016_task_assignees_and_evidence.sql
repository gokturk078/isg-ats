BEGIN;
SET LOCAL lock_timeout = '5s';

-- Older deployments may already have the title column used by the task form.
ALTER TABLE public.tasks ADD COLUMN IF NOT EXISTS title text;

CREATE TABLE IF NOT EXISTS public.task_assignees (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  task_id uuid NOT NULL REFERENCES public.tasks(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  assigned_by uuid REFERENCES public.profiles(id),
  is_primary boolean DEFAULT false,
  assigned_at timestamptz DEFAULT now(),
  UNIQUE (task_id, user_id)
);
CREATE INDEX IF NOT EXISTS idx_task_assignees_profile ON public.task_assignees(user_id, task_id);
ALTER TABLE public.task_assignees ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.task_assignees FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.task_assignees TO authenticated, service_role;

INSERT INTO public.task_assignees (task_id, user_id)
SELECT id, responsible_id FROM public.tasks WHERE responsible_id IS NOT NULL
ON CONFLICT (task_id, user_id) DO NOTHING;

UPDATE public.task_assignees AS a SET is_primary = false
FROM public.tasks AS task
WHERE a.task_id = task.id AND task.responsible_id IS NOT NULL
  AND a.user_id <> task.responsible_id AND a.is_primary IS TRUE;
UPDATE public.task_assignees AS a SET is_primary = true
FROM public.tasks AS task
WHERE a.task_id = task.id AND a.user_id = task.responsible_id AND a.is_primary IS DISTINCT FROM true;

-- Keep the previous application working between migration and deployment.
CREATE SCHEMA IF NOT EXISTS task_access;
REVOKE ALL ON SCHEMA task_access FROM PUBLIC;
GRANT USAGE ON SCHEMA task_access TO authenticated;
GRANT USAGE ON SCHEMA task_access TO service_role;

CREATE OR REPLACE FUNCTION task_access.is_assignee(p_task_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.task_assignees
    WHERE task_id = p_task_id AND user_id = (SELECT auth.uid())
  );
$$;

CREATE OR REPLACE FUNCTION task_access.sync_legacy_assignee()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.responsible_id IS NOT DISTINCT FROM OLD.responsible_id THEN
      RETURN NEW;
    END IF;
    DELETE FROM public.task_assignees WHERE task_id = OLD.id AND user_id = OLD.responsible_id;
  END IF;
  IF NEW.responsible_id IS NOT NULL THEN
    UPDATE public.task_assignees SET is_primary = false WHERE task_id = NEW.id AND is_primary IS TRUE;
    INSERT INTO public.task_assignees (task_id, user_id, assigned_by, is_primary)
    VALUES (NEW.id, NEW.responsible_id, (SELECT auth.uid()), true)
    ON CONFLICT (task_id, user_id) DO UPDATE SET is_primary = true;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION task_access.is_assignee(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION task_access.is_assignee(uuid) TO authenticated;
REVOKE ALL ON FUNCTION task_access.sync_legacy_assignee() FROM PUBLIC;

DROP TRIGGER IF EXISTS tasks_sync_legacy_assignee ON public.tasks;
CREATE TRIGGER tasks_sync_legacy_assignee
  AFTER INSERT OR UPDATE OF responsible_id ON public.tasks
  FOR EACH ROW EXECUTE FUNCTION task_access.sync_legacy_assignee();

DROP POLICY IF EXISTS "Authenticated task assignees okuyabilir" ON public.task_assignees;
DROP POLICY IF EXISTS "Denetçi ve admin görevli ataması yapabilir" ON public.task_assignees;
DROP POLICY IF EXISTS "Denetçi ve admin görevli ataması silebilir" ON public.task_assignees;
DROP POLICY IF EXISTS "Denetçi ve admin görevli ataması güncelleyebilir" ON public.task_assignees;
DROP POLICY IF EXISTS "Görevi görenler atamaları görür" ON public.task_assignees;
CREATE POLICY "Görevi görenler atamaları görür" ON public.task_assignees
  FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.tasks WHERE id = task_id));

DROP POLICY IF EXISTS "Admins can view all tasks" ON public.tasks;
DROP POLICY IF EXISTS "Görevli çoklu atandığı görevleri görebilir" ON public.tasks;
DROP POLICY IF EXISTS "Görevli çoklu atandığı görevi güncelleyebilir" ON public.tasks;
DROP POLICY IF EXISTS "Görevli atandığı görevleri görebilir" ON public.tasks;
CREATE POLICY "Görevli atandığı görevleri görebilir" ON public.tasks
  FOR SELECT TO authenticated
  USING ((SELECT public.get_my_role()) = 'responsible' AND task_access.is_assignee(id));

DROP POLICY IF EXISTS "Görevli atandığı görevi güncelleyebilir" ON public.tasks;
CREATE POLICY "Görevli atandığı görevi güncelleyebilir" ON public.tasks
  FOR UPDATE TO authenticated
  USING ((SELECT public.get_my_role()) = 'responsible' AND task_access.is_assignee(id));

-- Assignees act on the shared status. The inspector and administrators edit the task.
CREATE OR REPLACE FUNCTION task_access.guard_assignee_update()
RETURNS trigger
LANGUAGE plpgsql SET search_path = ''
AS $$
BEGIN
  IF (SELECT public.get_my_role()) = 'responsible' AND (
    (to_jsonb(NEW) - ARRAY['status', 'completed_at', 'updated_at', 'viewed_at'])
      IS DISTINCT FROM
    (to_jsonb(OLD) - ARRAY['status', 'completed_at', 'updated_at', 'viewed_at'])
    OR (NEW.status IS DISTINCT FROM OLD.status AND NOT COALESCE(
      (OLD.status IN ('open', 'rejected') AND NEW.status = 'in_progress')
      OR (OLD.status IN ('open', 'in_progress', 'rejected') AND NEW.status = 'completed'),
      false
    ))
    OR (NEW.completed_at IS DISTINCT FROM OLD.completed_at AND
      NOT COALESCE(NEW.status = 'completed' AND OLD.status IN ('open', 'in_progress', 'rejected'), false))
  ) THEN
    RAISE EXCEPTION 'Görevli bu alanları veya durum geçişini değiştiremez.' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION task_access.guard_assignee_update() FROM PUBLIC;

DROP TRIGGER IF EXISTS tasks_guard_assignee_update ON public.tasks;
CREATE TRIGGER tasks_guard_assignee_update
  BEFORE UPDATE ON public.tasks
  FOR EACH ROW EXECUTE FUNCTION task_access.guard_assignee_update();

CREATE OR REPLACE FUNCTION public.update_task_status_on_assign()
RETURNS trigger
LANGUAGE plpgsql SET search_path = ''
AS $$
BEGIN
  IF NEW.responsible_id IS NOT NULL AND OLD.responsible_id IS NULL AND NEW.status = 'unassigned' THEN
    NEW.status := 'open';
  END IF;
  RETURN NEW;
END;
$$;

-- Allocate one serial number across all inspectors, including concurrent creates.
CREATE OR REPLACE FUNCTION public.generate_serial_number()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  day_prefix text := to_char(now(), 'YYYYMMDD');
  next_number bigint;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('isg_ats_task_serial'), day_prefix::integer);
  SELECT COALESCE(max(substring(serial_number FROM 9)::bigint), 0) + 1
  INTO next_number FROM public.tasks
  WHERE serial_number LIKE day_prefix || '%' AND serial_number ~ '^[0-9]{9,18}$';
  NEW.serial_number := day_prefix || lpad(next_number::text, greatest(4, length(next_number::text)), '0');
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.log_task_status_change()
RETURNS trigger
LANGUAGE plpgsql SET search_path = ''
AS $$
DECLARE
  status_text text;
BEGIN
  IF OLD.status IS DISTINCT FROM NEW.status THEN
    status_text := CASE NEW.status
      WHEN 'unassigned'  THEN 'Görev ataması kaldırıldı'
      WHEN 'open'        THEN '📋 Görev atandı ve açıldı'
      WHEN 'in_progress' THEN '🔄 Görev üzerinde çalışılıyor'
      WHEN 'completed'   THEN '✅ Görev tamamlandı'
      WHEN 'closed'      THEN '🔒 Görev kapatıldı'
      WHEN 'rejected'    THEN '❌ Görev reddedildi'
      ELSE NEW.status::text
    END;
    INSERT INTO public.task_actions (task_id, user_id, comment, is_system)
    VALUES (NEW.id, COALESCE((SELECT auth.uid()), NEW.responsible_id, NEW.inspector_id), status_text, true);
  END IF;
  RETURN NEW;
END;
$$;

-- The form and all assignments are saved in one transaction. A null task id creates a task.
CREATE OR REPLACE FUNCTION public.save_task_with_assignees(
  p_task_id uuid, p_task jsonb, p_assignee_ids uuid[]
)
RETURNS TABLE (task_id uuid, added_assignee_ids uuid[])
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  actor uuid := (SELECT auth.uid());
  actor_role public.user_role := (SELECT public.get_my_role());
  task_input public.tasks;
  saved_id uuid;
  current_task public.tasks;
  previous_ids uuid[] := ARRAY[]::uuid[];
  next_ids uuid[];
  primary_id uuid;
BEGIN
  IF actor IS NULL OR actor_role IS NULL OR actor_role NOT IN ('admin', 'inspector') THEN
    RAISE EXCEPTION 'Görevi kaydetme yetkiniz yok.' USING ERRCODE = '42501';
  END IF;

  IF p_task_id IS NOT NULL THEN
    SELECT * INTO current_task FROM public.tasks AS task
    WHERE task.id = p_task_id AND (actor_role = 'admin' OR task.inspector_id = actor)
    FOR UPDATE;
    IF NOT FOUND OR current_task.status = 'closed' THEN
      RAISE EXCEPTION 'Görev bulunamadı veya düzenlenemiyor.' USING ERRCODE = '42501';
    END IF;
    SELECT COALESCE(array_agg(a.user_id), ARRAY[]::uuid[]) INTO previous_ids
    FROM public.task_assignees AS a WHERE a.task_id = p_task_id;
  END IF;

  -- Null on edit means the user did not touch the assignment field.
  SELECT ARRAY(
    SELECT candidate.id
    FROM unnest(COALESCE(p_assignee_ids, previous_ids)) WITH ORDINALITY AS candidate(id, position)
    GROUP BY candidate.id ORDER BY min(candidate.position)
  ) INTO next_ids;
  IF EXISTS (
    SELECT 1 FROM unnest(next_ids) AS candidate(id)
    WHERE candidate.id IS NULL OR (
      NOT (candidate.id = ANY(previous_ids)) AND NOT EXISTS (
        SELECT 1 FROM public.profiles AS profile
        WHERE profile.id = candidate.id AND profile.is_active AND profile.role IN ('admin', 'responsible')
      )
    )
  ) THEN
    RAISE EXCEPTION 'Yalnızca etkin görevli veya yöneticiler atanabilir.' USING ERRCODE = '22023';
  END IF;

  primary_id := CASE WHEN current_task.responsible_id = ANY(next_ids)
    THEN current_task.responsible_id ELSE next_ids[1] END;
  task_input := jsonb_populate_record(current_task, p_task);

  IF p_task_id IS NULL THEN
    INSERT INTO public.tasks (
      serial_number, title, inspector_id, location_id, category_id, floor, exact_location,
      work_type, detection_method, description, severity, action_required, responsible_id, due_date, status
    ) VALUES (
      '', task_input.title, actor, task_input.location_id, task_input.category_id, task_input.floor,
      task_input.exact_location, task_input.work_type, COALESCE(task_input.detection_method, 'Saha Gözlem'),
      task_input.description, task_input.severity, task_input.action_required, primary_id, task_input.due_date,
      CASE WHEN primary_id IS NULL THEN 'unassigned'::public.task_status ELSE 'open'::public.task_status END
    ) RETURNING id INTO saved_id;
  ELSE
    UPDATE public.tasks AS task SET
      title = task_input.title, location_id = task_input.location_id, category_id = task_input.category_id,
      floor = task_input.floor, exact_location = task_input.exact_location, work_type = task_input.work_type,
      detection_method = task_input.detection_method, description = task_input.description,
      severity = task_input.severity, action_required = task_input.action_required,
      responsible_id = primary_id, due_date = task_input.due_date,
      status = CASE
        WHEN primary_id IS NOT NULL AND task.status = 'unassigned' THEN 'open'::public.task_status
        WHEN primary_id IS NULL AND cardinality(previous_ids) > 0 AND task.status = 'open'
          THEN 'unassigned'::public.task_status
        ELSE task.status
      END
    WHERE task.id = p_task_id RETURNING task.id INTO saved_id;
  END IF;

  DELETE FROM public.task_assignees AS a WHERE a.task_id = saved_id AND NOT (a.user_id = ANY(next_ids));
  INSERT INTO public.task_assignees (task_id, user_id, assigned_by)
  SELECT saved_id, candidate.id, actor FROM unnest(next_ids) AS candidate(id)
  WHERE NOT EXISTS (
    SELECT 1 FROM public.task_assignees AS a WHERE a.task_id = saved_id AND a.user_id = candidate.id
  );
  UPDATE public.task_assignees AS a SET is_primary = false
  WHERE a.task_id = saved_id AND a.user_id <> primary_id AND a.is_primary IS TRUE;
  UPDATE public.task_assignees AS a SET is_primary = true
  WHERE a.task_id = saved_id AND a.user_id = primary_id AND a.is_primary IS DISTINCT FROM true;

  RETURN QUERY SELECT saved_id, ARRAY(SELECT unnest(next_ids) EXCEPT SELECT unnest(previous_ids));
END;
$$;
REVOKE ALL ON FUNCTION public.save_task_with_assignees(uuid, jsonb, uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_task_with_assignees(uuid, jsonb, uuid[]) TO authenticated;

-- Note and completion status are committed together with a check for evidence uploaded by the actor.
CREATE OR REPLACE FUNCTION public.complete_task_with_evidence(p_task_id uuid, p_note text, p_paths text[])
RETURNS void
LANGUAGE plpgsql SET search_path = ''
AS $$
DECLARE
  actor uuid := (SELECT auth.uid());
  actor_role public.user_role := (SELECT public.get_my_role());
  saved_id uuid;
BEGIN
  IF actor IS NULL OR NOT COALESCE(actor_role = 'admin' OR
    (actor_role = 'responsible' AND task_access.is_assignee(p_task_id)), false) THEN
    RAISE EXCEPTION 'Görevi tamamlama yetkiniz yok.' USING ERRCODE = '42501';
  END IF;
  IF COALESCE(length(btrim(p_note)), 0) NOT BETWEEN 1 AND 2000 THEN
    RAISE EXCEPTION 'Geçerli bir tamamlama notu girin.' USING ERRCODE = '22023';
  END IF;
  IF NOT (
    EXISTS (SELECT 1 FROM public.task_photos WHERE task_id = p_task_id AND uploaded_by = actor
      AND photo_type = 'after' AND storage_path = ANY(p_paths))
    OR EXISTS (SELECT 1 FROM public.task_attachments WHERE task_id = p_task_id AND uploaded_by = actor
      AND storage_path = ANY(p_paths))
  ) THEN
    RAISE EXCEPTION 'En az bir tamamlama fotoğrafı veya dosyası gerekli.' USING ERRCODE = '22023';
  END IF;
  UPDATE public.tasks SET status = 'completed', completed_at = now()
  WHERE id = p_task_id AND status IN ('open', 'in_progress', 'rejected')
  RETURNING id INTO saved_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Görev başka bir kullanıcı tarafından güncellendi.' USING ERRCODE = 'P0001';
  END IF;
  INSERT INTO public.task_actions (task_id, user_id, comment, is_system)
  VALUES (saved_id, actor, '✅ Görev tamamlandı: ' || btrim(p_note), false);
END;
$$;
REVOKE ALL ON FUNCTION public.complete_task_with_evidence(uuid, text, text[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.complete_task_with_evidence(uuid, text, text[]) TO authenticated;

-- Match the existing private attachment bucket to task access and reject uploads to closed tasks.
DROP POLICY IF EXISTS "Yetkili kullanıcı ek yükleyebilir" ON public.task_attachments;
CREATE POLICY "Yetkili kullanıcı ek yükleyebilir" ON public.task_attachments
  FOR INSERT TO authenticated
  WITH CHECK (
    uploaded_by = (SELECT auth.uid())
    AND split_part(storage_path, '/', 1) = task_id::text
    AND EXISTS (SELECT 1 FROM public.tasks WHERE id = task_id AND status IS DISTINCT FROM 'closed')
  );

DROP POLICY IF EXISTS "Yetkili kullanıcı fotoğraf yükleyebilir" ON public.task_photos;
CREATE POLICY "Yetkili kullanıcı fotoğraf yükleyebilir" ON public.task_photos
  FOR INSERT TO authenticated
  WITH CHECK (
    uploaded_by = (SELECT auth.uid())
    AND split_part(storage_path, '/', 1) = task_id::text
    AND EXISTS (SELECT 1 FROM public.tasks WHERE id = task_id AND status IS DISTINCT FROM 'closed')
  );

DROP POLICY IF EXISTS "Görev ekleri yüklenebilir" ON storage.objects;
CREATE POLICY "Görev ekleri yüklenebilir" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'task-attachments'
    AND EXISTS (SELECT 1 FROM public.tasks
      WHERE id::text = (storage.foldername(name))[1] AND status IS DISTINCT FROM 'closed')
  );


DROP POLICY IF EXISTS "Görev ekleri güncellenebilir" ON storage.objects;
CREATE POLICY "Görev ekleri güncellenebilir" ON storage.objects
  FOR UPDATE TO authenticated
  USING (
    bucket_id = 'task-attachments'
    AND (owner_id = (SELECT auth.uid())::text OR (SELECT public.get_my_role()) = 'admin')
    AND EXISTS (SELECT 1 FROM public.tasks
      WHERE id::text = (storage.foldername(name))[1] AND status IS DISTINCT FROM 'closed')
  )
  WITH CHECK (
    bucket_id = 'task-attachments'
    AND EXISTS (SELECT 1 FROM public.tasks
      WHERE id::text = (storage.foldername(name))[1] AND status IS DISTINCT FROM 'closed')
  );

DROP POLICY IF EXISTS "Görev fotoğrafları yüklenebilir" ON storage.objects;
CREATE POLICY "Görev fotoğrafları yüklenebilir" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'task-photos'
    AND EXISTS (SELECT 1 FROM public.tasks
      WHERE id::text = (storage.foldername(name))[1] AND status IS DISTINCT FROM 'closed')
  );


DROP POLICY IF EXISTS "Görev fotoğrafları güncellenebilir" ON storage.objects;
CREATE POLICY "Görev fotoğrafları güncellenebilir" ON storage.objects
  FOR UPDATE TO authenticated
  USING (
    bucket_id = 'task-photos'
    AND (owner_id = (SELECT auth.uid())::text OR (SELECT public.get_my_role()) = 'admin')
    AND EXISTS (SELECT 1 FROM public.tasks
      WHERE id::text = (storage.foldername(name))[1] AND status IS DISTINCT FROM 'closed')
  )
  WITH CHECK (
    bucket_id = 'task-photos'
    AND EXISTS (SELECT 1 FROM public.tasks
      WHERE id::text = (storage.foldername(name))[1] AND status IS DISTINCT FROM 'closed')
  );

DROP POLICY IF EXISTS "Yetkili kullanıcı not ekleyebilir" ON public.task_actions;
CREATE POLICY "Yetkili kullanıcı not ekleyebilir" ON public.task_actions
  FOR INSERT TO authenticated
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND EXISTS (SELECT 1 FROM public.tasks WHERE id = task_id)
  );

DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.tasks AS task WHERE task.responsible_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.task_assignees AS a
      WHERE a.task_id = task.id AND a.user_id = task.responsible_id
    )
  ) THEN
    RAISE EXCEPTION 'Mevcut görev atamaları doğrulanamadı.';
  END IF;
END;
$$;

NOTIFY pgrst, 'reload schema';
COMMIT;
