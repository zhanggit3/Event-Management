-- Assigning someone to an activity (Dashboard tab) now notifies them, like task assignment.
ALTER TABLE public.notifications DROP CONSTRAINT IF EXISTS notifications_type_check;
ALTER TABLE public.notifications ADD CONSTRAINT notifications_type_check CHECK (type IN (
  'mention_in_comment',
  'task_assigned',
  'task_comment_added',
  'task_attachment_added',
  'task_updated',
  'activity_assigned',
  'invite_accepted',
  'joined_via_invite'
));

CREATE OR REPLACE FUNCTION public.notify_users(
  p_recipients    uuid[],
  p_type          text,
  p_title         text,
  p_body          text DEFAULT NULL,
  p_link          text DEFAULT NULL,
  p_related_table text DEFAULT NULL,
  p_related_id    uuid DEFAULT NULL
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor     uuid := auth.uid();
  v_component uuid;
  v_count     integer := 0;
BEGIN
  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;
  IF p_recipients IS NULL OR cardinality(p_recipients) = 0 THEN
    RETURN 0;
  END IF;
  IF p_link IS NOT NULL AND (p_link !~ '^/' OR p_link ~ '^//' OR p_link ~ '\\') THEN
    RAISE EXCEPTION 'Invalid notification link';
  END IF;
  IF length(p_title) > 300 OR length(coalesce(p_body, '')) > 1000 THEN
    RAISE EXCEPTION 'Notification text too long';
  END IF;

  IF p_type IN ('mention_in_comment', 'task_assigned', 'task_comment_added', 'task_attachment_added', 'task_updated', 'activity_assigned') THEN
    IF p_related_table = 'tasks' THEN
      SELECT t.component_id INTO v_component FROM tasks t WHERE t.id = p_related_id;
    ELSIF p_related_table = 'task_comments' THEN
      SELECT t.component_id INTO v_component
      FROM task_comments tc JOIN tasks t ON t.id = tc.task_id
      WHERE tc.id = p_related_id AND tc.author_id = v_actor;
    ELSIF p_related_table = 'task_attachments' THEN
      SELECT t.component_id INTO v_component
      FROM task_attachments ta JOIN tasks t ON t.id = ta.task_id
      WHERE ta.id = p_related_id AND ta.uploaded_by = v_actor;
    ELSIF p_related_table = 'activities' THEN
      SELECT a.component_id INTO v_component FROM activities a WHERE a.id = p_related_id;
    END IF;

    IF v_component IS NULL OR NOT public.user_can_access_component(v_actor, v_component) THEN
      RAISE EXCEPTION 'Not allowed to notify about this record';
    END IF;

    INSERT INTO notifications (recipient_id, actor_id, type, title, body, link, related_table, related_id)
    SELECT DISTINCT r, v_actor, p_type, p_title, p_body, p_link, p_related_table, p_related_id
    FROM unnest(p_recipients) AS r
    WHERE r IS NOT NULL AND r <> v_actor AND public.user_can_access_component(r, v_component);

  ELSIF p_type IN ('invite_accepted', 'joined_via_invite') THEN
    INSERT INTO notifications (recipient_id, actor_id, type, title, body, link, related_table, related_id)
    SELECT DISTINCT r, v_actor, p_type, p_title, p_body, p_link, p_related_table, p_related_id
    FROM unnest(p_recipients) AS r
    WHERE r IS NOT NULL
      AND r <> v_actor
      AND EXISTS (
        SELECT 1 FROM organization_members rm
        WHERE rm.user_id = r
          AND (
            EXISTS (SELECT 1 FROM organization_members am
                    WHERE am.user_id = v_actor AND am.organization_id = rm.organization_id)
            OR EXISTS (SELECT 1 FROM event_member_components emc
                       JOIN events e ON e.id = emc.event_id
                       WHERE emc.user_id = v_actor AND e.organization_id = rm.organization_id)
          )
      );
  ELSE
    RAISE EXCEPTION 'Unsupported notification type: %', p_type;
  END IF;

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION public.notify_users(uuid[], text, text, text, text, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.notify_users(uuid[], text, text, text, text, text, uuid) TO authenticated, service_role;
