"use client";

import { useEffect, useState } from "react";
import { MailCheck } from "lucide-react";
import { createClient } from "@/lib/supabase/client";

const RESEND_COOLDOWN_SECONDS = 60;

export function signupRedirectUrl(): string {
  return `${window.location.origin}/api/auth/callback?next=/onboarding/profile`;
}

interface VerifyEmailStepProps {
  email: string;
  /** Called once the code is verified and a session exists. */
  onVerified: () => void | Promise<void>;
  onBack?: () => void;
  /** Message shown above the form on first render (e.g. why the user is here). */
  initialInfo?: string | null;
}

export function VerifyEmailStep({ email, onVerified, onBack, initialInfo = null }: VerifyEmailStepProps) {
  const [code, setCode] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [info, setInfo] = useState<string | null>(initialInfo);
  const [verifying, setVerifying] = useState(false);
  const [resending, setResending] = useState(false);
  const [cooldown, setCooldown] = useState(RESEND_COOLDOWN_SECONDS);

  useEffect(() => {
    if (cooldown <= 0) return;
    const t = setTimeout(() => setCooldown((c) => c - 1), 1000);
    return () => clearTimeout(t);
  }, [cooldown]);

  async function resend() {
    setResending(true);
    setError(null);
    setInfo(null);
    const supabase = createClient();
    const { error } = await supabase.auth.resend({
      type: "signup",
      email,
      options: { emailRedirectTo: signupRedirectUrl() },
    });
    setResending(false);
    if (error) {
      setError(
        /seconds|rate limit/i.test(error.message)
          ? "Please wait a moment before requesting another code."
          : error.message,
      );
      return;
    }
    setInfo("A new code is on its way.");
    setCooldown(RESEND_COOLDOWN_SECONDS);
  }

  async function verify(e: React.FormEvent) {
    e.preventDefault();
    const token = code.replace(/\D/g, "");
    if (token.length < 6) {
      setError("Enter the code from your email.");
      return;
    }
    setVerifying(true);
    setError(null);
    setInfo(null);
    const supabase = createClient();
    const { error } = await supabase.auth.verifyOtp({ email, token, type: "signup" });
    if (error) {
      setError(
        /expired|invalid/i.test(error.message)
          ? "That code is invalid or has expired. Check the latest email or send a new code."
          : error.message,
      );
      setVerifying(false);
      return;
    }
    await onVerified();
  }

  return (
    <div>
      <div className="flex justify-center mb-5">
        <div className="w-12 h-12 rounded-full bg-violet-500/10 border border-violet-500/20 flex items-center justify-center">
          <MailCheck className="w-5 h-5 text-violet-300" />
        </div>
      </div>
      <h1 className="text-2xl font-bold text-white text-center mb-1 tracking-tight">Verify your email</h1>
      <p className="text-sm text-white/40 text-center mb-6">
        We sent a verification code to{" "}
        <span className="text-white/80 font-medium break-all">{email}</span>. Enter it below, or click the link
        in the email.
      </p>

      <form onSubmit={verify} className="space-y-4">
        {error && (
          <div className="px-4 py-3 rounded-xl bg-red-500/10 border border-red-500/20 text-sm text-red-400">
            {error}
          </div>
        )}
        {info && !error && (
          <div className="px-4 py-3 rounded-xl bg-emerald-500/10 border border-emerald-500/20 text-sm text-emerald-300">
            {info}
          </div>
        )}

        <div className="space-y-1.5">
          <label htmlFor="otp" className="block text-xs font-medium text-white/50 uppercase tracking-wider">
            Verification code
          </label>
          <input
            id="otp"
            name="otp"
            inputMode="numeric"
            autoComplete="one-time-code"
            autoFocus
            maxLength={8}
            placeholder="123456"
            value={code}
            onChange={(e) => setCode(e.target.value.replace(/\D/g, "").slice(0, 8))}
            className="w-full h-12 px-4 rounded-xl bg-white/[0.06] border border-white/10 text-white placeholder:text-white/20 text-center text-xl font-mono tracking-[0.4em] focus:outline-none focus:border-violet-500/50 focus:bg-white/[0.08] transition-all"
          />
        </div>

        <button
          type="submit"
          disabled={verifying}
          className="w-full h-11 rounded-xl bg-gradient-to-r from-violet-600 to-purple-600 text-white text-sm font-semibold hover:from-violet-500 hover:to-purple-500 transition-all shadow-lg shadow-violet-500/25 disabled:opacity-50 disabled:cursor-not-allowed"
        >
          {verifying ? "Verifying..." : "Verify email →"}
        </button>
      </form>

      <div className="mt-5 text-center text-sm text-white/30 space-y-2">
        <p>
          Didn&apos;t get it? Check spam, or{" "}
          <button
            type="button"
            onClick={resend}
            disabled={resending || cooldown > 0}
            className="text-violet-400 hover:text-violet-300 font-medium transition-colors disabled:text-white/30 disabled:cursor-not-allowed"
          >
            {resending ? "sending..." : cooldown > 0 ? `resend in ${cooldown}s` : "send a new code"}
          </button>
        </p>
        {onBack && (
          <button type="button" onClick={onBack} className="text-white/40 hover:text-white/70 transition-colors">
            ← Use a different email
          </button>
        )}
      </div>
    </div>
  );
}
