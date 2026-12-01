# The offline suites on Linux: Debian, bash 5, GNU userland, Node, and the
# tools hb calls (their behaviour is stubbed by the tests; they only have to
# exist where a test expects a real one; systemd is here for systemd-analyze,
# which checks the rendered units). Used by tests/linux/run.sh.
FROM node:24-bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends bash git curl ca-certificates openssl jq iproute2 procps shellcheck systemd \
    && rm -rf /var/lib/apt/lists/*
# Not root: permission and ownership checks behave as they do for a real user.
RUN useradd -m -u 1500 tester
USER tester
WORKDIR /home/tester
