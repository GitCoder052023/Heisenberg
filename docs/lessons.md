# Lessons already learned

Heisenberg was extracted from a setup that served a real product. Most of its
rules exist because something below happened once. They are kept so they do
not happen to you.

| What happened | Why | What Heisenberg does |
| --- | --- | --- |
| A CI cleanup hook deleted the production API container | an ownership label put on an *image* is inherited by every container started from it, including production's; the reaper removed by that label | images are never labelled for reaping; reapers need two markers and never touch a compose project |
| A config change "provably" in the file never took effect | `compose up -d` only recreates containers whose definition changed; the config was a bind-mounted file | the gateway is reloaded explicitly and validated first |
| A reload kept serving the old config | a single-file bind mount pins the old inode when the file is replaced | the config *directory* is mounted and nginx runs with `-c` |
| A smoke test passed a broken release | it ran in the instant after `nginx -s reload`, while old workers still routed to the old release | cutover waits until fresh requests reach the new copy |
| The site went dark on a network with IPv6 addresses but no IPv6 route | `cloudflared` kept dialling Cloudflare over IPv6 | the tunnel is pinned to IPv4 |
| The database "timed out" while healthy | the home router stopped answering AAAA queries | documented in troubleshooting; check DNS first |
| Every deploy refused to start for days | a deploy killed mid-way left its lock behind | a lock whose holder is dead is taken over |
| An already-passed commit was refused as "CI pending" | a newer run of the same check was cancelled, hiding the earlier pass | cancelled and skipped runs are ignored when reading CI |
| A "clean" soak meant nothing | no traffic at night; "no errors" was trivially true | the soak sends synthetic smoke traffic across its window |
| Every visitor shared one rate limit | nginx trusted a different subnet than the one Docker used | both come from `network.subnet` |
| A release went live with development settings | the dev env file was copied to production | the env policy runs on the host and again inside the container |
| Monitoring did not alert during an outage | it ran on the same machine, which was the thing that was down | the edge Worker checks from outside |
