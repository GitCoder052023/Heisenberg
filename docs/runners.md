# Free CI on the same Mac

`hb runners` runs self-hosted GitHub Actions runners on this Mac for your app's
repository. They start only while GitHub has a run queued or in progress, stop
`HB_RUNNERS_IDLE_MINUTES` after the last one, and never run unattended. Your CI
then costs nothing and builds on the same machine that builds production's
image, so a deploy can ship the exact image CI tested.

```bash
# heisenberg.env
HB_RUNNERS=on
```

```yaml
# .github/workflows/ci.yml
jobs:
  test:
    runs-on: [self-hosted, linux, arm64, hb-<app>]
```

Production comes first. Before every job, a guard refuses to run it (failing
it, so "the host was not safe" never reads as "the tests passed") when disk is
low or production is unhealthy, and waits for a deploy in progress to finish.
After every job, a cleanup hook removes only what that job started: resources
carrying two ownership markers set on the resource itself, never anything that
belongs to a compose project.

The full reference (commands, settings, the native macOS runner, the guards and
the security of registration tokens) is in
[ci-runner/README.md](../ci-runner/README.md).
