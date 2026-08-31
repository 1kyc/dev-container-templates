# agentbox — a dev container built to run Claude Code and Codex in bypass mode.
#
# Node base image because Codex ships as an npm package. Claude Code comes from
# its native installer. Both land under the unprivileged user's home so they can
# self-update: this container has NO sudo (see runArgs in devcontainer.json), so
# anything installed root-owned into /usr/local could never update itself.
FROM node:24-bookworm

# Everything an interactive agent session needs must be baked in HERE — the
# running container drops all capabilities and sets no-new-privileges, so
# apt-get (and sudo) are unavailable at runtime. To add a package, edit this
# line and rebuild the container.
# (node:24-bookworm already carries git/curl/ca-certificates; less and jq are
# what git's pager and any JSON poking need.)
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      jq less \
 && apt-get clean && rm -rf /var/lib/apt/lists/*

# The guardrails (see guards/README in the repo README). Root-owned and outside
# the workspace ON PURPOSE: an agent running as `node` cannot rewrite them,
# unlike anything that lives in the mounted repo.
COPY guards/ /usr/local/share/agentbox/
RUN chmod 0755 /usr/local/share/agentbox/bin/* /usr/local/share/agentbox/hooks/* \
 && chown -R root:root /usr/local/share/agentbox

# Pre-create the directories that named volumes get mounted onto, owned by
# `node`, so each fresh volume inherits that ownership on first init. There is
# no sudo at runtime, so a missed chown here is unrecoverable without a rebuild.
#   ~/.claude      Claude Code config, login, history   (CLAUDE_CONFIG_DIR)
#   ~/.codex       Codex config, login, sessions        (CODEX_HOME)
#   ~/.config/gh   the gh CLI's GitHub token
#   /commandhistory  shell history that survives rebuilds
#   ~/.cache/uv    uv's wheel/download cache
RUN mkdir -p /home/node/.claude /home/node/.codex /home/node/.config/gh \
             /home/node/.cache/uv /commandhistory \
 && chown -R node:node /home/node/.claude /home/node/.codex /home/node/.config \
                       /home/node/.cache /commandhistory

USER node

# npm's global prefix inside the user's home, so `npm install -g` (and therefore
# updating Codex) works without root. ~/.local/bin is where the Claude installer
# puts its binary. The agentbox bin dir goes FIRST so its `gh` shim shadows the
# real gh.
ENV NPM_CONFIG_PREFIX=/home/node/.npm-global
ENV PATH=/usr/local/share/agentbox/bin:/home/node/.npm-global/bin:/home/node/.local/bin:$PATH

# ENV alone is not enough: a LOGIN shell (`bash -l`, ssh, some task runners)
# sources /etc/profile, which overwrites PATH with a fixed default — dropping
# the npm prefix and, worse, the guard dir, so `bash -lc 'gh pr merge …'` would
# reach the real gh and walk straight past the shim. /etc/profile.d runs after
# that reset, so this puts the entries back. Root-owned, like the guards.
USER root
RUN printf '%s\n' \
      '# agentbox: restore PATH after /etc/profile resets it for login shells.' \
      'PATH="/usr/local/share/agentbox/bin:/home/node/.npm-global/bin:/home/node/.local/bin:$PATH"' \
      'export PATH' \
      > /etc/profile.d/10-agentbox-path.sh \
 && chmod 0644 /etc/profile.d/10-agentbox-path.sh
USER node

RUN mkdir -p /home/node/.npm-global

# Claude Code, native installer. Downloaded then run (not `curl | bash`) so a
# failed fetch fails the build instead of shipping an image without Claude.
# The installer verifies the binary it downloads against a published sha256.
#
# CLAUDE_VERSION / CODEX_VERSION default to the current release: this image is
# rolling-latest by design, so a rebuild months from now installs whatever is
# current, not what you have today. For a reproducible rebuild, pass exact
# versions:  "build": { "args": { "CLAUDE_VERSION": "2.1.251",
#                                 "CODEX_VERSION": "0.151.0" } }
ARG CLAUDE_VERSION=stable
RUN curl -fsSL https://claude.ai/install.sh -o /tmp/install-claude.sh \
 && bash /tmp/install-claude.sh "$CLAUDE_VERSION" \
 && rm /tmp/install-claude.sh

# Codex CLI. Rebuild to pick up a new release, or update in place with
# `npm install -g @openai/codex@latest` (no sudo needed, see prefix above).
ARG CODEX_VERSION=latest
RUN npm install -g "@openai/codex@${CODEX_VERSION}" \
 && npm cache clean --force

# ---------------------------------------------------------------------------
# Python, via uv: one tool for the interpreter, the virtualenv and the
# dependencies. Installed into the user's home like everything else here, so it
# needs no root and can update itself with `uv self update`.
# ---------------------------------------------------------------------------
ENV UV_INSTALL_DIR=/home/node/.local/bin
ENV UV_PYTHON_INSTALL_DIR=/home/node/.local/share/uv/python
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
