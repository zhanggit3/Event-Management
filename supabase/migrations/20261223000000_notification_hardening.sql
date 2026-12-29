-- Cross-account fixes (2026-12-23 audit):
--   1. Any member who can access a component may edit its tasks (was: creator/assignee/admin only,
--      which made non-admin edits fail silently).
--   2/3. Single source of truth for "who can access this component", used for the people picker
--      (tags/assignment) and for filtering notification recipients.
--   7. Notifications can no longer be inserted directly by clients; they go through notify_users(),
--      which validates the actor, the related record, the recipients and the link.
--      Guest task comments must be authored by the caller.

-- ── Access helper ────────────────────────────────────────────────────────────
-- Mirrors the gating in events/[eventSlug]/[componentSlug]/page.tsx:
--   org member, scope 'org'        → full access
--   org member, scope 'component'  → needs a component_members row
--   scope 'event' or no membership → needs an event_member_components grant
CREATE OR REPLACE FUNCTION public.user_can_access_component(p_user uuid, p_component uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM components c
    JOIN events e ON e.id = c.event_id
    JOIN organization_members om ON om.organization_id = e.organization_id AND om.user_id = p_user
    WHERE c.id = p_component
      AND (
        om.scope = 'org'
        OR (om.scope = 'component' AND EXISTS (
              SELECT 1 FROM component_members cm
              WHERE cm.component_id = c.id AND cm.user_id = p_user))
      )
  )
  OR EXISTS (
    SELECT 1 FROM event_member_components emc
    WHERE emc.component_id = p_component AND emc.user_id = p_user
  );
$$;

REVOKE ALL ON FUNCTION public.user_can_access_component(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.user_can_access_component(uuid, uuid) TO authenticated;

-- ── People who can be tagged / assigned in a component ──────────────────────
CREATE OR REPLACE FUNCTION public.list_component_people(p_component uuid)
RETURNS TABLE (id uuid, full_name text, email text, avatar_url text, job_titles text[], created_at timestamptz, is_guest boolean)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT p.id, p.full_name, p.email, p.avatar_url, p.job_titles, p.created_at,
         NOT EXISTS (
           SELECT 1 FROM components c
           JOIN events e ON e.id = c.event_id
           JOIN organization_members om ON om.organization_id = e.organization_id
           WHERE c.id = p_component AND om.user_id = p.id AND om.scope IN ('org', 'component')
         ) AS is_guest
  FROM profiles p
  WHERE public.user_can_access_component(auth.uid(), p_component)
    AND public.user_can_access_component(p.id, p_component)
  ORDER BY p.full_name;
$$;

REVOKE ALL ON FUNCTION public.list_component_people(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_component_people(uuid) TO authenticated;

-- ── Task edit policy (bug 1) ────────────────────────────────────────────────
DROP POLICY IF EXISTS "Task creators and admins can update tasks" ON public.tasks;
CREATE POLICY "Members with component access can update tasks"
  ON public.tasks FOR UPDATE
  USING (public.user_can_access_component(auth.uid(), component_id))
  WITH CHECK (public.user_can_access_component(auth.uid(), component_id));

-- ── Guest comments must be authored by the caller (bug 7) ───────────────────
DROP POLICY IF EXISTS "Event guests can create task comments in granted components" ON public.task_comments;
CREATE POLICY "Event guests can create task comments in granted components"
  ON public.task_comments FOR INSERT
  WITH CHECK (
    author_id = auth.uid()
    AND EXISTS (
      SELECT 1 FROM tasks t
      WHERE t.id = task_comments.task_id AND public.is_event_component_granted(t.component_id)
    )
  );

-- ── Notifications only via notify_users() (bug 7) ───────────────────────────
DROP POLICY IF EXISTS "notifications_insert_authenticated" ON public.notifications;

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

  -- In-app links only: must start with a single "/" (no protocol-relative or backslash tricks).
  IF p_link IS NOT NULL AND (p_link !~ '^/' OR p_link ~ '^//' OR p_link ~ '\\') THEN
    RAISE EXCEPTION 'Invalid notification link';
  END IF;

  IF p_type IN ('mention_in_comment', 'task_assigned', 'task_comment_added', 'task_attachment_added', 'task_updated') THEN
    -- Resolve the component from a record the actor is actually tied to.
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
    END IF;

    IF v_component IS NULL OR NOT public.user_can_access_component(v_actor, v_component) THEN
      RAISE EXCEPTION 'Not allowed to notify about this record';
    END IF;

    INSERT INTO notifications (recipient_id, actor_id, type, title, body, link, related_table, related_id)
    SELECT DISTINCT r, v_actor, p_type, p_title, p_body, p_link, p_related_table, p_related_id
    FROM unnest(p_recipients) AS r
    WHERE r IS NOT NULL
      AND r <> v_actor
      AND public.user_can_access_component(r, v_component);

  ELSIF p_type IN ('invite_accepted', 'joined_via_invite') THEN
    -- Recipient must belong to an org the actor is now part of (as a member or an event guest).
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
GRANT EXECUTE ON FUNCTION public.notify_users(uuid[], text, text, text, text, text, uuid) TO authenticated;
