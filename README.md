# agentbox — dev container templates for agents in bypass mode

> **You are on the `python` branch.** Everything below applies, plus
> [Python](#python) — uv and a uv-managed Python 3.13. For the bare
> Claude Code + Codex + git/GitHub box, use `main`.

A minimal `.devcontainer/` you can drop into any repo so **Claude Code** and
**Codex** can run in bypass mode (no per-action approvals) without you watching
them. Both authenticate with your normal subscription — no API key, no billing
surprise.

The container is scoped to **one repository**: it mounts that repo and nothing
else, and its GitHub token is limited to that repo alone. Inside it the agents
can commit, pull, push a branch and open a PR. They cannot reach your other
repos, and they will not push to `main` or merge a PR.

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
| `main`   | Claude Code, Codex, git, `gh`, and the guardrails. Node 24 base (Codex ships as an npm package). |
| `python` | The same, plus [uv](https://docs.astral.sh/uv/) and a uv-managed **Python 3.13**, auto-synced venv, Python VS Code extensions. |

Check out the branch you want, then apply it — see
[Applying it to a repo](#applying-it-to-a-repo).

## What the agents can and cannot do

This is the part worth reading before you type `--dangerously-skip-permissions`.
The guarantees come in two tiers, and only the first tier is enforcement.

### Enforced (an agent cannot get around these)

| Guarantee | How |
|---|---|
| No access to your other repos | Only the repo folder you opened is mounted. No host home, no `~/.ssh`, no host `~/.gitconfig`, no other checkout, no Docker socket. |
| No access to your other repos *on GitHub* | The container's only credential is a **fine-grained token scoped to this one repository**. GitHub enforces that scope; the token is useless against anything else. |
| No host credentials at all | Nothing from your host is mounted. The container has its own Claude login, its own Codex login and its own GitHub token, all in named volumes. |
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

### Not covered — read this bit

- **The container is not secret-free.** It holds its own Claude, Codex and
  GitHub credentials. Anything running as `node`, including code an agent
  executes, can read them.
- **Your working tree is mounted read-write, including untracked and gitignored
  files.** If this repo keeps a `.env`, a `*.pem` or a local database, the agent
  can read and wreck it. Committed work is recoverable; uncommitted work in this
  repo is not.
- **Egress is unrestricted.** Claude and Codex need their APIs, npm needs the
  registry. That means source can leave, and under Docker Desktop the container
  can reach `host.docker.internal` — including a stack running on your host.
  Real network control needs an egress proxy or a VM, not a flag in a JSON file.
- **Supply chain.** `npm install`, and on the `python` branch `uv sync`, run
  package-controlled code with network access. The base image and installers are
  tag-pinned, not digest-pinned. That is a reason the box is disposable, not a
  reason to trust it.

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

**Steps**

1. Copy `.devcontainer/` into your repo
   ([how](#applying-it-to-a-repo)).
2. Create the [GitHub token](#the-github-token) for that repo.
3. Open the repo in VS Code → **Dev Containers: Reopen in Container**.
   First build takes a few minutes.
4. In the container terminal, three one-time logins:

   ```bash
   gh auth login --hostname github.com --git-protocol https
   #   → GitHub.com → HTTPS → "Paste an authentication token"
   bash .devcontainer/setup.sh     # picks up your commit identity from the token

   claude                          # then /login  (browser, subscription)
   codex login                     # opens a browser, subscription
   ```

   All three persist in named volumes and survive rebuilds.
5. Work:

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
(`setup.sh` warns loudly if it finds one.)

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

Then paste it into `gh` inside the container (step 4 above). `setup.sh` runs
`gh auth setup-git`, so plain `git push` uses the same token.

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
`AGENTBOX_GIT_NAME` / `AGENTBOX_GIT_EMAIL` in `devcontainer.json`. Your host
`~/.gitconfig` is deliberately not mounted, so none of this touches your machine.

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

Repository rulesets are available on public repos on every plan; **private**
repos need GitHub Team or Enterprise. If the call returns 403 on a private repo,
that is why, and the `pre-push` guardrail is what you have.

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
name and the four volume names all derive from the folder you open, so applying
it to a second repo gives you a second, independent box with its own logins.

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

**The venv lives at `/home/node/.venv`**, not in the workspace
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
| `pyproject.toml` (+ `uv.lock`) | `uv sync` |
| `requirements.txt` (+ optional `requirements-dev.txt`) | `uv venv` + `uv pip install -r …` |
| neither, yet | an empty venv, so `python` still means the managed one |

Force a re-sync any time with `bash .devcontainer/setup.sh`.

The uv cache is a fifth named volume (`agentbox-<repo>-uvcache`), so a rebuild
does not re-download every wheel.

## Configuration

All of it is `containerEnv` in `.devcontainer/devcontainer.json`:

| Setting | Default | Effect |
|---|---|---|
| `AGENTBOX_PROTECTED_BRANCHES` | `main master` | Branches `pre-push` refuses. Space separated; `""` disables the hook. |
| `AGENTBOX_ALLOW_MERGE` | `0` | `1` lets `gh pr merge` through. Also works per-command: `AGENTBOX_ALLOW_MERGE=1 gh pr merge 12`. |
| `AGENTBOX_GIT_NAME` / `AGENTBOX_GIT_EMAIL` | unset | Pin the commit identity instead of deriving it from the token's account. |
| `GIT_CONFIG_COUNT` / `KEY_0` / `VALUE_0` | sets `core.hooksPath` | Delete these three lines to disable the hook mechanism entirely — needed if the repo uses **husky**, whose hooks are otherwise bypassed. `setup.sh` warns when the guard is not active. |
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
├── Dockerfile          Node 24 + gh + Claude Code + Codex + uv, all user-owned
├── setup.sh            git config, gh identity, agent defaults, venv sync
├── guards/
│   ├── bin/gh          shim that blocks PR merges
│   └── hooks/pre-push  hook that blocks pushes to protected branches
└── .gitattributes      forces LF so a Windows checkout can't break the scripts
```

Both agents are installed **into the user's home** (`~/.local/bin` for Claude,
`~/.npm-global` for Codex) rather than root-owned `/usr/local`, so they can
update themselves in a container with no sudo:

```bash
claude update
npm install -g @openai/codex@latest
uv self update
```

The guards live outside the workspace and are root-owned on purpose: an agent
running as `node` cannot edit them, unlike anything inside the mounted repo.

Five named volumes per repo keep config, memory and history across rebuilds:
`…-claude` (`~/.claude`), `…-codex` (`~/.codex`), `…-gh` (`~/.config/gh`),
`…-history` (shell history), `…-uvcache` (uv's download cache).

## Troubleshooting

**Container creation fails on a UID/permission step.** Some Docker setups
dislike `no-new-privileges` during the dev-containers UID remap. Remove
`"--security-opt=no-new-privileges"` from `runArgs` and rebuild — note this also
re-enables sudo.

**`sudo: command not found` / sudo fails.** Expected. Add the package to the
`Dockerfile` and rebuild.

**Permission denied on `~/.claude` or `~/.codex`.** A stale root-owned volume
from an earlier image. Remove it and rebuild:
`docker volume rm agentbox-<repo>-claude`.

**`setup.sh` says the pre-push guard is not active.** Something set a
repo-local `core.hooksPath` — usually husky. Either drop the `GIT_CONFIG_*`
lines and accept the guardrail loss, or add the ruleset above.

**`codex login` never completes.** It needs port 1455 forwarded back to your
browser. It is in `forwardPorts`; check the VS Code Ports panel. Failing that,
`codex login --api-key …` works but bills the API instead of your subscription.

**`git push` asks for a username and password.** `gh` is not logged in, or
`gh auth setup-git` did not run. Re-run `bash .devcontainer/setup.sh`.

**Push rejected: "refusing to allow a Personal Access Token to create or update
workflow".** The token lacks the Workflows permission. Add it, or keep the agent
out of `.github/workflows/`.

**Everything is slow on Windows.** The repo is on an NTFS path. Move it into
WSL2's own filesystem and reopen from there.
