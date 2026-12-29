"use client";

import { useState, useTransition } from "react";
import { useRouter } from "next/navigation";
import { UserRound } from "lucide-react";
import { setDisplayName } from "@/app/actions/profile";

// Shown once to anyone who signed in without a name (e.g. joined via an invite and skipped
// onboarding). Without a name, teammates see their email address in assignee pickers,
// @mentions and comments.
export function ProfileNamePrompt() {
  const router = useRouter();
  const [name, setName] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [isPending, startTransition] = useTransition();

  function handleSubmit(e: React.FormEvent) {
    e.preventDefault();
    setError(null);
    startTransition(async () => {
      const result = await setDisplayName(name);
      if (result.error) { setError(result.error); return; }
      router.refresh();
    });
  }

  return (
    <div className="fixed inset-0 z-[100] flex items-center justify-center bg-black/70 backdrop-blur-sm p-4" role="dialog" aria-modal="true" aria-labelledby="name-prompt-title">
      <form onSubmit={handleSubmit} className="w-full max-w-sm bg-[#0D0D1C] border border-white/10 rounded-2xl p-6 shadow-2xl shadow-black/60">
        <div className="w-10 h-10 rounded-xl bg-indigo-500/15 border border-indigo-500/20 flex items-center justify-center mb-4">
          <UserRound className="w-5 h-5 text-indigo-300" />
        </div>
        <h2 id="name-prompt-title" className="text-base font-semibold text-white">What&apos;s your name?</h2>
        <p className="text-sm text-white/50 mt-1 mb-4">
          Your teammates will see this when they assign you tasks or @mention you.
        </p>
        <input
          autoFocus
          value={name}
          onChange={(e) => setName(e.target.value)}
          placeholder="Full name"
          maxLength={80}
          className="w-full h-10 rounded-xl border border-white/10 bg-white/[0.06] px-3 text-sm text-white placeholder:text-white/25 focus:outline-none focus:border-indigo-500/50"
        />
        {error && <p className="text-xs text-red-400 mt-2">{error}</p>}
        <button
          type="submit"
          disabled={isPending || name.trim().length < 2}
          className="w-full h-10 mt-4 rounded-xl bg-gradient-to-r from-indigo-600 to-violet-600 hover:from-indigo-500 hover:to-violet-500 text-sm font-semibold text-white disabled:opacity-40 disabled:pointer-events-none transition-all"
        >
          {isPending ? "Saving…" : "Continue"}
        </button>
      </form>
    </div>
  );
}
