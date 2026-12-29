-- Pre-launch security + access audit (2026-12-29).
-- Every hole below was reproduced against the live database before fixing.
--
--  A. Any user could make themselves OWNER of any org ("first owner" policy saw no rows
--     under RLS, so NOT EXISTS was always true). Admins could also promote themselves to
--     owner, demote/remove the owner, and an org could lose its last owner.
--  B. Any user could add themselves to any event's event_members (self-insert branch).
--  C. invite_tokens were readable by anon (all tokens + emails), link-invites were readable
--     by every signed-in user, and invitees could UPDATE their token (role/org) before
--     accepting. Orgs/profiles were exposed "via any valid invite".
--  D. Users could change profiles.email, which accept_invite trusted for email-locked invites.
--  E. Cross-org grants: event invites / grants didn't check the event or component belonged
--     to the caller's org.
--  F. Org members could link themselves into component_members (the access list for
--     component-scoped members) or promote themselves to lead.
--  G. merge_estimate_cell had no access check (any user could edit any estimate cell).
--  H. Component invites always failed (accept_invite wrote to a dropped component_leads table).
--  I. Guests couldn't read their own event_members rows, so shared events never appeared
--     on their dashboard/sidebar.
--  J. Feature/permission alignment: members with component access may edit activities;
--     component leads may rename their component.
--  K. Advisor: mutable search_path on helper functions; SECURITY DEFINER functions
--     executable by anon.

-- ════════════════════════════════════════════════════════════════════════════
-- A. Organization membership & ownership
-- ════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.is_org_owner(org_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM organization_members
    WHERE organization_id = org_id AND user_id = auth.uid() AND role = 'owner'
  );
$$;

DROP POLICY IF EXISTS "Allow first owner insert during org creation" ON public.organization_members;
DROP POLICY IF EXISTS "Org admins can manage members" ON public.organization_members;
DROP POLICY IF EXISTS "Org admins can update members" ON public.organization_members;
DROP POLICY IF EXISTS "Org admins can remove members" ON public.organization_members;

-- Org creation goes through create_organization_with_owner() (SECURITY DEFINER), which is
-- the only way to become the first owner.
CREATE POLICY "Admins can add members (owners can add owners)"
  ON public.organization_members FOR INSERT
  WITH CHECK (
    public.is_org_admin(organization_id)
    AND (role <> 'owner' OR public.is_org_owner(organization_id))
  );

CREATE POLICY "Owners manage everyone; admins manage non-owners"
  ON public.organization_members FOR UPDATE
  USING (public.is_org_owner(organization_id) OR (public.is_org_admin(organization_id) AND role <> 'owner'))
  WITH CHECK (public.is_org_owner(organization_id) OR (public.is_org_admin(organization_id) AND role <> 'owner'));

CREATE POLICY "Members can leave; owners/admins can remove"
  ON public.organization_members FOR DELETE
  USING (
    user_id = auth.uid()
    OR public.is_org_owner(organization_id)
    OR (public.is_org_admin(organization_id) AND role <> 'owner')
  );

-- Never leave an org without an owner, and never move a membership row to another user/org.
CREATE OR REPLACE FUNCTION public.guard_org_membership()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND (NEW.user_id <> OLD.user_id OR NEW.organization_id <> OLD.organization_id) THEN
    RAISE EXCEPTION 'Membership rows cannot be moved to another user or organization';
  END IF;

  IF OLD.role = 'owner' AND (TG_OP = 'DELETE' OR NEW.role <> 'owner') THEN
    -- Cascades from deleting the org or the user are fine.
    IF NOT EXISTS (SELECT 1 FROM organizations WHERE id = OLD.organization_id)
       OR NOT EXISTS (SELECT 1 FROM profiles WHERE id = OLD.user_id) THEN
      RETURN COALESCE(NEW, OLD);
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM organization_members
      WHERE organization_id = OLD.organization_id AND role = 'owner' AND id <> OLD.id
    ) THEN
      RAISE EXCEPTION 'An organization must keep at least one owner. Make someone else an owner first.';
    END IF;
  END IF;

  RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_org_membership ON public.organization_members;
CREATE TRIGGER trg_guard_org_membership
  BEFORE UPDATE OR DELETE ON public.organization_members
  FOR EACH ROW EXECUTE FUNCTION public.guard_org_membership();

-- ════════════════════════════════════════════════════════════════════════════
-- B + I. Event guests
-- ════════════════════════════════════════════════════════════════════════════
DROP POLICY IF EXISTS "event_members_insert" ON public.event_members;
CREATE POLICY "event_members_insert"
  ON public.event_members FOR INSERT
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM events e
      WHERE e.id = event_members.event_id AND public.is_org_admin(e.organization_id)
    )
  );

DROP POLICY IF EXISTS "Guests can view their own event memberships" ON public.event_members;
CREATE POLICY "Guests can view their own event memberships"
  ON public.event_members FOR SELECT
  USING (user_id = auth.uid());

-- E. A grant's component must belong to the grant's event.
DROP POLICY IF EXISTS "Grant component must belong to event (insert)" ON public.event_member_components;
CREATE POLICY "Grant component must belong to event (insert)"
  ON public.event_member_components AS RESTRICTIVE FOR INSERT
  WITH CHECK (EXISTS (
    SELECT 1 FROM components c WHERE c.id = component_id AND c.event_id = event_member_components.event_id
  ));
DROP POLICY IF EXISTS "Grant component must belong to event (update)" ON public.event_member_components;
CREATE POLICY "Grant component must belong to event (update)"
  ON public.event_member_components AS RESTRICTIVE FOR UPDATE
  WITH CHECK (EXISTS (
    SELECT 1 FROM components c WHERE c.id = component_id AND c.event_id = event_member_components.event_id
  ));

-- Access helper: a guest grant only counts if its component really belongs to its event.
CREATE OR REPLACE FUNCTION public.user_can_access_component(p_user uuid, p_component uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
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
    JOIN components c ON c.id = emc.component_id AND c.event_id = emc.event_id
    WHERE emc.component_id = p_component AND emc.user_id = p_user
  );
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- C + E. Invite tokens
-- ════════════════════════════════════════════════════════════════════════════
DROP POLICY IF EXISTS "invite_tokens_select_anon" ON public.invite_tokens;
DROP POLICY IF EXISTS "invite_tokens_update_own_email" ON public.invite_tokens;
DROP POLICY IF EXISTS "invite_tokens_select_authenticated" ON public.invite_tokens;
CREATE POLICY "invite_tokens_select_own_email"
  ON public.invite_tokens FOR SELECT TO authenticated
  USING (email IS NOT NULL AND lower(auth.email()) = lower(email));

-- Settings offers "Lead" for component invites, but the check constraint rejected it.
ALTER TABLE public.invite_tokens DROP CONSTRAINT IF EXISTS invite_tokens_role_check;
ALTER TABLE public.invite_tokens ADD CONSTRAINT invite_tokens_role_check
  CHECK (role = ANY (ARRAY['member'::text, 'admin'::text, 'lead'::text]));

DROP POLICY IF EXISTS "invite_tokens_insert_admin" ON public.invite_tokens;
CREATE POLICY "invite_tokens_insert_admin"
  ON public.invite_tokens FOR INSERT
  WITH CHECK (
    public.is_org_admin(organization_id)
    AND invited_by = auth.uid()
    AND role <> 'owner'
    AND (event_id IS NULL OR EXISTS (
      SELECT 1 FROM events e WHERE e.id = invite_tokens.event_id AND e.organization_id = invite_tokens.organization_id))
    AND (component_id IS NULL OR public.org_id_for_component(component_id) = organization_id)
  );

DROP POLICY IF EXISTS "Invite component must belong to invite event (insert)" ON public.invite_token_components;
CREATE POLICY "Invite component must belong to invite event (insert)"
  ON public.invite_token_components AS RESTRICTIVE FOR INSERT
  WITH CHECK (EXISTS (
    SELECT 1 FROM invite_tokens it JOIN components c ON c.event_id = it.event_id
    WHERE it.id = invite_token_components.invite_token_id AND c.id = invite_token_components.component_id
  ));
DROP POLICY IF EXISTS "Invite component must belong to invite event (update)" ON public.invite_token_components;
CREATE POLICY "Invite component must belong to invite event (update)"
  ON public.invite_token_components AS RESTRICTIVE FOR UPDATE
  WITH CHECK (EXISTS (
    SELECT 1 FROM invite_tokens it JOIN components c ON c.event_id = it.event_id
    WHERE it.id = invite_token_components.invite_token_id AND c.id = invite_token_components.component_id
  ));

-- These existed only so the public invite page could embed org/inviter; it now uses
-- get_invite_by_token() instead.
DROP POLICY IF EXISTS "orgs_readable_via_valid_invite" ON public.organizations;
DROP POLICY IF EXISTS "profiles_readable_as_inviter_via_invite" ON public.profiles;

-- Public lookup of ONE invite by its secret token (the token itself is the credential).
CREATE OR REPLACE FUNCTION public.get_invite_by_token(p_token text)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
    'id', it.id,
    'token', it.token,
    'organization_id', it.organization_id,
    'invited_by', it.invited_by,
    'email', it.email,
    'role', it.role,
    'expires_at', it.expires_at,
    'used_at', it.used_at,
    'created_at', it.created_at,
    'invite_type', it.invite_type,
    'event_id', it.event_id,
    'component_id', it.component_id,
    'organization', jsonb_build_object('id', o.id, 'name', o.name, 'slug', o.slug),
    'inviter', jsonb_build_object('full_name', COALESCE(p.full_name, ''), 'email', ''),
    'event', CASE WHEN e.id IS NULL THEN NULL ELSE jsonb_build_object('id', e.id, 'name', e.name, 'slug', e.slug) END,
    'component', CASE WHEN c.id IS NULL THEN NULL ELSE jsonb_build_object('id', c.id, 'name', c.name, 'slug', c.slug) END
  )
  FROM invite_tokens it
  JOIN organizations o ON o.id = it.organization_id
  LEFT JOIN profiles p ON p.id = it.invited_by
  LEFT JOIN events e ON e.id = it.event_id
  LEFT JOIN components c ON c.id = it.component_id
  WHERE p_token IS NOT NULL AND length(p_token) >= 16 AND it.token = p_token;
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- H + C + D. accept_invite: trust auth.users email, fix component invites, never grant owner
-- ════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.accept_invite(p_token text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_user_id     uuid := auth.uid();
  v_invite      invite_tokens%rowtype;
  v_auth_email  text;
  v_component   components%rowtype;
  v_event_slug  text;
  v_org_name    text;
  v_role        text;
  v_redirect    text := '/';
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('error', 'Not authenticated');
  END IF;

  SELECT * INTO v_invite FROM invite_tokens WHERE token = p_token FOR UPDATE SKIP LOCKED;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'Invite not found or currently being claimed');
  END IF;
  IF v_invite.used_at IS NOT NULL THEN
    RETURN jsonb_build_object('error', 'This invite has already been used');
  END IF;
  IF v_invite.expires_at < now() THEN
    RETURN jsonb_build_object('error', 'This invite has expired');
  END IF;

  -- Email-locked invites are checked against the verified login email, not profiles.email.
  IF v_invite.email IS NOT NULL THEN
    SELECT email INTO v_auth_email FROM auth.users WHERE id = v_user_id;
    IF v_auth_email IS NULL OR lower(v_auth_email) <> lower(v_invite.email) THEN
      RETURN jsonb_build_object('error', 'This invite was sent to a different email address. Please sign in with the invited email.');
    END IF;
  END IF;

  IF v_invite.invite_type = 'organization' THEN
    v_role := CASE WHEN v_invite.role = 'admin' THEN 'admin' ELSE 'member' END;  -- never 'owner'
    INSERT INTO organization_members (organization_id, user_id, role, scope)
    VALUES (v_invite.organization_id, v_user_id, v_role, 'org')
    ON CONFLICT (organization_id, user_id) DO UPDATE
      SET scope = 'org',
          -- don't downgrade an existing owner/admin by accepting a lesser invite
          role = CASE WHEN organization_members.role IN ('owner', 'admin') THEN organization_members.role ELSE excluded.role END;

  ELSIF v_invite.invite_type = 'event' AND v_invite.event_id IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM events WHERE id = v_invite.event_id AND organization_id = v_invite.organization_id) THEN
      RETURN jsonb_build_object('error', 'This invite is no longer valid');
    END IF;
    INSERT INTO event_members (event_id, user_id, role)
    VALUES (v_invite.event_id, v_user_id, 'member')
    ON CONFLICT (event_id, user_id) DO NOTHING;

    INSERT INTO event_member_components (event_id, user_id, component_id, granted_by)
    SELECT v_invite.event_id, v_user_id, itc.component_id, v_invite.invited_by
    FROM invite_token_components itc
    JOIN components c ON c.id = itc.component_id AND c.event_id = v_invite.event_id
    WHERE itc.invite_token_id = v_invite.id
    ON CONFLICT (event_id, user_id, component_id) DO NOTHING;

    SELECT slug INTO v_event_slug FROM events WHERE id = v_invite.event_id;
    IF v_event_slug IS NOT NULL THEN v_redirect := '/events/' || v_event_slug; END IF;

  ELSIF v_invite.invite_type = 'component' AND v_invite.component_id IS NOT NULL THEN
    SELECT c.* INTO v_component
    FROM components c JOIN events e ON e.id = c.event_id
    WHERE c.id = v_invite.component_id AND e.organization_id = v_invite.organization_id;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('error', 'This invite is no longer valid');
    END IF;

    INSERT INTO event_members (event_id, user_id, role)
    VALUES (v_component.event_id, v_user_id, CASE WHEN v_invite.role = 'lead' THEN 'lead' ELSE 'member' END)
    ON CONFLICT (event_id, user_id) DO NOTHING;

    INSERT INTO event_member_components (event_id, user_id, component_id, granted_by)
    VALUES (v_component.event_id, v_user_id, v_component.id, v_invite.invited_by)
    ON CONFLICT (event_id, user_id, component_id) DO NOTHING;

    SELECT e.slug INTO v_event_slug FROM events e WHERE e.id = v_component.event_id;
    IF v_event_slug IS NOT NULL THEN
      v_redirect := '/events/' || v_event_slug || '/' || v_component.slug;
    END IF;
  ELSE
    RETURN jsonb_build_object('error', 'This invite is not valid');
  END IF;

  UPDATE invite_tokens SET used_at = now() WHERE id = v_invite.id;
  SELECT name INTO v_org_name FROM organizations WHERE id = v_invite.organization_id;

  RETURN jsonb_build_object(
    'organizationId', v_invite.organization_id,
    'orgName',        COALESCE(v_org_name, ''),
    'role',           v_invite.role,
    'redirectPath',   v_redirect,
    'invitedBy',      v_invite.invited_by
  );
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object('error', 'Could not accept the invite. Please ask for a new link.');
END;
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- D. Profiles: email always mirrors the verified login email; inserts only for yourself
-- ════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.sync_profile_email()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_email text;
BEGIN
  SELECT email INTO v_email FROM auth.users WHERE id = NEW.id;
  IF v_email IS NOT NULL THEN
    NEW.email := v_email;
  ELSIF TG_OP = 'UPDATE' THEN
    NEW.email := OLD.email;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_profile_email ON public.profiles;
CREATE TRIGGER trg_sync_profile_email
  BEFORE INSERT OR UPDATE OF email ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.sync_profile_email();

DROP POLICY IF EXISTS "Allow profile creation on signup" ON public.profiles;
CREATE POLICY "Allow profile creation on signup"
  ON public.profiles FOR INSERT
  WITH CHECK (id = auth.uid());

DROP POLICY IF EXISTS "Users can update their own profile" ON public.profiles;
CREATE POLICY "Users can update their own profile"
  ON public.profiles FOR UPDATE
  USING (id = auth.uid())
  WITH CHECK (id = auth.uid());

-- ════════════════════════════════════════════════════════════════════════════
-- F. component_members: only admins may link a real user or change a linked user's role
-- ════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.guard_component_member_link()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.user_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.user_id IS DISTINCT FROM OLD.user_id OR NEW.role IS DISTINCT FROM OLD.role)
     AND auth.uid() IS NOT NULL
     AND NOT public.is_org_admin_for_component(NEW.component_id) THEN
    RAISE EXCEPTION 'Only org admins can link accounts to a component or change their role';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_component_member_link ON public.component_members;
CREATE TRIGGER trg_guard_component_member_link
  BEFORE INSERT OR UPDATE ON public.component_members
  FOR EACH ROW EXECUTE FUNCTION public.guard_component_member_link();

-- ════════════════════════════════════════════════════════════════════════════
-- G. merge_estimate_cell: same access rule as the estimates tables (org members)
-- ════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.merge_estimate_cell(p_line_item_id uuid, p_column_id text, p_value text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM estimate_line_items li
    JOIN estimates est ON est.id = li.estimate_id
    WHERE li.id = p_line_item_id AND public.is_org_member_for_component(est.component_id)
  ) THEN
    RAISE EXCEPTION 'Not allowed to edit this estimate';
  END IF;

  UPDATE estimate_line_items
  SET cells = cells || jsonb_build_object(p_column_id, p_value)
  WHERE id = p_line_item_id;
END;
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- J. Permission alignment
-- ════════════════════════════════════════════════════════════════════════════
-- Anyone who can open a component can edit its activities (assignee, dates, status…).
DROP POLICY IF EXISTS "Org admins can update activities" ON public.activities;
DROP POLICY IF EXISTS "Members with component access can update activities" ON public.activities;
CREATE POLICY "Members with component access can update activities"
  ON public.activities FOR UPDATE
  USING (public.user_can_access_component(auth.uid(), component_id))
  WITH CHECK (public.user_can_access_component(auth.uid(), component_id));

-- Org admins and the component's leads can edit (rename) a component.
CREATE OR REPLACE FUNCTION public.is_component_lead(comp_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM component_members
    WHERE component_id = comp_id AND user_id = auth.uid() AND role = 'lead'
  );
$$;

DROP POLICY IF EXISTS "Org admins can update components" ON public.components;
DROP POLICY IF EXISTS "Org admins and component leads can update components" ON public.components;
CREATE POLICY "Org admins and component leads can update components"
  ON public.components FOR UPDATE
  USING (
    public.is_component_lead(id)
    OR EXISTS (SELECT 1 FROM events e WHERE e.id = components.event_id AND public.is_org_admin(e.organization_id))
  )
  WITH CHECK (
    public.is_component_lead(id)
    OR EXISTS (SELECT 1 FROM events e WHERE e.id = components.event_id AND public.is_org_admin(e.organization_id))
  );

-- Leads may only rename/restyle; moving a component to another event stays admin-only.
CREATE OR REPLACE FUNCTION public.guard_component_event_move()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.event_id IS DISTINCT FROM OLD.event_id AND auth.uid() IS NOT NULL THEN
    RAISE EXCEPTION 'Components cannot be moved between events';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_guard_component_event_move ON public.components;
CREATE TRIGGER trg_guard_component_event_move
  BEFORE UPDATE ON public.components
  FOR EACH ROW EXECUTE FUNCTION public.guard_component_event_move();

-- ════════════════════════════════════════════════════════════════════════════
-- K. Function hardening (advisor)
-- ════════════════════════════════════════════════════════════════════════════
ALTER FUNCTION public.is_org_admin(uuid) SET search_path = public;
ALTER FUNCTION public.is_org_member(uuid) SET search_path = public;
ALTER FUNCTION public.handle_new_user_org() SET search_path = public;
ALTER FUNCTION public.is_first_owner_insert(uuid, uuid, text) SET search_path = public;
ALTER FUNCTION public.org_id_for_component(uuid) SET search_path = public;
ALTER FUNCTION public.is_org_member_for_component(uuid) SET search_path = public;
ALTER FUNCTION public.is_org_admin_for_component(uuid) SET search_path = public;
ALTER FUNCTION public.is_event_guest(uuid) SET search_path = public;
ALTER FUNCTION public.is_event_component_granted(uuid) SET search_path = public;
ALTER FUNCTION public.set_tasks_updated_at() SET search_path = public;

-- SECURITY DEFINER functions: nobody signed-out may call them (except the invite lookup);
-- trigger functions may not be called directly by anyone.
DO $$
DECLARE f record;
BEGIN
  FOR f IN
    SELECT p.oid::regprocedure AS sig, p.proname, pg_get_function_result(p.oid) AS result
    FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef
  LOOP
    IF f.proname = 'get_invite_by_token' THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO anon, authenticated', f.sig);
    ELSIF f.result = 'trigger' THEN
      EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon, authenticated', f.sig);
    ELSE
      EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon', f.sig);
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', f.sig);
    END IF;
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f.sig);
  END LOOP;
END $$;
