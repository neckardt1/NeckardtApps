import { useEffect, useState } from "react";
import { getSiteClient, siteConfig } from "../../shell/site-client";
import { useSiteSession } from "../../shell/session";

async function viewers(slug: string, action: "list" | "grant" | "revoke", id?: string) {
  if (!siteConfig) throw new Error("Missing configuration");
  const { data } = await getSiteClient(siteConfig).rpc("manage_site_viewers", {
    p_slug: slug, p_action: action, p_viewer: id,
  }).throwOnError();
  return data;
}

export function SiteSharing({ slug, title }: { slug: string; title: string }) {
  const { isCurrent } = useSiteSession();
  const [open, setOpen] = useState(false);
  const [ids, setIds] = useState<string[] | null>(null);
  const [recipient, setRecipient] = useState("");
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState("");

  useEffect(() => {
    if (!open) return;
    let active = true;
    setIds(null);
    setMessage("");
    viewers(slug, "list").then(result => {
      if (active && isCurrent()) setIds(result);
    }, () => {
      if (active && isCurrent()) setMessage("Couldn’t load sharing. Close and reopen to try again.");
    });
    return () => { active = false; };
  }, [open, slug, isCurrent]);

  async function change(action: "grant" | "revoke", id: string) {
    if (busy || !isCurrent()) return;
    setBusy(true);
    setMessage("");
    try {
      const result = await viewers(slug, action, id);
      if (isCurrent()) {
        setIds(result);
        setRecipient("");
        setMessage(action === "grant" ? "Viewer access granted." : "Viewer access removed.");
      }
    } catch {
      if (isCurrent()) setMessage("Couldn’t confirm the change. Check the account ID and reopen sharing.");
    } finally {
      if (isCurrent()) setBusy(false);
    }
  }

  return <>
    <button type="button" aria-label={`Share ${title}`} aria-expanded={open} disabled={busy}
      onClick={() => setOpen(!open)}>Share</button>
    {open && <section aria-label={`Sharing for ${title}`}>
      {ids !== null ? <>
        {ids.length === 0 ? <p>Only you can view this site.</p> : <ul aria-label="Current viewers">
          {ids.map(id => <li key={id}><code>{id}</code>{" "}
            <button type="button" disabled={busy} aria-label={`Remove ${id}`}
              onClick={() => void change("revoke", id)}>Remove</button></li>)}
        </ul>}
        <form onSubmit={event => { event.preventDefault(); void change("grant", recipient.trim()); }}>
          <label>Viewer’s account ID <input required value={recipient} disabled={busy}
            onChange={event => setRecipient(event.target.value)} /></label>{" "}
          <button disabled={busy}>Grant view access</button>
        </form>
      </> : !message && <p>Loading viewers…</p>}
      {message && <p role="status">{message}</p>}
    </section>}
  </>;
}
