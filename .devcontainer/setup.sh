#!/usr/bin/env bash
# agentbox setup — runs on container create (and, quietly, on every start).
#
# None of it needs root: the container runs with cap-drop=ALL +
# no-new-privileges, so sudo is unavailable by design.
#
#   setup.sh            full run, prints a summary
#   setup.sh --quiet    same work, only speaks up when something needs you
#
# Re-run it by hand after logging in to gh, to pick up your commit identity:
#   bash .devcontainer/setup.sh
#
# Steps the isolation depends on run through must(): if one fails, the script
# exits non-zero and the container's lifecycle command fails with it, rather
# than reporting "agentbox ready" over a half-configured box. Advisory checks
# are allowed to fail quietly.
set -uo pipefail

QUIET=0
[ "${1:-}" = "--quiet" ] && QUIET=1
say()  { [ "$QUIET" = 1 ] || printf '%s\n' "$*"; }
warn() { printf '%s\n' "$*" >&2; }
die()  { warn ""; warn "  xx agentbox: $*"; warn ""; exit 1; }
must() { "$@" || die "required setup step failed: $*"; }

WORKSPACE="$(pwd)"

# ---------------------------------------------------------------------------
# 1. Git, in the container's own global config.
# ---------------------------------------------------------------------------

# Bind-mounted repos are owned by the host user, not `node`, which trips git's
# dubious-ownership check. Trust this one path — never '*', which would switch
# the check off for every repo the agent ever touches.
if ! git config --global --get-all safe.directory 2>/dev/null | grep -qxF "$WORKSPACE"; then
  must git config --global --add safe.directory "$WORKSPACE"
fi

must git config --global init.defaultBranch main
# There is no signing key in here; leave signing to your host.
must git config --global commit.gpgsign false
must git config --global tag.gpgsign false

# If this repo's origin is an SSH URL, rewrite it to HTTPS *for this container
# only* — there is no SSH key in here, but there is a GitHub token. This is a
# global url.insteadOf rule, so the repo's own .git/config (shared with your
# host through the bind mount) is left untouched.
git config --global --unset-all url."https://github.com/".insteadOf 2>/dev/null || true
must git config --global --add url."https://github.com/".insteadOf "git@github.com:"
must git config --global --add url."https://github.com/".insteadOf "ssh://git@github.com/"

# ---------------------------------------------------------------------------
# 2. Keep the host out.
#
#    With its DEFAULT settings the VS Code Dev Containers extension copies your
#    host ~/.gitconfig in, installs a credential helper that bridges to your
#    host's credential store, copies your Docker registry credentials, and
#    forwards your SSH agent when one is running. Every one of those hands the
#    agent reach far beyond this repo.
#
#    devcontainer.json neutralises the credential bridge declaratively (the
#    GIT_CONFIG_* block) and empties SSH_AUTH_SOCK. The real fix is host-side —
#    README, "Host settings you must set". This section removes what it can and
#    is loud about the rest, because a silent leak is the whole problem.
# ---------------------------------------------------------------------------
LEAKS=0

# Nothing in this container uses Docker, so copied registry credentials are pure
# risk. This file is in the container's own filesystem; deleting it touches
# nothing on your host.
if [ -s "$HOME/.docker/config.json" ] \
   && grep -q '"auths"' "$HOME/.docker/config.json" 2>/dev/null; then
  rm -f "$HOME/.docker/config.json"
  LEAKS=1
  warn ""
  warn "  !! agentbox: deleted host Docker registry credentials that the editor"
  warn "     copied in. Set \"dev.containers.dockerCredentialHelper\": false."
fi

# Any credential helper that is not ours points somewhere we do not control.
# (The second grep drops entries with an EMPTY value — those are chain resets,
# which is exactly what we want to see. Note git prints an empty value as the
# key followed by a trailing space, hence [[:space:]]*$ rather than $.)
foreign_helpers="$(git config --show-origin --get-regexp '^credential\..*helper$' 2>/dev/null \
                   | grep -v 'gh auth git-credential' \
                   | grep -vE 'credential\.[^[:space:]]*helper[[:space:]]*$' \
                   || true)"
if [ -n "$foreign_helpers" ]; then
  LEAKS=1
  warn ""
  warn "  !! agentbox: a git credential helper other than gh's is configured:"
  printf '%s\n' "$foreign_helpers" | sed 's/^/       /' >&2
  warn "     That is usually the editor's bridge to your HOST credential store,"
  warn "     which reaches every repo you have ever pushed to. The GIT_CONFIG_*"
  warn "     block in devcontainer.json overrides it, but fix the source:"
  warn "     \"dev.containers.gitCredentialHelperConfigLocation\": \"none\"."
fi

# An agent socket is a key to every host you can ssh to.
if [ -n "${SSH_AUTH_SOCK:-}" ]; then
  LEAKS=1
  warn ""
  warn "  !! agentbox: SSH_AUTH_SOCK is set ($SSH_AUTH_SOCK) — your host's SSH"
  warn "     agent has been forwarded in. Nothing in here needs it; new shells"
  warn "     unset it, but processes the editor starts may still see it."
fi

[ "$LEAKS" = 1 ] && warn ""

# ---------------------------------------------------------------------------
# 3. GitHub: identity and credentials, from the token in `gh`.
# ---------------------------------------------------------------------------
GH_READY=0
TOKEN_KIND="unknown"
TOKEN_REPOS=""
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
    must git config --global user.name "$name"
    must git config --global user.email "$email"
  fi

  # Writes a credential helper into ~/.gitconfig. devcontainer.json's
  # GIT_CONFIG_* block sets the same helper at higher precedence; this one is
  # the fallback for anyone who removes that block.
  gh auth setup-git >/dev/null 2>&1 \
    || warn "agentbox: gh auth setup-git failed; git push may not authenticate."

  # A fine-grained token (github_pat_...) is the mechanism that CAN limit this
  # container to selected repositories. It does not by itself prove the token
  # was limited to one — see the reach check below.
  case "$(gh auth token 2>/dev/null || true)" in
    github_pat_*) TOKEN_KIND="fine-grained" ;;
    "")           TOKEN_KIND="unknown" ;;
    gho_*)        TOKEN_KIND="oauth"
                  warn ""
                  warn "  !! agentbox: gh holds an OAuth token from a browser login, not a"
                  warn "     fine-grained token. It carries your whole account's access."
                  warn "     See README, 'The GitHub token'."
                  warn "" ;;
    *)            TOKEN_KIND="classic"
                  warn ""
                  warn "  !! agentbox: the token in gh is NOT fine-grained (github_pat_...)."
                  warn "     A classic token reaches every repo on your account, so this"
                  warn "     container is not limited to this repo at all."
                  warn "     See README, 'The GitHub token'."
                  warn "" ;;
  esac

  # How many repositories the token can actually reach. Advisory, and only on a
  # full run: being fine-grained says nothing about how many repos you selected
  # when you created it, and a token granted three looks exactly like a token
  # granted one.
  if [ "$QUIET" = 0 ] && [ "$GH_READY" = 1 ]; then
    TOKEN_REPOS="$(gh api 'user/repos?per_page=100' -q '.[].full_name' 2>/dev/null | wc -l | tr -d ' ')"
    [ "$TOKEN_REPOS" = 0 ] && TOKEN_REPOS=""
    if [ -n "$TOKEN_REPOS" ] && [ "$TOKEN_REPOS" -gt 1 ] 2>/dev/null; then
      warn ""
      warn "  !! agentbox: this token reaches $TOKEN_REPOS repositories, not just this one."
      warn "     Fine-grained tokens can select several repos. If that was not"
      warn "     deliberate, re-issue it with 'Only select repositories' set to"
      warn "     this repo alone."
      warn ""
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 4. Agent defaults — put both agents in bypass mode, ONCE.
#
#    Guarded by a stamp file rather than by "does the config exist", for two
#    reasons. The Claude installer writes its own settings.json (channel
#    preference) at image build time, so "create if absent" silently skipped the
#    bypass setting and left the box asking for approvals. And once you have
#    edited these files they are yours: with the stamp in place, later starts
#    never touch them again.
# ---------------------------------------------------------------------------
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
CODEX_DIR="${CODEX_HOME:-$HOME/.codex}"
must mkdir -p "$CLAUDE_DIR" "$CODEX_DIR"
SEED_STAMP="$CLAUDE_DIR/.agentbox-seeded"

seed_claude() {
  local f="$CLAUDE_DIR/settings.json"
  if [ ! -s "$f" ]; then
    cat > "$f" <<'JSON'
{
  "permissions": {
    "defaultMode": "bypassPermissions"
  }
}
JSON
    return
  fi
  # A settings.json is already here (the installer's). Merge, don't clobber.
  if ! command -v jq >/dev/null 2>&1; then
    warn "agentbox: jq is missing, so $f was left alone."
    warn "          Add \"permissions\": { \"defaultMode\": \"bypassPermissions\" } by hand."
    return
  fi
  local merged
  merged="$(jq '.permissions.defaultMode = "bypassPermissions"' "$f")" || return 1
  printf '%s\n' "$merged" > "$f"
}

if [ ! -e "$SEED_STAMP" ]; then
  seed_claude || die "could not seed $CLAUDE_DIR/settings.json"

  if [ ! -s "$CODEX_DIR/config.toml" ]; then
    cat > "$CODEX_DIR/config.toml" <<'TOML' || die "could not seed $CODEX_DIR/config.toml"
# agentbox defaults. Codex runs unsandboxed here because the container is the
# sandbox: only this repo is mounted, and the GitHub token cannot reach others.
approval_policy = "never"
sandbox_mode = "danger-full-access"
TOML
  fi

  : > "$SEED_STAMP" || die "could not write $SEED_STAMP"
  say "[agentbox] Put Claude Code and Codex in bypass mode (one time; edit"
  say "[agentbox] ~/.claude/settings.json and ~/.codex/config.toml freely from here)."
fi

# ---------------------------------------------------------------------------
# 4b. Python environment, managed by uv.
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
    # uv sync is an exact sync: it removes packages you dropped, too.
    say "[agentbox] uv sync (pyproject.toml)..."
    ( cd "$WORKSPACE" && uv sync ) || return 1
  elif [ -f "$WORKSPACE/requirements.txt" ]; then
    # `uv pip install -r` only adds and upgrades — a package you delete from
    # requirements.txt would linger, so the venv would drift from the file it
    # claims to match. Rebuild it instead. That is cheap: it is disposable, it
    # lives outside the workspace, and the uv cache volume means no re-download.
    say "[agentbox] Rebuilding the venv from requirements.txt..."
    rm -rf "$VENV"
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
# 5. Shell niceties. ~/.bashrc lives in the image, not a volume, so this is
#    re-applied after every rebuild; the marker keeps it idempotent.
# ---------------------------------------------------------------------------
BASHRC="$HOME/.bashrc"
MARKER="# agentbox shell setup"
if ! grep -qF "$MARKER" "$BASHRC" 2>/dev/null; then
  cat >> "$BASHRC" <<'RC' || die "could not write $BASHRC"

# agentbox shell setup
shopt -s histappend
PROMPT_COMMAND="history -a${PROMPT_COMMAND:+; $PROMPT_COMMAND}"
# Drop any forwarded host SSH agent: this box authenticates to GitHub with its
# own token, and an agent socket is a key to every host you can ssh to.
unset SSH_AUTH_SOCK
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
# 6. Guardrail health check.
# ---------------------------------------------------------------------------
if [ ! -x /usr/local/share/agentbox/bin/gh ] \
   || [ ! -x /usr/local/share/agentbox/hooks/pre-push ]; then
  die "the guards are missing from the image. Rebuild the container."
fi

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

# The `gh` on PATH must be the shim, not the real thing.
case "$(command -v gh 2>/dev/null || true)" in
  /usr/local/share/agentbox/bin/gh) : ;;
  *)
    warn ""
    warn "  !! agentbox: 'gh' resolves to $(command -v gh 2>/dev/null || echo '<nothing>'),"
    warn "     not the merge guard at /usr/local/share/agentbox/bin/gh."
    warn "     PR merges are unguarded in this shell."
    warn ""
    ;;
esac

# ---------------------------------------------------------------------------
# 7. Summary.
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
      codex login     -> add --device-auth if your browser cannot reach port 1455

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
    github      $(gh api user -q .login 2>/dev/null || echo '?') - $TOKEN_KIND token, reaches ${TOKEN_REPOS:-?} repo(s)
    protected   ${AGENTBOX_PROTECTED_BRANCHES:-<none>}   (push blocked)
    merges      $merges
    python      $("$VENV/bin/python" --version 2>/dev/null || echo 'not built') at $VENV

    agents      cc  = claude --dangerously-skip-permissions
                cx  = codex --dangerously-bypass-approvals-and-sandbox
                log in once: run 'claude' then /login, and 'codex login'
  ---------------------------------------------------------------------------

MSG
fi
