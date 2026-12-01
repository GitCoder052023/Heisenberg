# ==============================================================================
# Heisenberg -- self-hosted GitHub Actions runner (Linux, arm64 or x64)
# ==============================================================================
# Built from GitHub's own runner release, checksum-pinned, rather than a
# third-party runner image: this container runs on the machine that serves
# production, so its provenance is worth the few extra lines.
#
# Built for the Docker daemon's own architecture -- arm64 on a Mac or an ARM
# server, x64 (amd64) on most Linux machines -- on purpose: the machine builds
# the production image itself, so an image CI builds here is the same
# architecture as the one that ships. The architecture is read inside the build
# (dpkg), so it is right with BuildKit or without it.
#
# There is no Docker daemon inside. The host's socket is mounted in, so a
# job's `docker build` and the containers it boots are siblings of the
# production stack rather than nested inside the runner. That is convenient,
# and it is exactly why the guard hooks exist (see ci-runner/README.md).
#
# `hb runners build` passes the version, checksum and extra packages from
# heisenberg.json; the defaults below only matter for a manual build.
# ==============================================================================
FROM debian:bookworm-slim

ARG RUNNER_VERSION=2.338.2
ARG RUNNER_SHA256_ARM64=670adb2f268fe21dcbb58b3db0e0aa9d5b3bddfe2c651481336e561ff86de945
ARG RUNNER_SHA256_X64=baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40
# Space-separated Debian packages your jobs need on top of the basics.
ARG EXTRA_PACKAGES=""

ENV DEBIAN_FRONTEND=noninteractive \
    RUNNER_MANUALLY_TRAP_SIG=1 \
    ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg git jq openssl sudo unzip zip \
      libicu72 liblttng-ust1 libkrb5-3 zlib1g \
      ${EXTRA_PACKAGES} \
    && rm -rf /var/lib/apt/lists/*

# The Docker CLI and buildx only -- the daemon is the host's -- and the GitHub
# CLI, both from their vendors' signed apt repositories. gh is here because
# steps that file issues or read releases run on these runners too, and a
# missing gh fails them with nothing but "command not found".
RUN install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
         -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && chmod a+r /etc/apt/keyrings/docker.asc /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && arch="$(dpkg --print-architecture)" \
    && echo "deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian bookworm stable" \
       > /etc/apt/sources.list.d/docker.list \
    && echo "deb [arch=${arch} signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
       > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends docker-ce-cli docker-buildx-plugin gh \
    && rm -rf /var/lib/apt/lists/*

RUN useradd -m -s /bin/bash runner

# GitHub names the architectures arm64 and x64; Debian, arm64 and amd64. Any
# other architecture has no runner release, and the build stops here.
WORKDIR /home/runner/actions-runner
RUN case "$(dpkg --print-architecture)" in \
      arm64) arch=arm64; sha="${RUNNER_SHA256_ARM64}" ;; \
      amd64) arch=x64;   sha="${RUNNER_SHA256_X64}" ;; \
      *) echo "no GitHub runner release for $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac \
    && curl -fsSL -o runner.tar.gz \
      "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-${arch}-${RUNNER_VERSION}.tar.gz" \
    && echo "${sha}  runner.tar.gz" | sha256sum -c - \
    && tar xzf runner.tar.gz \
    && rm runner.tar.gz \
    && ./bin/installdependencies.sh \
    && chown -R runner:runner /home/runner

# Run before and after every job by the runner itself, not by the workflow, so
# a workflow edit cannot skip them and a cancelled job still gets its cleanup.
# Owned by root, so a job (which runs as `runner`) cannot rewrite the guards
# the next job runs under.
COPY hooks/ /home/runner/hooks/
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh /home/runner/hooks/*.sh \
    && chown -R root:root /home/runner/hooks

ENV ACTIONS_RUNNER_HOOK_JOB_STARTED=/home/runner/hooks/job-started.sh \
    ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/home/runner/hooks/job-completed.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
