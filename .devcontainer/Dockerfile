# agentbox — a dev container built to run Claude Code and Codex in bypass mode.
#
# Slim Debian, not a language image: nothing in this box is a runtime, it is two
# agent CLIs and git. Both agents ship as standalone native binaries installed by
# their vendors' own scripts into the unprivileged user's home, so they can
# self-update — this container has NO sudo (see runArgs in devcontainer.json),
# and anything installed root-owned into /usr/local could never update itself.
#
# Need a language toolchain? Add a branch (the `python` branch is the worked
# example) or a devcontainer feature. Keeping it out of here is the point.
FROM debian:bookworm-slim

# Everything an interactive agent session needs must be baked in HERE — the
# running container drops all capabilities and sets no-new-privileges, so
# apt-get (and sudo) are unavailable at runtime. To add a package, edit this
# line and rebuild the container.
#
#   git, curl, ca-certificates  the job, and both installers
#   less                        git's pager
#   jq                          setup.sh merges Claude's settings.json with it,
#                               and both installers use it when present
#   zstd                        lets the Claude installer take its smaller
#                               download path
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ca-certificates curl git jq less zstd \
 && apt-get clean && rm -rf /var/lib/apt/lists/*

# The unprivileged user everything runs as. uid/gid 1000 matches the first human
# account on a typical Linux host, which keeps bind-mounted files owned sensibly
# there; on Docker Desktop the ownership is faked anyway.
ARG USERNAME=agent
ARG USER_UID=1000
ARG USER_GID=1000
RUN groupadd --gid "$USER_GID" "$USERNAME" \
 && useradd --uid "$USER_UID" --gid "$USER_GID" --create-home --shell /bin/bash "$USERNAME"

# The guardrails (see the README). Root-owned and outside the workspace ON
# PURPOSE: an agent running as `agent` cannot rewrite them, unlike anything that
# lives in the mounted repo.
COPY guards/ /usr/local/share/agentbox/
RUN chmod 0755 /usr/local/share/agentbox/bin/* /usr/local/share/agentbox/hooks/* \
 && chown -R root:root /usr/local/share/agentbox

# Pre-create the directories that named volumes get mounted onto, owned by the
# user, so each fresh volume inherits that ownership on first init. There is no
# sudo at runtime, so a missed chown here is unrecoverable without a rebuild.
#   ~/.claude      Claude Code config, login, history   (CLAUDE_CONFIG_DIR)
#   ~/.codex       Codex config, login, sessions        (CODEX_HOME)
#   ~/.config/gh   the gh CLI's GitHub token
#   /commandhistory  shell history that survives rebuilds
#   ~/.cache/uv    uv's wheel/download cache
RUN mkdir -p "/home/$USERNAME/.claude" "/home/$USERNAME/.codex" \
             "/home/$USERNAME/.config/gh" "/home/$USERNAME/.local/bin" \
             "/home/$USERNAME/.cache/uv" /commandhistory \
 && chown -R "$USER_UID:$USER_GID" "/home/$USERNAME" /commandhistory

# The agentbox bin dir goes FIRST so its `gh` shim shadows the real gh; both
# installers put their binary in ~/.local/bin. HOME is set explicitly because
# Docker's USER instruction does not change it, and both installers site their
# work off $HOME.
ENV HOME=/home/$USERNAME
ENV PATH=/usr/local/share/agentbox/bin:/home/$USERNAME/.local/bin:$PATH

# ENV alone is not enough: a LOGIN shell (`bash -l`, ssh, some task runners)
# sources /etc/profile, which overwrites PATH with a fixed default — dropping
# ~/.local/bin and, worse, the guard dir, so `bash -lc 'gh pr merge …'` would
# reach the real gh and walk straight past the shim. /etc/profile.d runs after
# that reset, so this puts the entries back. Root-owned, like the guards.
RUN printf '%s\n' \
      '# agentbox: restore PATH after /etc/profile resets it for login shells.' \
      "PATH=\"/usr/local/share/agentbox/bin:/home/$USERNAME/.local/bin:\$PATH\"" \
      'export PATH' \
      > /etc/profile.d/10-agentbox-path.sh \
 && chmod 0644 /etc/profile.d/10-agentbox-path.sh

USER $USERNAME

# Both agents come from their vendor's official installer, downloaded then run
# (not `curl | bash`) so a failed fetch fails the build instead of shipping an
# image without the agent. Each verifies its download against a published
# sha256 and lands in ~/.local/bin, which is writable — so `claude update` and
# re-running the Codex installer both work without root.
#
# CLAUDE_VERSION / CODEX_VERSION default to the current release: this image is
# rolling-latest by design, so a rebuild months from now installs whatever is
# current, not what you have today. For a reproducible rebuild, pass exact
# versions:  "build": { "args": { "CLAUDE_VERSION": "2.1.251",
#                                 "CODEX_VERSION": "0.152.0" } }
ARG CLAUDE_VERSION=stable
RUN curl -fsSL https://claude.ai/install.sh -o /tmp/install-claude.sh \
 && bash /tmp/install-claude.sh "$CLAUDE_VERSION" \
 && rm /tmp/install-claude.sh

# Codex's standalone installer — the vendor's primary install path, and the
# reason this image needs no Node at all. (The npm package is a Node shim that
# spawns this same Rust binary; using it would drag a ~1.5 GB language image in
# to launch a static executable.) CODEX_NON_INTERACTIVE because a build has no
# TTY to prompt at.
#
# CODEX_HOME is overridden FOR THE INSTALL ONLY. The installer unpacks ~320 MB
# into $CODEX_HOME/packages/standalone and symlinks ~/.local/bin/codex at it —
# and $CODEX_HOME at runtime is ~/.codex, which is a named VOLUME. Installing
# there would mean:
#   * ~320 MB copied into every per-repo volume (volumes are not shared between
#     images the way layers are, so that cost multiplies by repository), and
#   * a volume that already has content shadows the image's copy, leaving
#     `codex: command not found` — which is what every existing box would get
#     on its next rebuild, and what makes CODEX_VERSION silently stop working.
# So the program lives on the image at ~/.local/share/codex, and the volume at
# ~/.codex keeps only what should persist: config.toml, auth.json, history and
# sessions.
ARG CODEX_VERSION=latest
ENV CODEX_STANDALONE_HOME=/home/$USERNAME/.local/share/codex
RUN curl -fsSL https://chatgpt.com/codex/install.sh -o /tmp/install-codex.sh \
 && if [ "$CODEX_VERSION" = "latest" ]; then \
      CODEX_HOME="$CODEX_STANDALONE_HOME" CODEX_NON_INTERACTIVE=1 sh /tmp/install-codex.sh; \
    else \
      CODEX_HOME="$CODEX_STANDALONE_HOME" CODEX_NON_INTERACTIVE=1 sh /tmp/install-codex.sh --release "$CODEX_VERSION"; \
    fi \
 && rm /tmp/install-codex.sh \
 && test ! -e /home/$USERNAME/.codex/packages   # the volume mount point must stay empty

# ---------------------------------------------------------------------------
# Python, via uv: one tool for the interpreter, the virtualenv and the
# dependencies. Installed into the user's home like everything else here, so it
# needs no root and can update itself with `uv self update`.
# ---------------------------------------------------------------------------

# A C toolchain, for the packages that still have no wheel for this Python.
# Most don't need it — uv installs wheels when they exist — but the failure
# without it ("error: command 'gcc' failed") arrives in the middle of a sync and
# costs a rebuild to fix, which is the more annoying half of the trade. Drop
# this line if you want the image ~250 MB smaller and know your deps are pure
# wheels. Packages needing system libraries (libpq-dev for psycopg2, and so on)
# still need those added to the apt line above.
USER root
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      build-essential \
 && apt-get clean && rm -rf /var/lib/apt/lists/*
USER $USERNAME

ENV UV_INSTALL_DIR=/home/$USERNAME/.local/bin
ENV UV_PYTHON_INSTALL_DIR=/home/$USERNAME/.local/share/uv/python
# The uv cache is a named volume while the project lives on a bind mount, so uv
# cannot hardlink between them; copying avoids a warning on every single sync.
ENV UV_LINK_MODE=copy
RUN curl -fsSL https://astral.sh/uv/install.sh -o /tmp/install-uv.sh \
 && sh /tmp/install-uv.sh \
 && rm /tmp/install-uv.sh

# A uv-managed standalone interpreter, so the Debian system python is never
# touched and the version is a one-line change. Override per repo without
# editing this file:  "build": { "args": { "PYTHON_VERSION": "3.12" } }
ARG PYTHON_VERSION=3.13
ENV UV_PYTHON=${PYTHON_VERSION}
RUN uv python install "$PYTHON_VERSION"

CMD ["bash"]
