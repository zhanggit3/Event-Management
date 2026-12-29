"use server";

import { revalidatePath } from "next/cache";
import { createClient } from "@/lib/supabase/server";

export async function updateProfile(formData: FormData) {
  const supabase = await createClient();
  const { data: { user } } = await supabase.auth.getUser();

  if (!user) return { error: "Not authenticated." };

  const full_name = (formData.get("full_name") as string | null)?.trim() ?? "";
  const job_titles = formData.getAll("job_titles") as string[];

  const { error } = await supabase
    .from("profiles")
    .upsert(
      {
        id: user.id,
        email: user.email ?? "",
        full_name: full_name || "",
        job_titles: job_titles.length > 0 ? job_titles : [],
      },
      { onConflict: "id" }
    );

  if (error) return { error: error.message };

  revalidatePath("/", "layout");
  return { success: true };
}

// Sets only the display name (used by the "What's your name?" prompt) — leaves job titles untouched.
export async function setDisplayName(fullName: string): Promise<{ success?: true; error?: string }> {
  const supabase = await createClient();
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) return { error: "Not authenticated." };

  const name = fullName.trim().replace(/\s+/g, " ");
  if (name.length < 2) return { error: "Please enter your name." };
  if (name.length > 80) return { error: "Name must be 80 characters or fewer." };

  const { data, error } = await supabase
    .from("profiles")
    .update({ full_name: name })
    .eq("id", user.id)
    .select("id");

  if (error) return { error: error.message };
  if (!data || data.length === 0) return { error: "Could not save your name. Please try again." };

  revalidatePath("/", "layout");
  return { success: true };
}
