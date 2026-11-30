# Security Policy

Heisenberg puts a backend on the internet from a machine in someone's home or
office, so security problems in it matter. Thank you for looking.

## Reporting a vulnerability

**Please do not open a public issue.** Report privately through GitHub:
[Report a vulnerability](https://github.com/GitCoder052023/Heisenberg/security/advisories/new).

Include what you found, how to reproduce it, and what an attacker could do
with it. You will get an acknowledgement within 72 hours and a plan within a
week. Once a fix is released we will credit you, unless you prefer otherwise.

## Supported versions

| Version | Supported |
| --- | --- |
| 0.1.x | yes |
| older | no |

## What is in scope

- Anything that exposes a port, service or file beyond what the docs promise
  (see [docs/security.md](docs/security.md) for the model).
- Ways to make the gateway forward what it should refuse, or to defeat its
  rate limits or the real-client-IP handling.
- Secrets (the app's env file, tunnel credentials, tokens) leaking into logs,
  incident reports, rendered config readable by others, or git.
- Command injection through settings, file names, git refs or other input `hb` reads.
- The edge Worker's control endpoint, the CI runner guards and reapers.

Out of scope: vulnerabilities in your own app, in Docker, Cloudflare or macOS
themselves (report those upstream), and problems that need someone who already
controls your user account.
