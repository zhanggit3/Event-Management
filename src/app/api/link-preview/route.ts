import { NextRequest, NextResponse } from "next/server";
import { lookup } from "node:dns/promises";
import { isIP } from "node:net";
import { createClient } from "@/lib/supabase/server";

export const runtime = "nodejs";

const MAX_REDIRECTS = 3;
const MAX_BYTES = 50_000;
const EMPTY = { title: null, description: null };

// Block loopback, private, link-local (incl. cloud metadata 169.254.169.254), CGNAT,
// multicast and reserved ranges, so this endpoint can't be used to reach internal services.
function isPrivateIPv4(ip: string): boolean {
  const [a, b] = ip.split(".").map(Number);
  return (
    a === 0 || a === 10 || a === 127 ||
    (a === 100 && b >= 64 && b <= 127) ||
    (a === 169 && b === 254) ||
    (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168) ||
    (a === 192 && b === 0) ||
    (a === 198 && (b === 18 || b === 19)) ||
    a >= 224
  );
}

function isPrivateIP(ip: string): boolean {
  if (isIP(ip) === 4) return isPrivateIPv4(ip);
  const v6 = ip.toLowerCase();
  if (v6.startsWith("::ffff:")) return isPrivateIPv4(v6.slice(7));
  return (
    v6 === "::" || v6 === "::1" ||
    v6.startsWith("fc") || v6.startsWith("fd") ||           // unique local
    v6.startsWith("fe8") || v6.startsWith("fe9") || v6.startsWith("fea") || v6.startsWith("feb") || // link-local
    v6.startsWith("ff")                                      // multicast
  );
}

async function assertPublicUrl(raw: string): Promise<URL> {
  const url = new URL(raw);
  if (url.protocol !== "http:" && url.protocol !== "https:") throw new Error("scheme");
  if (url.username || url.password) throw new Error("credentials");
  if (url.port && url.port !== "80" && url.port !== "443") throw new Error("port");
  const host = url.hostname.replace(/^\[|\]$/g, "");
  if (host === "localhost" || host.endsWith(".localhost") || host.endsWith(".internal")) throw new Error("host");
  const addresses = isIP(host) ? [{ address: host }] : await lookup(host, { all: true, verbatim: true });
  if (addresses.length === 0 || addresses.some((a) => isPrivateIP(a.address))) throw new Error("private");
  return url;
}

export async function GET(request: NextRequest) {
  // Signed-in users only — otherwise this is an open proxy for anyone on the internet.
  const supabase = await createClient();
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) return NextResponse.json({ error: "Not authenticated" }, { status: 401 });

  const raw = request.nextUrl.searchParams.get("url");
  if (!raw || raw.length > 2048) return NextResponse.json({ error: "url required" }, { status: 400 });

  let target: URL;
  try {
    target = await assertPublicUrl(raw);
  } catch {
    return NextResponse.json({ error: "invalid url" }, { status: 400 });
  }

  try {
    let res: Response | null = null;
    for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
      res = await fetch(target, {
        redirect: "manual",
        headers: {
          "User-Agent": "Mozilla/5.0 (compatible; DionyLinkPreview/1.0)",
          Accept: "text/html,application/xhtml+xml",
        },
        signal: AbortSignal.timeout(5000),
      });
      if (res.status >= 300 && res.status < 400 && res.headers.get("location")) {
        // Re-validate every redirect target (a public site may redirect to an internal one).
        target = await assertPublicUrl(new URL(res.headers.get("location")!, target).toString());
        continue;
      }
      break;
    }

    if (!res || !res.ok) return NextResponse.json(EMPTY);

    const contentType = res.headers.get("content-type") ?? "";
    if (!contentType.includes("text/html")) return NextResponse.json(EMPTY);

    const reader = res.body?.getReader();
    let html = "";
    if (reader) {
      const decoder = new TextDecoder();
      let bytes = 0;
      while (bytes < MAX_BYTES) {
        const { done, value } = await reader.read();
        if (done) break;
        html += decoder.decode(value, { stream: true });
        bytes += value.byteLength;
      }
      reader.cancel().catch(() => {});
    }

    const og = (prop: string) =>
      html.match(new RegExp(`<meta[^>]+property=["']og:${prop}["'][^>]+content=["']([^"']+)["']`, "i"))?.[1] ??
      html.match(new RegExp(`<meta[^>]+content=["']([^"']+)["'][^>]+property=["']og:${prop}["']`, "i"))?.[1] ??
      null;

    const metaDesc =
      html.match(/<meta[^>]+name=["']description["'][^>]+content=["']([^"']+)["']/i)?.[1] ??
      html.match(/<meta[^>]+content=["']([^"']+)["'][^>]+name=["']description["']/i)?.[1] ??
      null;

    const pageTitle = html.match(/<title[^>]*>([^<]+)<\/title>/i)?.[1]?.trim() ?? null;

    return NextResponse.json({
      title: (og("title") ?? pageTitle ?? null)?.slice(0, 300) ?? null,
      description: (og("description") ?? metaDesc ?? null)?.slice(0, 500) ?? null,
    });
  } catch {
    return NextResponse.json(EMPTY);
  }
}
