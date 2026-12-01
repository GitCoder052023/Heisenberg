# Troubleshooting

Start with `hb status`, then `hb verify`. They are read-only.

| Symptom | Likely cause | Do |
| --- | --- | --- |
| Cloudflare error 1033 / 530 | the tunnel is down: Mac asleep or offline, agent not loaded, network | `hb agents status`, `hb tunnel status`, `~/Library/Logs/heisenberg/<app>/tunnel.log` |
| 502 / 504 through Cloudflare | the tunnel is up but nginx or the app is not | `hb status`, `hb logs gateway`, `hb logs app` |
| tunnel keeps dropping with "no route to host" over IPv6 | the network has IPv6 addresses but no IPv6 route | the rendered tunnel config already pins `edge-ip-version: "4"`; re-run `hb tunnel setup` if yours predates it |
| the app is up but its database calls time out, and DNS inside containers fails | the router stopped answering some DNS queries (often AAAA) | `dig @<router> <host> AAAA`; set the Mac's DNS to 1.1.1.1 as a fallback |
| `hb deploy` says "another deploy is running" | a deploy is in progress, or one was killed | a dead holder's lock is taken over automatically; otherwise wait |
| a commit is never deployed | it failed a gate earlier | `hb status` lists failed releases; push a fix, or `hb deploy <tag> --force` |
| auto-deploy does nothing | paused, offline, CI pending, or the agent is not loaded | `hb watch` by hand prints why; `~/Library/Logs/heisenberg/<app>/watch.log` |
| deploy fails at **health** | the app never answered 2xx on `app.readyPath`, or not matching `app.readyMatch` | the incident report has the last answer and logs; `hb logs app` |
| deploy fails at **soak** | crash line, restart or 5xx after going live | the incident report; production is already back on the previous release |
| `hb doctor`: Docker VM memory | two copies run during a deploy | raise it in Docker Desktop, or lower `resources.memory` |
| everything down after a reboot | Docker Desktop starts only after login | log in; with FileVault on this is expected |
| Docker commands hang | Docker Desktop's engine is wedged | quit Docker Desktop (if that hangs: `killall com.docker.backend`), `open -a Docker`; containers come back by their restart policy |

## Emergency

```bash
hb pause                      # take it off the internet now
hb rollback                   # back to the previous release
hb deploy <sha> --skip-ci-gate   # ship a fix without waiting for CI
```
