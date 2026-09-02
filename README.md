# agentbox — dev container templates for agents in bypass mode

> **You are on the `python` branch.** Everything below applies, plus
> [Python](#python) — uv and a uv-managed Python 3.13. For the bare
> Claude Code + Codex + git/GitHub box, use `main`.

A minimal `.devcontainer/` you can drop into any repo so **Claude Code** and
**Codex** can run in bypass mode (no per-action approvals) without you watching
them. Both authenticate with your normal subscription — no API key, no billing
surprise.

The container is scoped to **one repository**: it mounts that repo and nothing
else, and its GitHub token is one you scope to that repo alone. Inside it the
agents can commit, pull, push a branch and open a PR. They cannot reach your
other repos, and they will not push to `main` or merge a PR.

Two things carry that weight and neither of them lives in this repo: the **scope
you give the token**, and a **one-time host setup** — six VS Code settings plus
a stopped SSH agent — that keeps your editor from handing the container your own
credentials. Both are below, and the container refuses to report itself ready
when it can tell that either is wrong.

```
this repo                      any repo of yours
├── .devcontainer/  ──copy──▶  └── .devcontainer/    ← the whole template
├── scripts/                                            is just this folder
├── README.md
└── examples/       (local only, never published)
```

## Branches

| Branch   | What you get |
|----------|--------------|
| `main`   | Claude Code, Codex, git, `gh`, and the guardrails. Debian slim base, no language runtime at all. |
| `python` | The same, plus [uv](https://docs.astral.sh/uv/) and a uv-managed **Python 3.13**, auto-synced venv, Python VS Code extensions. |

Check out the branch you want, then apply it — see
[Applying it to a repo](#applying-it-to-a-repo).

## What the agents can and cannot do

This is the part worth reading before you type `--dangerously-skip-permissions`.
The guarantees come in two tiers, and only the first tier is enforcement.

### Enforced (an agent cannot get around these)

| Guarantee | How |
|---|---|
| No access to your other repos *on disk* | Only the repo folder you opened is mounted. No host home, no `~/.ssh`, no other checkout, no Docker socket. Mounts only, though — your editor is a separate channel, see [below](#the-editor-is-a-hole-in-all-of-this). |
| No *authenticated* access to your other repos on GitHub | The container's only credential is a **fine-grained token, scoped when you create it**. GitHub enforces whatever scope you granted. `setup.sh` checks what the token actually reaches and **refuses to finish** if it reaches more than this repo. Egress is open, so *public* repos stay readable — see [Not covered](#not-covered--read-this-bit). |
| Per-repo isolation between agentboxes | Volume names include `${devcontainerId}`, which is unique per repo *path*. Two different repos that happen to share a folder name do not share a token or a history. |
| No root, no host escape surface | `--cap-drop=ALL`, `--security-opt=no-new-privileges`, `--pids-limit`, default seccomp, no privileged Docker. Also means **no sudo** — packages go in the `Dockerfile`. |
| Your uncommitted host work elsewhere | Untouchable; it isn't mounted. |

### Guardrails (they stop accidents, not a determined process)

| Guardrail | How | How it can be defeated |
|---|---|---|
| No push to `main` / `master` | A `pre-push` hook, baked into the image root-owned at `/usr/local/share/agentbox/hooks/`, installed via `core.hooksPath` set through `GIT_CONFIG_KEY_0` so a repo-local `core.hooksPath` cannot displace it. | `git push --no-verify`, or clearing `GIT_CONFIG_COUNT`. |
| No merging PRs | A root-owned `gh` shim at `/usr/local/share/agentbox/bin/gh`, ahead of the real `gh` on `PATH`, that refuses anything containing `merge`. | Calling the REST API directly with `curl` and the token. |

If you want the no-push-to-`main` rule to be *enforced*, add a branch ruleset on
GitHub — see [Make `main` protection real](#make-main-protection-real). That is
the only version of this rule that a process inside the container cannot talk
its way around.

### The editor is a hole in all of this

Mounts are not the only way host credentials get in. **With its default
settings, the VS Code Dev Containers extension hands your host's credentials to
the container**, and no amount of care in `devcontainer.json` changes a host
setting. Verified against extension 0.466.0:

| Setting | Ships as | What it does |
|---|---|---|
| `dev.containers.copyGitConfig` | `true` | copies your host `~/.gitconfig` in |
| `dev.containers.gitCredentialHelperConfigLocation` | `"global"` | installs a helper that bridges to **your host's credential store** — every repo you have ever pushed to |
| `dev.containers.dockerCredentialHelper` | `true` | copies your registry credentials in |
| `dev.containers.forwardWSLServices` | `true` | |
| `dev.containers.mountWaylandSocket` | `true` | (Linux hosts) |

It also forwards your **SSH agent** whenever one is running on the host, and
that one has **no setting at all** — `forwardWSLServices` covers WSL services,
not the Windows agent. The extension creates a real socket in the container
(`/tmp/vscode-ssh-auth-*.sock`, straight from its own source), so emptying
`SSH_AUTH_SOCK` does not help on its own: anything in the container can find the
socket by globbing `/tmp` and use it. An agent socket is a key to every host you
can `ssh` to.

So [Host settings you must set](#host-settings-you-must-set) is a required step,
not a tip. The container does what it can on its own — it resets git's credential
helper chain so the bridge is ignored, empties `SSH_AUTH_SOCK`, **deletes the
forwarded agent socket at attach time and fails loudly if it cannot**, and
deletes copied Docker credentials — but those are backstops for a host you
configured correctly, not a substitute. The socket comes back on every attach;
only stopping the agent (or using the CLI) actually ends it.

### Not covered — read this bit

- **The container is not secret-free.** It holds its own Claude, Codex and
  GitHub credentials. Anything running as `agent`, including code an agent
  executes, can read them.
- **Your working tree is mounted read-write, including untracked and gitignored
  files.** If this repo keeps a `.env`, a `*.pem` or a local database, the agent
  can read and wreck it. Committed work is recoverable; uncommitted work in this
  repo is not.
- **Egress is unrestricted.** Claude and Codex need their APIs, and the package
  index needs reaching. That means source can leave, and under Docker Desktop
  the container can reach `host.docker.internal` — including a stack running on
  your host. Real network control needs an egress proxy or a VM, not a flag in a
  JSON file. It also means the token's scope only limits **authenticated**
  access: any *public* repo on GitHub stays clonable, as it is from any machine
  on the internet. That is a deliberate, accepted position here — the boundary
  this box defends is your private code and your credentials, not the public
  internet.
- **Supply chain, and the agents are rolling-latest.** `uv sync` runs
  package-controlled build code with network access. The base image is
  tag-pinned and the `github-cli` feature is digest-pinned in
  `devcontainer-lock.json`, but the agents are not: the build runs whatever
  Claude and Codex ship that day, so a rebuild in three months installs what is
  current then, not what you have today. Pin both with the `CLAUDE_VERSION` /
  `CODEX_VERSION` build args in `devcontainer.json` for a reproducible rebuild.
  (Both vendor installers do verify their download against a published sha256.)
  A rolling default is the right trade for a box whose whole job is running the
  newest agents — but it is a reason the box is disposable, not a reason to
  trust it.

The design goal is **disposability**: everything an agent can damage from in
here is either recoverable through git or belongs to this one repo.

## Quick start

**Host prerequisites**

- Docker Desktop (Windows/macOS) or Docker Engine (Linux), running.
- VS Code with the **Dev Containers** extension — or the
  [`devcontainer` CLI](https://github.com/devcontainers/cli) if you prefer the
  terminal.

**On Windows:** put the repo on the **Linux side of WSL2**
(`\\wsl$\Ubuntu\home\you\dev\...`) and open it with
`code .` from inside WSL. A bind mount of a Windows path (`C:\...`) works but is
several times slower for anything that touches many files, and file permissions
are faked. This template is line-ending safe either way: `.devcontainer/` ships
its own `.gitattributes` forcing LF, so `core.autocrlf=true` cannot break the
scripts.

### Host settings you must set

Do this **once per machine, before the first container**. These are VS Code
settings, so they live on your host and nothing in `.devcontainer/` can set them
for you. Without them the extension hands the agent your host's git credentials
(see [The editor is a hole in all of this](#the-editor-is-a-hole-in-all-of-this)).

Open `settings.json` (**Preferences: Open User Settings (JSON)**) and add:

```jsonc
"dev.containers.copyGitConfig": false,
"dev.containers.gitCredentialHelperConfigLocation": "none",
"dev.containers.dockerCredentialHelper": false,
"dev.containers.forwardWSLServices": false,
"dev.containers.mountWaylandSocket": false,
"dev.containers.githubCLILoginWithToken": false
```

The last one is already the default; it is here so the whole set can be pasted
and audited as one block. If you use dev containers for other work where the
credential bridge is convenient, set these in the **workspace** settings of the
repos you run agents in instead of user-wide.

**And stop your SSH agent.** There is no setting for agent forwarding — if an
agent is running when you attach, the extension forwards it, full stop. On
Windows:

```powershell
Get-Service ssh-agent          # Stopped + Disabled is what you want
Stop-Service ssh-agent
Set-Service ssh-agent -StartupType Disabled
```

On macOS/Linux, `ssh-agent` is usually running as part of your session; either
accept the risk or drive the container from the terminal instead. The container
deletes the forwarded socket at attach time and refuses quietly-carrying-on if
it cannot, but it can only do that *after* the socket exists.

They cost you nothing here: this container has its own GitHub token, and
`setup.sh` sets your commit identity from it.

The `devcontainer` CLI does none of this bridging, so if you drive the container
from the terminal only, these settings are moot.

**Steps**

1. Copy `.devcontainer/` into your repo
   ([how](#applying-it-to-a-repo)).
2. Apply the [host settings](#host-settings-you-must-set) above, once per machine.
3. Create the [GitHub token](#the-github-token) for that repo.
4. Open the repo in VS Code → **Dev Containers: Reopen in Container**.
   First build takes a few minutes.
5. In the container terminal, three one-time logins:

   ```bash
   gh auth login --hostname github.com --git-protocol https
   #   → GitHub.com → HTTPS → "Paste an authentication token"
   bash .devcontainer/setup.sh     # picks up your commit identity from the token

   claude                          # then /login  (browser, subscription)
   codex login                     # browser, subscription; --device-auth if port 1455
                                   # cannot reach your browser
   ```

   All three persist in named volumes and survive rebuilds.
6. Work:

   ```bash
   cc          # claude --dangerously-skip-permissions
   cx          # codex --dangerously-bypass-approvals-and-sandbox
   ```

   Both agents are also configured for bypass mode by default in
   `~/.claude/settings.json` and `~/.codex/config.toml`, so plain `claude` and
   `codex` behave the same; the aliases just make it explicit.

Without VS Code:

```bash
npm install -g @devcontainers/cli
devcontainer up --workspace-folder .
devcontainer exec --workspace-folder . bash
```

## The GitHub token

This is the load-bearing part of the whole setup: it is what "cannot access my
other repos" actually rests on. Use a **fine-grained** token, never a classic
one — a classic token with the `repo` scope reaches every repository you own.
(`setup.sh` refuses to finish if it finds one.)

Create it at
**<https://github.com/settings/personal-access-tokens/new>**:

| Field | Value |
|---|---|
| Resource owner | your account (or the org that owns the repo) |
| Repository access | **Only select repositories** → just this repo |
| Contents | **Read and write** — clone, pull, push branches |
| Pull requests | **Read and write** — `gh pr create` |
| Metadata | Read-only (mandatory, added automatically) |
| Workflows | Read and write — **only** if the agent should be able to change `.github/workflows/**`; GitHub rejects those pushes otherwise |
| Expiration | 30–90 days. Re-run `gh auth login` when it lapses. |

Then paste it into `gh` inside the container (step 5 above). `setup.sh` runs
`gh auth setup-git`, so plain `git push` uses the same token.

**A token wider than this repo is a hard stop.** `setup.sh` checks the token's
kind and asks GitHub how many repositories it can actually reach; a classic
token, an OAuth token from `gh auth login --web`, or a fine-grained token with
several repos selected makes the run exit non-zero, which fails the container's
lifecycle command. That is deliberate: this scope is the boundary the whole box
rests on, and a warning scrolled past in a terminal is not a boundary. If a
wider token is genuinely what you want, set
`"AGENTBOX_ALLOW_BROAD_TOKEN": "1"` in `containerEnv` and it downgrades to a
warning.

**Too NARROW is a stop too.** A token that authenticates but cannot push to
this repo would let an agent work for an hour and fail at `git push`, so that
fails the same way. Note that read access is not write access: a private repo
you can only read still looks "in scope", which is why the push permission is
checked separately. Read-only on purpose? `"AGENTBOX_ALLOW_NO_PUSH": "1"`.

**Unverifiable scope is also a stop.** If the token authenticates but GitHub
will not say which repositories it reaches, the run fails the same way. Being
*offline* is a different case and is not punished: `gh auth status` fails first,
so the box comes up unauthenticated, which is safe. What fails is a working
token whose scope cannot be established — and that is exactly the state you do
not want an unattended agent running in.

Note that "Pull requests: write" is also what lets a token merge, and "Contents:
write" is what lets it push — GitHub has no permission that separates *push a
branch* from *push to main*, or *open a PR* from *merge a PR*. That is why those
two rules live in the guardrail tier, and why the ruleset below exists.

### Commit identity

`setup.sh` reads the token's account and sets, in the container only:

```
user.name   = <your github login>          # e.g. 1kyc
user.email  = <id>+<login>@users.noreply.github.com
```

so commits are attributed to you on GitHub. To pin something else, uncomment
`AGENTBOX_GIT_NAME` / `AGENTBOX_GIT_EMAIL` in `devcontainer.json`. This is written
to the container's own global config, never to your host or to the repo's
`.git/config`, so none of it follows you out of the box.

### Make `main` protection real

Optional, and the only way to make "cannot push to main" enforcement rather than
a guardrail. Run this **on your host**, with your full account:

```bash
gh api --method POST repos/OWNER/REPO/rulesets --input - <<'JSON'
{
  "name": "protect main",
  "target": "branch",
  "enforcement": "active",
  "conditions": { "ref_name": { "include": ["~DEFAULT_BRANCH"], "exclude": [] } },
  "rules": [
    { "type": "pull_request",
      "parameters": {
        "required_approving_review_count": 0,
        "dismiss_stale_reviews_on_push": false,
        "require_code_owner_review": false,
        "require_last_push_approval": false,
        "required_review_thread_resolution": false
      } },
    { "type": "deletion" },
    { "type": "non_fast_forward" }
  ]
}
JSON
```

With no bypass actors this applies to **you** as well: everything reaches `main`
through a PR. Merging the PR is still allowed — the container's token acts as
you, so no GitHub-side rule can distinguish "you merging" from "your agent
merging". Requiring an approving review would block both, since you cannot
approve your own PR.

Rulesets are free on public repos. On a **private** repo they depend on your
plan, and GitHub's own docs are vague about exactly which tiers qualify — so
just run the command. A 403 means your plan does not include it, and the
`pre-push` guardrail is what you have.

## Daily use

The agent works on a branch and hands you a PR:

```bash
git switch -c fix-the-thing
# ... agent edits, commits ...
git push -u origin fix-the-thing
gh pr create --base main --fill
```

`git push origin main` is refused by the hook. `gh pr merge` is refused by the
shim — merge from the GitHub UI, or from your host, or deliberately override:

```bash
AGENTBOX_ALLOW_MERGE=1 gh pr merge 12 --squash
```

Because the repo is bind-mounted, commits made in the container are already in
your host checkout — no fetching between the two.

## Applying it to a repo

The template is exactly `.devcontainer/`. Nothing else in this repository is
meant to be copied.

```bash
# from this repo, on the branch you want (main or python)
scripts/apply-to-repo.sh ~/dev/my-project
```

```powershell
# Windows host
.\scripts\apply-to-repo.ps1 C:\Users\me\dev\my-project
```

Both refuse to overwrite an existing `.devcontainer/` unless you pass
`--force` / `-Force` (which keeps a timestamped backup). The bash version
preserves the executable bits; the PowerShell version restores them in the
target's git index, since Windows loses them.

Or without this repo checked out at all:

```bash
git clone --depth 1 --branch main \
  https://github.com/1kyc/dev-container-templates /tmp/agentbox
cp -a /tmp/agentbox/.devcontainer ~/dev/my-project/
```

Nothing in `.devcontainer/` names a repo, a path or a machine: the container
name and the volume names derive from the folder you open and from
`${devcontainerId}`, so applying it to a second repo gives you a second,
independent box with its own logins — even if both folders are called `api`.

## Python

Only on this branch. Everything is [uv](https://docs.astral.sh/uv/): the
interpreter, the venv and the dependencies. Nothing uses Debian's system Python,
and nothing needs root — `uv self update` and `uv python install` both work in
this sudo-less container.

**The version** is a build arg, so you set it per repo without editing the
`Dockerfile`:

```jsonc
// .devcontainer/devcontainer.json
"build": {
  "dockerfile": "Dockerfile",
  "args": { "PYTHON_VERSION": "3.13" }
}
```

Change it and rebuild the container. uv fetches a standalone build of that
version; you are never held back by what the base image happens to ship.

**The venv lives at `/home/agent/.venv`**, not in the workspace
(`UV_PROJECT_ENVIRONMENT`). That is deliberate: a `.venv` inside the repo would
collide with one your host already built for the same folder, and it would be
slow across a Windows bind mount. `uv run`, `uv sync`, the VS Code interpreter
setting and every interactive terminal all point at it, so you rarely notice
where it is.

**Dependencies sync automatically** on create and on every container start, but
only when something actually changed — `setup.sh` fingerprints the dependency
files, so a normal start is instant. It handles:

| Your repo has | What runs |
|---|---|
| `pyproject.toml` (+ `uv.lock`) | `uv sync` — an exact sync, so dropped packages go away |
| `requirements.txt` (+ optional `requirements-dev.txt`) | the venv is **rebuilt** from scratch, then `uv pip install -r …` |
| neither, yet | an empty venv, so `python` still means the managed one |

The rebuild on the `requirements.txt` path is deliberate: `uv pip install -r`
only adds and upgrades, so a package you *delete* from the file would linger and
the environment would quietly stop matching the file it claims to match. The
venv is disposable and the cache volume means nothing is re-downloaded, so
rebuilding is the cheaper mistake.

Force a re-sync any time with `bash .devcontainer/setup.sh`.

The uv cache is a fifth named volume (`agentbox-<repo>-uvcache`), so a rebuild
does not re-download every wheel.

## Configuration

All of it is `containerEnv` in `.devcontainer/devcontainer.json`:

| Setting | Default | Effect |
|---|---|---|
| `AGENTBOX_PROTECTED_BRANCHES` | `main master` | Branches `pre-push` refuses. Space separated; `""` disables the hook. |
| `AGENTBOX_ALLOW_MERGE` | `0` | `1` lets `gh pr merge` through. Also works per-command: `AGENTBOX_ALLOW_MERGE=1 gh pr merge 12`. |
| `AGENTBOX_ALLOW_NO_PUSH` | unset (`0`) | `1` allows a token that cannot push to this repo. Without it, a read-only token fails the lifecycle command rather than failing later at `git push`. |
| `AGENTBOX_ALLOW_BROAD_TOKEN` | unset (`0`) | `1` downgrades the broad-token hard stop to a warning. Without it, a classic/OAuth token, a fine-grained one reaching several repos, or one whose scope GitHub will not confirm, fails the lifecycle command. |
| `AGENTBOX_GIT_NAME` / `AGENTBOX_GIT_EMAIL` | unset | Pin the commit identity instead of deriving it from the token's account. |
| `GIT_CONFIG_COUNT` / `KEY_n` / `VALUE_n` | `core.hooksPath` + a credential-helper reset | Git reads these *after* every config file, so they beat the system config, a host `~/.gitconfig` your editor copied in, and the repo's own `.git/config`. Index 0 is the push guard; 1 and 2 reset the credential chain and leave only gh's repo-scoped token. **Do not delete the block** — if the repo uses **husky**, point `VALUE_0` at its hooks dir instead (you lose the push guard; `setup.sh` warns when it is not active). |
| `CLAUDE_CONFIG_DIR`, `CODEX_HOME` | volume paths | Keep every agent file inside the persistent volumes. Don't change without changing the mounts. |

Other knobs:

- **Shared logins across repos** — replace `${localWorkspaceFolderBasename}` in
  the `mounts` volume names with a fixed word. One login for every box; the
  trade-off is that each box then sees every project's agent history.
- **Resource caps** — add `"--memory=8g"`, `"--cpus=4"` to `runArgs`.
- **OS packages** — add them to the `apt-get install` line in the `Dockerfile`
  and rebuild. There is no sudo at runtime, by design.
- **Extra VS Code extensions** — `customizations.vscode.extensions`.

## What's in the box

```
.devcontainer/
├── devcontainer.json   mounts, volumes, hardening, env, lifecycle
├── Dockerfile          debian-slim + gh + Claude Code + Codex + uv, all user-owned
├── setup.sh            git config, gh identity, venv sync, host-bleed audit
├── guards/
│   ├── bin/gh          shim that blocks PR merges
│   └── hooks/pre-push  hook that blocks pushes to protected branches
├── devcontainer-lock.json  digest-pins the github-cli feature
└── .gitattributes      forces LF so a Windows checkout can't break the scripts
```

Both agents come from **their vendor's own installer** — `claude.ai/install.sh`
and `chatgpt.com/codex/install.sh`, each verifying its download against a
published sha256 — and both land in `~/.local/bin` rather than root-owned
`/usr/local`, so they can update themselves in a container with no sudo:

```bash
claude update
# Codex: CODEX_HOME must point at the image copy, NOT the ~/.codex volume —
# the installer puts ~330 MB wherever CODEX_HOME says. The variable is already
# set in the container.
curl -fsSL https://chatgpt.com/codex/install.sh -o /tmp/i.sh
CODEX_HOME="$CODEX_STANDALONE_HOME" sh /tmp/i.sh
uv self update
```

That is also why the only language runtime in this image is the Python you
asked for. Codex is a static Rust binary; installing it from npm instead would
mean carrying a ~1.5 GB Node image whose only job is to launch it through a
shim. If you want Node in the box, add it as a devcontainer feature — don't
take it as a side effect of an install method.

The guards live outside the workspace and are root-owned on purpose: an agent
running as `agent` cannot edit them, unlike anything inside the mounted repo.

Five named volumes per repo keep config, memory and history across rebuilds:
`…-claude` (`~/.claude`), `…-codex` (`~/.codex`), `…-gh` (`~/.config/gh`),
`…-history` (shell history), `…-uvcache` (uv's download cache). Their names are
`agentbox-<folder>-<devcontainerId>-<what>`: the folder name alone would let two
different repos with the same basename share one GitHub token, so the id — which
is unique per repo path and stable across rebuilds — is what actually keeps them
apart. `docker volume ls | grep agentbox` finds them.

## Troubleshooting

**Container creation fails on a UID/permission step.** Some Docker setups
dislike `no-new-privileges` during the dev-containers UID remap. Remove
`"--security-opt=no-new-privileges"` from `runArgs` and rebuild — note this also
re-enables sudo.

**`sudo: command not found` / sudo fails.** Expected. Add the package to the
`Dockerfile` and rebuild.

**Permission denied on `~/.claude` or `~/.codex`.** A stale root-owned volume
from an earlier image. Remove it and rebuild:
`docker volume rm agentbox-<repo>-<devcontainerId>-claude` — find the real name with
`docker volume ls | grep agentbox`.

**`setup.sh` says the pre-push guard is not active.** Something set a
repo-local `core.hooksPath` — usually husky. Point `GIT_CONFIG_VALUE_0` at that
hooks dir and accept the guardrail loss, or add the ruleset above. Do not delete
the `GIT_CONFIG_*` block: indices 1 and 2 are what keep host credentials out.

**`codex login` never completes.** It redirects to a local server on port 1455.
That port is in `forwardPorts`; check the VS Code Ports panel. If your browser
still cannot reach it, `codex login --device-auth` completes the same
subscription login without the callback. (`printenv OPENAI_API_KEY | codex login
--with-api-key` also works, but bills the API instead of your subscription.)

**`git push` asks for a username and password.** `gh` is not logged in, or
`gh auth setup-git` did not run. Re-run `bash .devcontainer/setup.sh`.

**Push rejected: "refusing to allow a Personal Access Token to create or update
workflow".** The token lacks the Workflows permission. Add it, or keep the agent
out of `.github/workflows/`.

**Everything is slow on Windows.** The repo is on an NTFS path. Move it into
WSL2's own filesystem and reopen from there.
