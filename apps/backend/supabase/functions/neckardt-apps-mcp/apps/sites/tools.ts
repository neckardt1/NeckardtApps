import { z } from "zod";
import { dataTool } from "../../data-tool.ts";

const title = z.string().trim().min(1);
const html = z.string().min(1);
const path = z.string().regex(/^[a-z0-9]+(-[a-z0-9]+)*(\/[a-z0-9]+(-[a-z0-9]+)*)*$/);

export const uploadPrivateSite = dataTool("upload_private_site",
  "Create a new owner-only static HTML site. Supply the homepage and optional named pages. Use inline CSS and embedded images. The entire JSON request must fit in 64 KiB. Existing slugs cannot be replaced. Returns the private URL. Owners can grant read access from the Sites list.",
  z.strictObject({
    slug: z.string().regex(/^[a-z0-9]+(-[a-z0-9]+)*$/), title, html,
    pages: z.array(z.strictObject({ path, title, html })).optional(),
  }), { readOnlyHint: false, destructiveHint: false });
