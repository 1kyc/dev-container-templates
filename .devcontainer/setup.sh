#!/usr/bin/env bash
# agentbox setup — runs on container create (and, quietly, on every start).
#
# Everything here is idempotent and none of it needs root: the container runs
# with cap-drop=ALL + no-new-privileges, so sudo is unavailable by design.
#
#   setup.sh            full run, prints a summary
#   setup.sh --quiet    same work, only speaks up when something needs you
#
# Re-run it by hand after logging in to gh, to pick up your commit identity:
#   bash .devcontainer/setup.sh
set -uo pipefail

QUIET=0
[ "${1:-}" = "--quiet" ] && QUIET=1
say()  { [ "$QUIET" = 1 ] || printf '%s\n' "$*"; }
warn() { printf '%s\n' "$*" >&2; }

WORKSPACE="$(pwd)"

# ---------------------------------------------------------------------------
# 1. Git, in the container's own global config (the host's ~/.gitconfig is not
#    mounted, so nothing here can affect your machine).
# ---------------------------------------------------------------------------

# Bind-mounted repos are owned by the host user, not `node`, which trips git's
# dubious-ownership check. Trust this one path — never '*', which would switch
# the check off for every repo the agent ever touches.
if ! git config --global --get-all safe.directory 2>/dev/null | grep -qxF "$WORKSPACE"; then
  git config --global --add safe.directory "$WORKSPACE"
fi

git config --global init.defaultBranch main
# There is no signing key in here; leave signing to your host.
git config --global commit.gpgsign false
git config --global tag.gpgsign false

# If this repo's origin is an SSH URL, rewrite it to HTTPS *for this container
# only* — there is no SSH key in here, but there is a GitHub token. This is a
# global url.insteadOf rule, so the repo's own .git/config (shared with your
# host through the bind mount) is left untouched.
git config --global --unset-all url."https://github.com/".insteadOf 2>/dev/null || true
git config --global --add url."https://github.com/".insteadOf "git@github.com:"
git config --global --add url."https://github.com/".insteadOf "ssh://git@github.com/"

# ---------------------------------------------------------------------------
# 2. GitHub: identity and credentials, from the repo-scoped token in `gh`.
# ---------------------------------------------------------------------------
GH_READY=0
if gh auth status >/dev/null 2>&1; then
  GH_READY=1

  name="${AGENTBOX_GIT_NAME:-}"
  email="${AGENTBOX_GIT_EMAIL:-}"
  if [ -z "$name" ] || [ -z "$email" ]; then
    login="$(gh api user -q .login 2>/dev/null || true)"
    uid="$(gh api user -q .id 2>/dev/null || true)"
    if [ -n "$login" ] && [ -n "$uid" ]; then
      name="${name:-$login}"
      email="${email:-${uid}+${login}@users.noreply.github.com}"
    fi
  fi
  if [ -n "$name" ] && [ -n "$email" ]; then
    git config --global user.name "$name"
    git config --global user.email "$email"
  fi

  # Teach git to authenticate with the gh token (writes a credential helper into
  # the container's global config).
  gh auth setup-git >/dev/null 2>&1 \
    || warn "agentbox: gh auth setup-git failed; git push may not authenticate."

  # A fine-grained token (github_pat_...) is what limits this container to this
  # one repository. A classic token (ghp_...) with the repo scope can reach
  # every repo you own, which quietly removes the main isolation guarantee.
  case "$(gh auth token 2>/dev/null || true)" in
    github_pat_*) : ;;
    "") : ;;
    *)
      warn ""
      warn "  !! agentbox: the token in gh is NOT a fine-grained token (github_pat_...)."
      warn "     A classic token reaches every repo on your account, so this container"
      warn "     is no longer limited to this repo. See README, 'The GitHub token'."
      warn ""
      ;;
  esac
fi

# ---------------------------------------------------------------------------
# 3. Agent defaults, seeded once into the persistent volumes. Yours to edit
#    afterwards — nothing here overwrites an existing file.
# ---------------------------------------------------------------------------
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
mkdir -p "$CLAUDE_DIR"
if [ ! -e "$CLAUDE_DIR/settings.json" ]; then
  cat > "$CLAUDE_DIR/settings.json" <<'JSON'
{
  "permissions": {
    "defaultMode": "bypassPermissions"
  }
}
JSON
  say "[agentbox] Seeded $CLAUDE_DIR/settings.json (bypass mode by default)."
fi

CODEX_DIR="${CODEX_HOME:-$HOME/.codex}"
mkdir -p "$CODEX_DIR"
if [ ! -e "$CODEX_DIR/config.toml" ]; then
  cat > "$CODEX_DIR/config.toml" <<'TOML'
# agentbox defaults. Codex runs unsandboxed here because the container is the
# sandbox: only this repo is mounted, and the GitHub token cannot reach others.
approval_policy = "never"
sandbox_mode = "danger-full-access"
TOML
  say "[agentbox] Seeded $CODEX_DIR/config.toml (bypass mode by default)."
fi

# ---------------------------------------------------------------------------
# 3b. Python environment, managed by uv.
#
#     The venv lives at UV_PROJECT_ENVIRONMENT (in the container's home, not the
#     workspace) so it never collides with a .venv your host built for this same
#     repo, and never crosses the bind mount.
#
#     This runs on every container start, but does real work only when a
#     dependency file changed — a fingerprint keeps normal starts instant.
# ---------------------------------------------------------------------------
VENV="${UV_PROJECT_ENVIRONMENT:-$HOME/.venv}"
DEPS_STAMP="$VENV/.agentbox-deps"
DEP_FILES="pyproject.toml uv.lock requirements.txt requirements-dev.txt"

deps_fingerprint() {
  for f in $DEP_FILES; do
    [ -f "$WORKSPACE/$f" ] && sha256sum "$WORKSPACE/$f"
  done | sha256sum | cut -d' ' -f1
}

sync_python() {
  if [ -f "$WORKSPACE/pyproject.toml" ]; then
    say "[agentbox] uv sync (pyproject.toml)..."
    ( cd "$WORKSPACE" && uv sync ) || return 1
  elif [ -f "$WORKSPACE/requirements.txt" ]; then
    say "[agentbox] uv pip install -r requirements.txt..."
    uv venv "$VENV" >/dev/null || return 1
    uv pip install --python "$VENV/bin/python" -r "$WORKSPACE/requirements.txt" || return 1
    if [ -f "$WORKSPACE/requirements-dev.txt" ]; then
      uv pip install --python "$VENV/bin/python" -r "$WORKSPACE/requirements-dev.txt" || return 1
    fi
  else
    # No dependency file yet: still give the box a working interpreter, so
    # `python` in a terminal is the managed one rather than Debian's.
    [ -x "$VENV/bin/python" ] || uv venv "$VENV" >/dev/null || return 1
  fi
  deps_fingerprint > "$DEPS_STAMP"
}

if command -v uv >/dev/null 2>&1; then
  if [ ! -x "$VENV/bin/python" ] \
     || [ ! -f "$DEPS_STAMP" ] \
     || [ "$(cat "$DEPS_STAMP" 2>/dev/null)" != "$(deps_fingerprint)" ]; then
    if ! sync_python; then
      warn ""
      warn "  !! agentbox: python dependency sync FAILED. The venv is incomplete."
      warn "     Fix the error above, then re-run: bash .devcontainer/setup.sh"
      warn ""
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 4. Shell niceties. ~/.bashrc lives in the image, not a volume, so this is
#    re-applied after every rebuild; the marker keeps it idempotent.
# ---------------------------------------------------------------------------
BASHRC="$HOME/.bashrc"
MARKER="# agentbox shell setup"
if ! grep -qF "$MARKER" "$BASHRC" 2>/dev/null; then
  cat >> "$BASHRC" <<'RC'

# agentbox shell setup
shopt -s histappend
PROMPT_COMMAND="history -a${PROMPT_COMMAND:+; $PROMPT_COMMAND}"
# Both agents are already configured for bypass mode (see ~/.claude/settings.json
# and ~/.codex/config.toml); these just make it explicit at the call site.
alias cc='claude --dangerously-skip-permissions'
alias cx='codex --dangerously-bypass-approvals-and-sandbox'
# Start every terminal in the project venv, so `python` and `pytest` are the
# project's and not Debian's.
[ -f "${UV_PROJECT_ENVIRONMENT:-$HOME/.venv}/bin/activate" ] \
  && . "${UV_PROJECT_ENVIRONMENT:-$HOME/.venv}/bin/activate"
RC
fi

# ---------------------------------------------------------------------------
# 5. Guardrail health check.
# ---------------------------------------------------------------------------
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  HOOKS_DIR="$(git rev-parse --git-path hooks 2>/dev/null || true)"
else
  # Not a git repo (yet) — nothing to guard, and no reason to alarm anyone.
  HOOKS_DIR=/usr/local/share/agentbox/hooks
fi
case "$HOOKS_DIR" in
  /usr/local/share/agentbox/hooks*) : ;;
  *)
    warn ""
    warn "  !! agentbox: the pre-push guard is NOT active for this repo."
    warn "     git resolves hooks to: ${HOOKS_DIR:-<unknown>}"
    warn "     Something (usually a repo-local core.hooksPath, e.g. husky) is"
    warn "     overriding it. Pushes to main are unguarded until that is fixed."
    warn ""
    ;;
esac

# ---------------------------------------------------------------------------
# 6. Summary.
# ---------------------------------------------------------------------------
if [ "$GH_READY" = 0 ]; then
  cat <<'MSG'

  ---------------------------------------------------------------------------
  agentbox: one-time GitHub setup needed.

  Create a fine-grained token limited to THIS repository
  (https://github.com/settings/personal-access-tokens/new - Repository
  access: Only select repositories; Permissions: Contents RW,
  Pull requests RW, Metadata RO), then in this terminal:

      gh auth login --hostname github.com --git-protocol https
        -> choose "Paste an authentication token"

      bash .devcontainer/setup.sh      # picks up your commit identity

  Then log the agents in (once each; both persist across rebuilds):

      claude          -> /login
      codex login

  ---------------------------------------------------------------------------

MSG
  exit 0
fi

if [ "$QUIET" = 0 ]; then
  merges="blocked"
  [ "${AGENTBOX_ALLOW_MERGE:-0}" = "1" ] && merges="allowed"
  cat <<MSG

  ---------------------------------------------------------------------------
  agentbox ready.

    repo        $WORKSPACE
    commits as  $(git config --global user.name) <$(git config --global user.email)>
    github      $(gh api user -q .login 2>/dev/null || echo '?') (repo-scoped token)
    protected   ${AGENTBOX_PROTECTED_BRANCHES:-<none>}   (push blocked)
    merges      $merges
    python      $("$VENV/bin/python" --version 2>/dev/null || echo 'not built') at $VENV

    agents      cc  = claude --dangerously-skip-permissions
                cx  = codex --dangerously-bypass-approvals-and-sandbox
                log in once: run 'claude' then /login, and 'codex login'
  ---------------------------------------------------------------------------

MSG
fi
