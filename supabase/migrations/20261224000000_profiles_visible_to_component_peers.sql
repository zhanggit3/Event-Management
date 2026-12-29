-- Event guests aren't org members, so the existing "Org members can view each other's profiles"
-- policy hid every name from them (and hid guests from members): comment authors, assignees,
-- uploaders and notification actors came back null. Let people who share access to at least one
-- component see each other's profile (name/email/avatar). Org member ↔ org member stays covered by
-- the existing policy; this adds the cases where at least one side is an event guest.

CREATE OR REPLACE FUNCTION public.shares_component_with(p_profile uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    -- viewer is a guest on a component the profile can access
    SELECT 1 FROM event_member_components emc
    WHERE emc.user_id = auth.uid()
      AND public.user_can_access_component(p_profile, emc.component_id)
  )
  OR EXISTS (
    -- profile is a guest on a component the viewer can access
    SELECT 1 FROM event_member_components emc
    WHERE emc.user_id = p_profile
      AND public.user_can_access_component(auth.uid(), emc.component_id)
  );
$$;

REVOKE ALL ON FUNCTION public.shares_component_with(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.shares_component_with(uuid) TO authenticated;

DROP POLICY IF EXISTS "Component peers can view each other's profiles" ON public.profiles;
CREATE POLICY "Component peers can view each other's profiles"
  ON public.profiles FOR SELECT
  USING (public.shares_component_with(id));
