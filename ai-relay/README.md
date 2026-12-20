# ATH Remote AI relay

Lets the "Assistant IA ATH" button in ATH Remote diagnose and fix a client's Windows PC with Claude.
The client's app sends the problem and command results here; this service calls Claude and sends
back one step at a time. The Claude API key stays on the server.

## Deploy on Dokploy

1. In the `helpdesk` project, create a **Compose** service from this repository, compose path
   `ai-relay/docker-compose.yml`.
2. Environment:
   - `ANTHROPIC_API_KEY`: a key from console.anthropic.com (billed per use)
   - `ATH_AI_ADMIN_KEY`: any long secret (opens the admin page)
3. DNS: add an `A` record `remote-ai.ath-technology.com` → `62.171.177.127`.
4. Domains: add `remote-ai.ath-technology.com`, service `ai-relay`, port `8090`, HTTPS on (Let's Encrypt).
5. Check `https://remote-ai.ath-technology.com/health` returns `{"status":"ok"}`.

Admin page: `https://remote-ai.ath-technology.com/admin?key=<ATH_AI_ADMIN_KEY>`. Click **Nouveau code client** to get a
one-time 6-digit code (valid 24 h) and give it to the client; the assistant will not start without one, so
nobody else can spend your Claude credits. The page also lists recent sessions (kept 3 hours); every proposed
command is also in the service logs in Dokploy.

Limits (env): `ATH_AI_MAX_SESSIONS_PER_DAY` (40), `ATH_AI_MAX_STEPS` (40 Claude calls per session),
`ATH_AI_MODEL` (`claude-opus-5-5`), `ATH_AI_EFFORT` (`high`).

Changing the domain means changing `athAiUrl` in `ath_assistant.dart` and rebuilding the app.
