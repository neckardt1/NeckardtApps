import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { PGlite } from "@electric-sql/pglite";
import { chromium } from "playwright-core";
import { bootstrap } from "./paired-habit-browser.mjs";

export async function checkSiteSharing(origin, remote) {
  const db = new PGlite();
  const browser = await chromium.launch(process.env.CHROME_BIN
    ? { executablePath: process.env.CHROME_BIN } : { channel: "chrome" });
  const list = origin + "/NeckardtApps/sites";
  try {
    await bootstrap(db);
    await db.exec("create table auth.sessions(id uuid primary key, user_id uuid, oauth_client_id uuid, not_after timestamptz)");
    const owner = randomUUID(), viewer = randomUUID();
    await db.query("insert into auth.users(id) values ($1),($2)", [owner,viewer]);
    await db.query("insert into public.sites values ('garden','Garden',$1)", [owner]);
    await db.exec("insert into public.site_pages values ('garden','','Garden','<p>Private herbs</p>')");

    async function signIn(id) {
      const page = await browser.newPage();
      const session = randomUUID(), token = randomUUID();
      await db.query("insert into auth.sessions(id,user_id) values ($1,$2)", [session,id]);
      await page.addInitScript(({key,token,id}) => {
        if (window === window.top) localStorage.setItem(key,JSON.stringify({access_token:token,refresh_token:"fixture",
          token_type:"bearer",expires_at:Math.floor(Date.now()/1000)+3600,user:{id,aud:"authenticated"}}));
      }, {key:"sb-"+new URL(remote).hostname.split(".")[0]+"-auth-token",token,id});
      await page.route("**/*", async route => {
        const request = route.request(), url = new URL(request.url());
        if (url.origin === origin) return route.continue();
        if (url.origin !== remote) return route.abort();
        const headers = {"access-control-allow-origin":origin,
          "access-control-allow-headers":request.headers()["access-control-request-headers"] ?? "*"};
        if (request.method() === "OPTIONS") return route.fulfill({status:204,headers});
        assert.equal(request.headers().authorization,"Bearer "+token);
        const json = await db.transaction(async tx => {
          await tx.exec("set local role authenticated");
          await tx.query("select set_config('request.jwt.claim.sub',$1,true), set_config('request.jwt.claims',$2,true)",
            [id,JSON.stringify({sub:id,session_id:session,role:"authenticated",aud:"authenticated",is_anonymous:false})]);
          switch (url.pathname) {
            case "/rest/v1/sites": return (await tx.query("select slug,title,owner_id from public.sites")).rows;
            case "/rest/v1/site_pages": {
              const slug = url.searchParams.get("site_slug").slice(3);
              return url.searchParams.has("path")
                ? (await tx.query("select title,html from public.site_pages where site_slug=$1 and path=$2",
                  [slug,url.searchParams.get("path").slice(3)])).rows
                : (await tx.query("select path,title from public.site_pages where site_slug=$1",[slug])).rows;
            }
            case "/rest/v1/rpc/manage_site_viewers": {
              const {p_slug,p_action,p_viewer} = request.postDataJSON();
              const result = await tx.query("select public.manage_site_viewers($1,$2,$3) as ids",[p_slug,p_action,p_viewer ?? null]);
              return result.rows[0].ids;
            }
            default: return [];
          }
        });
        return route.fulfill({json,headers});
      });
      await page.goto(list);
      return page;
    }

    const shared = await signIn(viewer);
    await shared.getByText("Your sites and sites shared with you will appear here.").waitFor();
    await shared.getByText("Your account ID for receiving shares").click();
    const recipient = await shared.locator("details code").innerText();
    const own = await signIn(owner);
    await own.getByRole("button",{name:"Share Garden"}).click();
    await own.getByText("Only you can view this site.").waitFor();
    await own.getByLabel("Viewer’s account ID").fill(recipient);
    await own.getByRole("button",{name:"Grant view access"}).click();
    await own.getByText("Viewer access granted.").waitFor();
    await shared.reload();
    await shared.getByRole("link",{name:"Garden"}).waitFor();
    assert.equal(await shared.getByRole("button",{name:"Share Garden"}).count(),0);
    await shared.getByRole("link",{name:"Garden"}).click();
    await shared.frameLocator("iframe").getByText("Private herbs").waitFor();
    await own.getByRole("button",{name:"Remove "+recipient}).click();
    await own.getByText("Viewer access removed.").waitFor();
    await shared.reload();
    await shared.getByRole("heading",{name:"Page unavailable"}).waitFor();
  } finally {
    await browser.close();
    await db.close();
  }
}
