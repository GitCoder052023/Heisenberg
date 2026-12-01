# The edge Worker (optional)

A small Cloudflare Worker in front of your hostname that:

1. **answers for the Mac when it cannot.** When the Mac is asleep, offline or
   rebooting, visitors get a 503 with `Retry-After` (JSON for API clients, a
   short page for browsers) instead of Cloudflare's error page. An app's own 503
   passes through unchanged;
2. **knows about planned downtime.** `hb pause` tells it, and until `hb resume`
   it answers the maintenance response without trying the Mac;
3. **checks uptime from outside** every `edge.checkMinutes` and sends a
   Telegram message after two failed checks in a row, and again on recovery.
   Monitoring that runs on the Mac goes silent exactly when the Mac does.

Every request to your hostname then runs the Worker, so mind your Workers
plan's daily request allowance.

## Set it up

```bash
hb edge init        # creates ~/.heisenberg/<app>/edge.env with a random token
```

In `heisenberg.json`, set the zone:

```json
"edge": { "zone": "example.com" }
```

Create the KV namespace once and render the project:

```bash
hb edge render                      # writes ~/.heisenberg/<app>/edge/
cd ~/.heisenberg/<app>/edge
npx wrangler kv namespace create HB_KV
```

Put the id it prints in `heisenberg.json` as `edge.kvNamespace`, run
`hb edge render` again, then:

```bash
npx wrangler secret put HB_EDGE_TOKEN        # the value in edge.env
npx wrangler secret put TELEGRAM_BOT_TOKEN   # optional
npx wrangler secret put TELEGRAM_CHAT_ID     # optional
npx wrangler deploy
```

Finally set `edge.enabled` to `true` in `heisenberg.json`, and check: `hb edge status`.
