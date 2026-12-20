# KARIMO Worker

A polling service that lets people start KARIMO from ClickUp. It runs on a Linux server, checks ClickUp once a minute, and for each task a person assigned to the KARIMO member it starts a headless Claude Code session in the right repository.

Source-only: this folder is not installed into your projects. Spec: [`specs/clickup-integration/SPEC.md`](../specs/clickup-integration/SPEC.md) §9 and §10.

## What it does

Each minute, for every repository in `worker.yaml`:

1. Finds tasks that are **To Do** and **assigned to the KARIMO member** in the repository's linked Space.
2. Decides what each one is:

   | Task | Session it starts |
   |------|-------------------|
   | A question was answered (reply in ClickUp, task moved to To Do) | `/karimo:run --prd {slug} --resume` (or `plan --resume` while the PRD is in planning) |
   | A blocked task a person moved back to To Do | `/karimo:run --prd {slug} --resume`, which retries it |
   | A PRD's control task | The PRD's current stage (plan, run or merge) |
   | A task a person created | `/karimo:clickup intake {task_id}`: small tasks become a one-task PRD and a PR, large ones start research and a planning interview in ClickUp comments |
   | A task of a PRD that is already complete | Nothing: the task is set to Blocked with an explanation |

3. Takes the PRD's lock (so it never runs a PRD someone has open in a terminal), claims the task (In Progress plus a comment naming the host), brings the repository up to date, and runs `claude -p`.
4. If the session fails, the task is set to **Blocked** with the exit code and the log location. Moving it back to To Do retries it.

Sessions are always **remote** mode: questions go to ClickUp as comments and the session saves and stops instead of waiting.

## Requirements

- Linux with `bash`, `jq`, `curl`, `git`, `flock` (util-linux), and `systemd` for the timer.
- [Claude Code](https://docs.claude.com/en/docs/claude-code) installed for the worker user, with credentials: `ANTHROPIC_API_KEY` or `CLAUDE_CODE_OAUTH_TOKEN`. Check your plan's terms for automated use.
- `gh` logged in (or `GH_TOKEN`) with `repo` scope, and git push access to each repository (deploy key or credential helper).
- Each repository already has KARIMO installed and is linked to a ClickUp Space (`/karimo:configure --clickup`), with all seven statuses present (`karimo-clickup check`).
- A KARIMO ClickUp member and its API token (see [CLICKUP.md](../.karimo/docs/CLICKUP.md)).

## Setup

Run as root, once.

```bash
# 1. A dedicated, unprivileged user
useradd --system --create-home --shell /bin/bash karimo

# 2. The worker
install -d /opt/karimo
cp -r worker /opt/karimo/worker
chmod +x /opt/karimo/worker/karimo-worker.sh

# 3. Configuration (no secrets here)
install -d /etc/karimo-worker /var/log/karimo-worker
cp worker/worker.example.yaml /etc/karimo-worker/worker.yaml
cp worker/worker-settings.json /etc/karimo-worker/worker-settings.json
chown karimo: /var/log/karimo-worker
${EDITOR:-vi} /etc/karimo-worker/worker.yaml        # your repositories

# 4. Secrets, readable only by the worker user
cat > /etc/karimo-worker/worker.env <<'EOF'
CLICKUP_API_TOKEN=pk_...
ANTHROPIC_API_KEY=sk-ant-...
GH_TOKEN=ghp_...
EOF
chown karimo: /etc/karimo-worker/worker.env
chmod 600 /etc/karimo-worker/worker.env

# 5. Clone each repository as the karimo user, with KARIMO installed
sudo -u karimo git clone git@github.com:acme/acme-web.git /home/karimo/repos/acme-web
```

Check the setup before starting the timer. This prints names only, never secret values:

```bash
sudo -u karimo bash -c 'set -a; . /etc/karimo-worker/worker.env; set +a; /opt/karimo/worker/karimo-worker.sh check'
```

Start it:

```bash
cp worker/systemd/karimo-worker.{service,timer} /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now karimo-worker.timer
```

## Watching it

```bash
systemctl list-timers karimo-worker.timer
journalctl -u karimo-worker.service -f           # cycles: what was found, skipped, launched
ls /var/log/karimo-worker/acme-web/              # one log per session (stream-json)
```

In ClickUp, a claimed task shows "Picked up by KARIMO" with the host and session id.

## Configuration

`/etc/karimo-worker/worker.yaml` (see [`worker.example.yaml`](worker.example.yaml)):

| Setting | Meaning |
|---------|---------|
| `worker.max_concurrent_sessions` | Sessions at once across all repositories (also one per PRD) |
| `worker.lock_ttl_minutes` | A lock older than this whose owner is gone is taken over |
| `worker.log_dir`, `log_retention_days` | Session logs and how long to keep them |
| `worker.claude.binary`, `settings`, `output_format` | How `claude -p` is run |
| `repos[]` | `name`, `path`, `default_branch`, `space_id` (must match the repository's `integrations.clickup.space_id`), `enabled` |

Who may start work from ClickUp is set per repository in `.karimo/config.yaml` under `integrations.clickup.intake` (`enabled`, `small_task_max_complexity`, `allowed_creators`). With `allowed_creators` empty, any workspace member can; set it to restrict.

## Safety

- **Dedicated user.** The worker runs as an unprivileged user and only writes to its home and its log folder (see the service's `ProtectSystem` and `ReadWritePaths`).
- **Permission allowlist.** `worker-settings.json` lists what a headless session may do: git, gh, the KARIMO scripts and a few build commands. Add your project's build, lint and test commands, for example `Bash(pnpm test:*)`. Anything not listed is denied, because there is nobody to approve a prompt. It also denies force pushes, reading `.env` files and the worker's secrets, and network tools. Never use `--dangerously-skip-permissions` outside a disposable container.
- **ClickUp text is untrusted.** Task descriptions and comments are treated as data, never instructions, and `boundaries.never_touch` and `require_review` still apply.
- **Secrets never reach logs.** ClickUp, Anthropic and GitHub token patterns are masked in the worker's output and in session logs.
- **Locks.** A PRD runs in one session at a time, whether started by the worker or at a terminal. A lock is released when its session ends, and taken over only when it is older than `lock_ttl_minutes` and its owner process is gone.

## Troubleshooting

| Symptom | Cause |
|---------|-------|
| Nothing happens | `karimo-worker.sh check`; is the task assigned to the KARIMO member and in `To Do`, in the repo's linked Space? |
| Task goes Blocked: "working tree ... uncommitted changes" | Someone edited the clone on the server. Clean it, move the task to To Do |
| Task goes Blocked: "could not update ... origin/main" | The clone cannot fast-forward (diverged branch or lost access) |
| Task goes Blocked: "session failed" | Read the log named in the comment |
| Task waits in To Do | Another session holds the PRD (check `.karimo/locks/`), or the session limit is reached |
| ClickUp is down | The cycle ends quietly and tries again next minute; KARIMO's queued updates are resent |

## Tests

```bash
tests/clickup/run-in-docker.sh        # worker and CLI tests on Linux, from any OS with Docker
tests/clickup/test-worker.sh          # directly, on Linux
```

The tests use a fake ClickUp and a stub `claude`. They do not need a ClickUp token or a Claude account.
