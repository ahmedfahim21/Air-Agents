import { createBotHandler } from "./handler.ts";

Deno.serve(createBotHandler(Deno.env.get("BINDU_API_ORIGIN")));
