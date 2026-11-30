import { type FormEvent } from "react";
import { useSiteSession } from "./session";

export function AccountSignIn() {
  const session = useSiteSession();
  async function signIn(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (session.busy) return;
    const form = event.currentTarget;
    const data = new FormData(form);
    try { await session.signIn(String(data.get("email") ?? ""), String(data.get("password") ?? "")); }
    finally {
      const password = form.elements.namedItem("password");
      if (password instanceof HTMLInputElement) password.value = "";
    }
  }
  return <form className="account-form" onSubmit={event => void signIn(event)}>
    <p className="account-note">Sign in to your existing account.</p>
    <label>Email<input type="email" name="email" autoComplete="username" required disabled={session.busy} /></label>
    <label>Password<input type="password" name="password" autoComplete="current-password" required disabled={session.busy} /></label>
    <button className="account-action" type="submit" disabled={session.busy}>{session.busy ? "Signing in…" : "Sign in"}</button>
    {session.error && <p className="account-error" role="alert">{session.error}</p>}
  </form>;
}
