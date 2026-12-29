import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";

type InviteLookup = {
  email: string | null;
  role: string;
  expires_at: string;
  used_at: string | null;
  organization: { id: string; name: string; slug: string };
} | null;

// Public: lets the login/signup pages show "Joining <org>" for an invite link.
// Uses the get_invite_by_token RPC — invite_tokens itself is not readable signed-out.
export async function GET(request: NextRequest) {
  const token = request.nextUrl.searchParams.get("token");
  if (!token || !/^[a-f0-9]{32,128}$/i.test(token)) {
    return NextResponse.json({ error: "Not found" }, { status: 404 });
  }

  const supabase = await createClient();
  const { data, error } = await supabase.rpc("get_invite_by_token", { p_token: token });
  const invite = data as InviteLookup;

  if (error || !invite) {
    return NextResponse.json({ error: "Not found" }, { status: 404 });
  }

  const expired = !!invite.used_at || new Date(invite.expires_at) < new Date();
  if (expired) {
    return NextResponse.json({ error: "Expired" }, { status: 410 });
  }

  return NextResponse.json(
    {
      orgName: invite.organization.name,
      orgId: invite.organization.id,
      role: invite.role,
      email: invite.email,
    },
    { headers: { "Cache-Control": "no-store" } },
  );
}
