#!/usr/bin/env bash
# agentbox setup — runs on container create, start and attach.
#
# None of it needs root: the container runs with cap-drop=ALL +
# no-new-privileges, so sudo is unavailable by design.
#
#   setup.sh            full run, prints a summary        (postCreateCommand)
#   setup.sh --quiet    same work, speaks up only when needed (postStartCommand)
#   setup.sh --audit    host-bleed and guard checks only  (postAttachCommand)
#
# Re-run it by hand after logging in to gh, to pick up your commit identity:
#   bash .devcontainer/setup.sh
#
# It FAILS rather than warns when the isolation this box promises is not
# actually in place: a step that must work runs through must(), and a GitHub
# token that reaches more than this repo stops the run entirely (override with
# AGENTBOX_ALLOW_BROAD_TOKEN=1). Advisory checks are allowed to fail quietly.
# A failure here fails the container's lifecycle command, which is the point —
# better a container that will not come up than one that quietly reports
# "agentbox ready" while an agent has your whole account.
set -uo pipefail

MODE=full
case "${1:-}" in
  --quiet) MODE=quiet ;;
  --audit) MODE=audit ;;
esac
QUIET=0
[ "$MODE" = full ] || QUIET=1

say()  { [ "$QUIET" = 1 ] || printf '%s\n' "$*"; }
warn() { printf '%s\n' "$*" >&2; }
die()  { warn ""; warn "  xx agentbox: $*"; warn ""; exit 1; }
must() { "$@" || die "required setup step failed: $*"; }

WORKSPACE="$(pwd)"

# ---------------------------------------------------------------------------
# Checks that run in every mode.
# ---------------------------------------------------------------------------

# Keep the host out.
#
# With its DEFAULT settings the VS Code Dev Containers extension copies your
# host ~/.gitconfig in, installs a credential helper that bridges to your host's
# credential store, copies your Docker registry credentials, and forwards your
# SSH agent when one is running. Every one of those hands the agent reach far
# beyond this repo.
#
# devcontainer.json neutralises the credential bridge declaratively (the
# GIT_CONFIG_* block). The real fix is host-side — README, "Host settings you
# must set". This removes what it can and is loud about the rest, because a
# silent leak is the whole problem.
#
# Returns non-zero only when something dangerous is still in place afterwards.
check_host_bleed() {
  local leaks=0 unfixed=0

  # Nothing in this container uses Docker, so copied registry credentials are
  # pure risk. This file is in the container's own filesystem; deleting it
  # touches nothing on your host.
  if [ -s "$HOME/.docker/config.json" ] \
     && grep -q '"auths"' "$HOME/.docker/config.json" 2>/dev/null; then
    rm -f "$HOME/.docker/config.json"
    leaks=1
    warn ""
    warn "  !! agentbox: deleted host Docker registry credentials that the editor"
    warn "     copied in. Set \"dev.containers.dockerCredentialHelper\": false."
  fi

  # Any credential helper that is not ours points somewhere we do not control —
  # in practice, at your host's credential store, which reaches every repo you
  # have ever pushed to. devcontainer.json's GIT_CONFIG_* block out-ranks it, but
  # that is a mask, not a removal: `env -u GIT_CONFIG_COUNT git …` walks around
  # it, and an agent in bypass mode can do exactly that. So delete it.
  #
  # (The second grep drops entries with an EMPTY value — those are chain resets,
  # which is exactly what we want to see. Note git prints an empty value as the
  # key followed by a trailing space, hence [[:space:]]*$ rather than $.)
  local foreign
  foreign_helpers_now() {
    git config --show-origin --get-regexp '^credential\..*helper$' 2>/dev/null \
      | grep -v 'gh auth git-credential' \
      | grep -vE 'credential\.[^[:space:]]*helper[[:space:]]*$' \
      || true
  }
  foreign="$(foreign_helpers_now)"
  if [ -n "$foreign" ]; then
    leaks=1
    warn ""
    warn "  !! agentbox: a git credential helper other than gh's was configured:"
    printf '%s\n' "$foreign" | sed 's/^/       /' >&2

    # Everything the editor writes by default lands in the container's own
    # ~/.gitconfig, which we own. Drop the generic helper list there; gh's is
    # URL-scoped (credential.https://github.com.helper) and survives.
    git config --global --unset-all credential.helper 2>/dev/null || true
    local key
    for key in $(git config --global --name-only --get-regexp '^credential\..*helper$' 2>/dev/null); do
      case "$(git config --global --get "$key" 2>/dev/null)" in
        *'gh auth git-credential'*|'') : ;;
        *) git config --global --unset-all "$key" 2>/dev/null || true ;;
      esac
    done

    foreign="$(foreign_helpers_now)"
    if [ -n "$foreign" ]; then
      unfixed=1
      warn "     COULD NOT REMOVE these (they live outside the config we own):"
      printf '%s\n' "$foreign" | sed 's/^/       /' >&2
    else
      warn "     Removed from this container's git config (it returns whenever the"
      warn "     editor reattaches)."
    fi
    warn "     Fix it at the source, on the host:"
    warn "     \"dev.containers.gitCredentialHelperConfigLocation\": \"none\"."
  fi

  # The forwarded SSH agent. Clearing SSH_AUTH_SOCK (devcontainer.json's
  # remoteEnv) is only half the job: the editor also creates a real socket in
  # /tmp, and any process can find it by globbing whether or not the variable is
  # set. Delete it. It comes back on the next attach, which is why the only
  # durable fix is to stop the agent on the host — there is no VS Code setting
  # for this, only `forwardWSLServices`, which does not cover the Windows agent.
  local sock socks
  socks="$(ls -1 "${TMPDIR:-/tmp}"/vscode-ssh-auth-*.sock 2>/dev/null || true)"
  if [ -n "$socks" ]; then
    leaks=1
    warn ""
    warn "  !! agentbox: your host's SSH agent is forwarded into this container."
    warn "     An agent socket is a key to every host you can ssh to, usable by"
    warn "     anything running in here."
    for sock in $socks; do
      if rm -f "$sock" 2>/dev/null && [ ! -e "$sock" ]; then
        warn "     Removed $sock (it returns on the next attach)."
      else
        unfixed=1
        warn "     COULD NOT REMOVE $sock"
      fi
    done
    warn "     Fix it at the source: stop the agent on the host"
    warn "     (Windows: Stop-Service ssh-agent; Set-Service ssh-agent -StartupType Disabled)"
    warn "     or drive the container with the devcontainer CLI, which forwards nothing."
  elif [ -n "${SSH_AUTH_SOCK:-}" ]; then
    leaks=1
    warn ""
    warn "  !! agentbox: SSH_AUTH_SOCK is set ($SSH_AUTH_SOCK) but no forwarded"
    warn "     socket was found. Check what set it."
  fi

  [ "$leaks" = 1 ] && warn ""
  return "$unfixed"
}

# The guards must be present, root-owned in the image, and actually reachable.
check_guards() {
  if [ ! -x /usr/local/share/agentbox/bin/gh ] \
     || [ ! -x /usr/local/share/agentbox/hooks/pre-push ]; then
    die "the guards are missing from the image. Rebuild the container."
  fi

  local hooks
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    hooks="$(git rev-parse --git-path hooks 2>/dev/null || true)"
  else
    # Not a git repo (yet) — nothing to guard, and no reason to alarm anyone.
    hooks=/usr/local/share/agentbox/hooks
  fi
  case "$hooks" in
    /usr/local/share/agentbox/hooks*) : ;;
    *)
      warn ""
      warn "  !! agentbox: the pre-push guard is NOT active for this repo."
      warn "     git resolves hooks to: ${hooks:-<unknown>}"
      warn "     Something (usually a repo-local core.hooksPath, e.g. husky) is"
      warn "     overriding it. Pushes to main are unguarded until that is fixed."
      warn ""
      ;;
  esac

  # Codex's program must stay on the image, not in its persistent volume. An
  # update run without CODEX_HOME pointed at the image copy moves ~330 MB into
  # the per-repo volume and repoints the binary there, which quietly undoes the
  # install layout and makes CODEX_VERSION stop meaning anything.
  local codex_link
  codex_link="$(readlink "$HOME/.local/bin/codex" 2>/dev/null || true)"
  case "$codex_link" in
    "${CODEX_HOME:-$HOME/.codex}"/*)
      warn ""
      warn "  !! agentbox: codex now runs out of its persistent volume:"
      warn "       $codex_link"
      warn "     Something re-ran the installer without CODEX_HOME pointed at the"
      warn "     image copy. Put it back with:"
      warn "       curl -fsSL https://chatgpt.com/codex/install.sh -o /tmp/i.sh &&"
      warn "       CODEX_HOME=\"\$CODEX_STANDALONE_HOME\" sh /tmp/i.sh"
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
}

# --audit runs at attach time, which is the only moment the editor's SSH agent
# proxy actually exists — postCreate and postStart both run before it.
if [ "$MODE" = audit ]; then
  check_host_bleed || die "a forwarded SSH agent is still reachable in this container."
  check_guards
  exit 0
fi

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
# ---------------------------------------------------------------------------
check_host_bleed || true   # at create/start time the proxy socket does not
                           # exist yet; --audit is what catches it

# ---------------------------------------------------------------------------
# 3. GitHub: identity and credentials, from the token in `gh`.
#
#    The token's scope is the boundary this whole container rests on, so a token
#    that reaches more than this repo is treated as a failure, not a warning.
# ---------------------------------------------------------------------------
GH_READY=0
TOKEN_KIND="none"
TOKEN_REPOS=""
TOKEN_SCOPE=""
ORIGIN_REPO=""
ORIGIN_PUSH=""
EXTRA_REPOS=0
TOKEN_BROAD=0
TOKEN_NOPUSH=0
BROAD_REASON=""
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
  # was limited to one — hence the reach check below.
  case "$(gh auth token 2>/dev/null || true)" in
    github_pat_*) TOKEN_KIND="fine-grained" ;;
    "")           TOKEN_KIND="unknown" ;;
    gho_*)        TOKEN_KIND="oauth"
                  TOKEN_BROAD=1
                  BROAD_REASON="it is an OAuth token from a browser login, which carries your whole account's access" ;;
    *)            TOKEN_KIND="classic"
                  TOKEN_BROAD=1
                  BROAD_REASON="it is a classic token, which reaches every repo on your account" ;;
  esac

  # What the token reaches that MATTERS: repositories it can WRITE to, and
  # PRIVATE repositories it can read. Being fine-grained says nothing about how
  # many repos you selected, and a token granted three looks exactly like a
  # token granted one — so ask GitHub.
  #
  # Public read is deliberately NOT counted. A fine-grained token "always
  # include[s] read-only access to all public repositories on GitHub" (GitHub's
  # own words), so a plain repository count rejects a perfectly-scoped token on
  # any account that owns a public repo. That access is also the one thing this
  # box explicitly accepts: egress is open, so every public repo is reachable
  # regardless of the token.
  #
  # Failing to answer is a stop. `gh auth status` already reached GitHub a few
  # lines up, so a failure here does not mean "you are offline" — being offline
  # leaves GH_READY=0 and the box comes up unauthenticated, which is safe. It
  # means a working token whose scope is unknown, and unknown scope is not
  # something to point an unattended agent at.
  # --paginate because the cap is 100 per page: without it, a broad token whose
  # extra repositories happen to sort onto page two would sail through.
  if repos_json="$(gh api --paginate 'user/repos?per_page=100' 2>/dev/null)"; then
    # A jq failure here means the answer is unparseable, not that the token is
    # narrow — pipefail makes the assignment fail so it lands in the same
    # "unverifiable" branch rather than looking like an empty result.
    if TOKEN_SCOPE="$(printf '%s' "$repos_json" \
        | jq -r '.[] | select(.private == true or .permissions.push == true) | .full_name' \
        | sort -u)"; then
      TOKEN_REPOS="$(printf '%s\n' "$TOKEN_SCOPE" | grep -c . || true)"

      origin_url="$(git -C "$WORKSPACE" remote get-url origin 2>/dev/null || true)"
      ORIGIN_REPO="$(printf '%s' "$origin_url" \
        | sed -E 's#^(https?://[^/]+/|git@[^:]+:|ssh://[^/]+/)##; s#\.git$##')"

      # (a) Isolation: nothing sensitive beyond the repo we are working on.
      if [ -n "$ORIGIN_REPO" ]; then
        EXTRA_REPOS="$(printf '%s\n' "$TOKEN_SCOPE" | grep -vxF "$ORIGIN_REPO" | grep -c . || true)"
      else
        # No GitHub origin to compare against; one sensitive repo is still fine.
        EXTRA_REPOS="$(( TOKEN_REPOS > 1 ? TOKEN_REPOS - 1 : 0 ))"
      fi
      if [ "$EXTRA_REPOS" -gt 0 ] 2>/dev/null; then
        TOKEN_BROAD=1
        BROAD_REASON="${BROAD_REASON:-it can write to, or privately read, $TOKEN_REPOS repositories${ORIGIN_REPO:+ rather than just $ORIGIN_REPO}}"
      fi

      # (b) Capability: it must actually be able to PUSH here. Membership of the
      #     set above does not imply that — a private repo lands in it on read
      #     access alone, so a read-only token for a private target would
      #     otherwise look perfect right up until the first push fails.
      if [ -n "$ORIGIN_REPO" ]; then
        ORIGIN_PUSH="$(printf '%s' "$repos_json" \
          | jq -r --arg o "$ORIGIN_REPO" '.[] | select(.full_name == $o) | .permissions.push' \
          | grep -m1 . || true)"
        [ "$ORIGIN_PUSH" = "true" ] || TOKEN_NOPUSH=1
      fi
    else
      TOKEN_BROAD=1
      BROAD_REASON="${BROAD_REASON:-its scope could not be verified — the answer GitHub returned about which repositories it reaches could not be parsed}"
    fi
  else
    TOKEN_BROAD=1
    BROAD_REASON="${BROAD_REASON:-its scope could not be verified — asking GitHub which repositories it reaches failed, even though the token itself authenticated}"
  fi

  if [ "$TOKEN_BROAD" = 1 ]; then
    if [ "${AGENTBOX_ALLOW_BROAD_TOKEN:-0}" = "1" ]; then
      warn ""
      warn "  !! agentbox: continuing with a broad token because"
      warn "     AGENTBOX_ALLOW_BROAD_TOKEN=1 ($TOKEN_KIND, writes to ${TOKEN_REPOS:-?} repos)."
      warn "     This container is NOT limited to this repository."
      warn ""
    else
      warn ""
      warn "  !! agentbox: the GitHub token in this container is too broad —"
      warn "     $BROAD_REASON."
      warn ""
      warn "     Repository scope is the boundary everything else here rests on,"
      warn "     so this is a hard stop rather than a warning. Replace it with a"
      warn "     fine-grained token limited to this repo alone:"
      warn "       https://github.com/settings/personal-access-tokens/new"
      warn "       Repository access: Only select repositories -> this repo"
      warn "       Permissions: Contents RW, Pull requests RW, Metadata RO"
      warn "     then:  gh auth login --hostname github.com --git-protocol https"
      warn ""
      warn "     Deliberate? Set \"AGENTBOX_ALLOW_BROAD_TOKEN\": \"1\" in"
      warn "     devcontainer.json's containerEnv."
      die "refusing to run an agent in bypass mode against a token this wide."
    fi
  fi

  # The other half of the same question: too WIDE is a security problem, too
  # NARROW is a broken box. A token that cannot push to this repo lets the
  # agent work for an hour and then fail at `git push`, so say it now.
  if [ "$TOKEN_NOPUSH" = 1 ]; then
    if [ "${AGENTBOX_ALLOW_NO_PUSH:-0}" = "1" ]; then
      warn ""
      warn "  !! agentbox: this token cannot push to $ORIGIN_REPO. Continuing"
      warn "     because AGENTBOX_ALLOW_NO_PUSH=1 — pushing and opening PRs will"
      warn "     not work."
      warn ""
    else
      warn ""
      warn "  !! agentbox: this token cannot push to $ORIGIN_REPO."
      warn ""
      warn "     It authenticates, and it is not too broad — it simply lacks write"
      warn "     access to the one repo this box exists to work on, so committing"
      warn "     would work and pushing a branch would not. Re-issue it with:"
      warn "       Repository access: Only select repositories -> $ORIGIN_REPO"
      warn "       Permissions: Contents: Read and write"
      warn "                    Pull requests: Read and write"
      warn ""
      warn "     Read-only on purpose? Set \"AGENTBOX_ALLOW_NO_PUSH\": \"1\" in"
      warn "     devcontainer.json's containerEnv."
      die "the token cannot push to this repository."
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
# One stamp per agent, each inside that agent's own volume. A single shared
# stamp would mean that recreating just one volume left its agent unseeded,
# because the other volume still carried the "already done" marker.
CLAUDE_STAMP="$CLAUDE_DIR/.agentbox-seeded"
CODEX_STAMP="$CODEX_DIR/.agentbox-seeded"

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

if [ ! -e "$CLAUDE_STAMP" ]; then
  seed_claude || die "could not seed $CLAUDE_DIR/settings.json"
  : > "$CLAUDE_STAMP" || die "could not write $CLAUDE_STAMP"
  say "[agentbox] Put Claude Code in bypass mode (one time; edit"
  say "[agentbox] $CLAUDE_DIR/settings.json freely from here)."
fi

if [ ! -e "$CODEX_STAMP" ]; then
  if [ ! -s "$CODEX_DIR/config.toml" ]; then
    cat > "$CODEX_DIR/config.toml" <<'TOML' || die "could not seed $CODEX_DIR/config.toml"
# agentbox defaults. Codex runs unsandboxed here because the container is the
# sandbox: only this repo is mounted, and the GitHub token cannot reach others.
approval_policy = "never"
sandbox_mode = "danger-full-access"
TOML
  fi
  : > "$CODEX_STAMP" || die "could not write $CODEX_STAMP"
  say "[agentbox] Put Codex in bypass mode (one time; edit"
  say "[agentbox] $CODEX_DIR/config.toml freely from here)."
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
  elif [ -f "$DEPS_STAMP" ]; then
    # There WERE manifests (we have a stamp from a previous sync) and now there
    # are none — they were deleted. Keeping the old packages would leave a venv
    # matching a file that no longer exists, which is the same drift as above.
    say "[agentbox] No dependency manifest any more — resetting the venv..."
    rm -rf "$VENV"
    uv venv "$VENV" >/dev/null || return 1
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
check_guards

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

  A token that reaches more than this repo is refused; see the README.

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
    github      $(gh api user -q .login 2>/dev/null || echo '?') - $TOKEN_KIND token
    scope       push to ${ORIGIN_REPO:-<no origin>}: $([ "$ORIGIN_PUSH" = true ] && echo yes || echo NO); other repos it can write or privately read: $EXTRA_REPOS
    protected   ${AGENTBOX_PROTECTED_BRANCHES:-<none>}   (push blocked)
    merges      $merges
    python      $("$VENV/bin/python" --version 2>/dev/null || echo 'not built') at $VENV

    agents      cc  = claude --dangerously-skip-permissions
                cx  = codex --dangerously-bypass-approvals-and-sandbox
                log in once: run 'claude' then /login, and 'codex login'
  ---------------------------------------------------------------------------

MSG
fi
