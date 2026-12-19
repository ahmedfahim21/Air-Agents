import { createHandler } from "./handler.ts";
function required(name: string) {
  const value = Deno.env.get(name);
  if (!value) throw new Error(name + " is required");
  return value;
}
Deno.serve(createHandler({
  project: required("SUPABASE_URL"),
  publishableKey: required("SUPABASE_PUBLISHABLE_KEY"),
  secretKey: required("SUPABASE_SECRET_KEY"),
  origin: required("BINDU_API_ORIGIN"),
  hookSecret: required("BINDU_APPROVAL_HOOK_SECRET"),
  team: Deno.env.get("APNS_TEAM_ID"),
  bundle: Deno.env.get("APNS_BUNDLE_ID") || "app.airagents.ios",
  development: Deno.env.get("APPLE_ENVIRONMENT") === "development",
  pushKey: Deno.env.get("APNS_PRIVATE_KEY"),
  pushId: Deno.env.get("APNS_KEY_ID"),
  sentry: Deno.env.get("SENTRY_DSN"),
}));
