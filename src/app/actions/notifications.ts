"use server";

import { createClient } from "@/lib/supabase/server";
import type { NotificationWithActor, NotificationType } from "@/types/database";

export async function getNotifications(limit = 20): Promise<{
  data?: NotificationWithActor[];
  error?: string;
}> {
  const supabase = await createClient();
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) return { error: "Not authenticated" };

  const { data, error } = await supabase
    .from("notifications")
    .select("*, actor:actor_id(id, full_name, email)")
    .eq("recipient_id", user.id)
    .order("created_at", { ascending: false })
    .limit(limit);

  if (error) return { error: error.message };
  return { data: data as unknown as NotificationWithActor[] };
}

export async function markNotificationRead(notificationId: string): Promise<{ error?: string }> {
  const supabase = await createClient();
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) return { error: "Not authenticated" };
  const { error } = await supabase
    .from("notifications")
    .update({ is_read: true })
    .eq("id", notificationId)
    .eq("recipient_id", user.id);
  if (error) return { error: error.message };
  return {};
}

export async function markAllNotificationsRead(): Promise<{ error?: string }> {
  const supabase = await createClient();
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) return { error: "Not authenticated" };
  const { error } = await supabase
    .from("notifications")
    .update({ is_read: true })
    .eq("recipient_id", user.id)
    .eq("is_read", false);
  if (error) return { error: error.message };
  return {};
}

// Internal helper: called from other server actions after a mutation succeeds.
// Goes through the notify_users() RPC, which validates the actor, the related record, the link,
// and drops recipients who are the actor or who can't access the related component.
// Never throws: a failed notification must not fail the user's action, but it is logged.
export async function notifyUsers(params: {
  recipientIds: (string | null | undefined)[];
  type: NotificationType;
  title: string;
  body?: string;
  link?: string;
  relatedTable?: string;
  relatedId?: string;
}): Promise<void> {
  const recipients = [...new Set(params.recipientIds.filter((id): id is string => !!id))];
  if (recipients.length === 0) return;
  const supabase = await createClient();
  const { error } = await supabase.rpc("notify_users", {
    p_recipients: recipients,
    p_type: params.type,
    p_title: params.title,
    p_body: params.body ?? null,
    p_link: params.link ?? null,
    p_related_table: params.relatedTable ?? null,
    p_related_id: params.relatedId ?? null,
  });
  if (error) console.error(`[notifications] ${params.type} failed:`, error.message);
}

// Single-recipient convenience wrapper. actorId is always the signed-in user (enforced in the RPC).
export async function createNotificationInternal(params: {
  recipientId: string;
  actorId?: string | null;
  type: NotificationType;
  title: string;
  body?: string;
  link?: string;
  relatedTable?: string;
  relatedId?: string;
}): Promise<void> {
  const { recipientId, actorId: _actorId, ...rest } = params;
  void _actorId;
  await notifyUsers({ recipientIds: [recipientId], ...rest });
}
