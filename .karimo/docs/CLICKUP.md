# ClickUp Integration

Track KARIMO work in ClickUp. Each repository links to one Space, each PRD becomes a Folder, and each task and its status are kept up to date as KARIMO runs.

**Status:** outbound sync (KARIMO → ClickUp), questions answered in ClickUp or the terminal, and starting KARIMO from ClickUp through the polling worker. See [the spec](../../specs/clickup-integration/SPEC.md).

---

## Setup

1. **Create a KARIMO member.** Invite a dedicated user to your ClickUp workspace. This uses one seat. KARIMO's comments and status changes appear under this user.
2. **Create its API token.** Signed in as that user, go to ClickUp → Settings → Apps → API Token.
3. **Give KARIMO the token.** Export `CLICKUP_API_TOKEN`, or create `~/.karimo/clickup.env` containing `CLICKUP_API_TOKEN=pk_...`. Never commit it.
4. **Run `/karimo:configure --clickup`.** Choose an existing Space, create one, or opt out.
5. **Link the repository in ClickUp.** In ClickUp's GitHub integration settings, link the repository to **the same Space**. PRs only appear on tasks when both share a Space.

KARIMO needs `curl` and `jq`.

---

## What You See in ClickUp

```
Space: your-repo
└── Folder: User Profiles (user-profiles)
    └── List: Tasks
        ├── 📋 PRD: User Profiles     PRD summary and overall status
        ├── [1a] Create profile page
        └── [2a] Add settings
```

| Status | Meaning |
|--------|---------|
| In Draft | A person is still writing this. KARIMO ignores it. |
| To Do | Ready to be worked on |
| In Progress | KARIMO is working on it |
| Awaiting Response | KARIMO needs a person |
| In Review | A PR is open |
| Blocked | Failed or waiting on a failed dependency |
| Complete | The PR is merged |

Do not rename the `[1a]` prefix on a task. If someone moves a task to Complete before its PR merges, KARIMO restores the real status and leaves a comment.

---

## Questions and Interaction Modes

When KARIMO needs a decision, it asks. With ClickUp linked, the question is posted on the task (or the PRD task for PRD-wide questions) as a comment that mentions the PRD owner, and the task moves to **Awaiting Response**. The question and its answer are also saved in `.karimo/prds/{slug}/clarifications.json`.

| Mode | You are | Questions are asked | Answered in |
|------|---------|---------------------|-------------|
| `companion` | At the terminal | In the terminal, and mirrored to ClickUp | The terminal |
| `remote` | Away | In ClickUp and in the terminal | Whichever you answer first |
| `direct` | At the terminal, ClickUp off for this session | In the terminal only | The terminal |

Pick one with `--mode` on `/karimo:research`, `plan`, `run` or `merge`, or with `/karimo:clickup mode remote`. KARIMO remembers the last mode (in `.karimo/local-state.json`, which is not committed) and prints it at the start of each session. Headless sessions are always `remote`. If the integration is off, the mode is always `direct`.

**Answering in ClickUp:** reply in the comment thread, then move the task to **To Do**. KARIMO picks up the reply, moves the task to In Progress and carries on. A reply to a bare number picks that option.

**If you do not answer:** a remote session waits 10 minutes, then saves its state and stops. Other tasks that do not depend on the answer keep running first. Reply and move the task to To Do, then run `/karimo:run --prd {slug} --resume` to continue. `/karimo:clickup answers {slug}` shows what is still open.

**First answer wins.** If you answer in the terminal while a reply is on its way in ClickUp, the first one recorded is used and the other is ignored.

Choose who is asked with `karimo-clickup members find "{name}"` and `karimo-clickup owner set {slug} {user_id}`; without an owner, `integrations.clickup.mentions.fallback_user_id` is used.

---

## Starting KARIMO from ClickUp

A person can hand work to KARIMO without opening a terminal. Assign a task to the KARIMO member and set it to **To Do**. A polling worker on a Linux server (see [`worker/README.md`](../../worker/README.md)) picks it up within a minute and starts a headless session in the linked repository.

| You do | KARIMO does |
|--------|-------------|
| Create a small task (complexity 4 or less, one wave) and assign it to KARIMO | Plans a single-task PRD from your description, builds it, opens a PR, and keeps the task updated. No interview. |
| Create a large task and assign it to KARIMO | Researches it, then interviews you in comments on the task. When the PRD is ready it says so; move the task to To Do to continue. |
| Answer a question and move its task to To Do | Applies your answer and continues the PRD. |
| Move a Blocked task back to To Do | Retries it. |

KARIMO comments "Picked up by KARIMO" with the host when it takes a task, and sets the task to **Blocked** with the reason and a log location if a session fails.

**One session per PRD.** The worker and your own terminal share a lock, so KARIMO never works on a PRD that is open somewhere else. If a terminal session is running, the worker waits. A session that ended without releasing its lock is cleared by `/karimo:doctor` guidance or `karimo-clickup lock release {slug}`.

**Who can start work.** By default any workspace member can. To restrict it, list ClickUp user ids in `integrations.clickup.intake.allowed_creators`; tasks from anyone else are set to Blocked with an explanation.

| Setting | Default | Meaning |
|---------|---------|---------|
| `intake.enabled` | `true` | Allow tasks that people create |
| `intake.small_task_max_complexity` | `4` | Largest complexity that skips the interview |
| `intake.allowed_creators` | empty | ClickUp user ids allowed to start work; empty means anyone |

You can also run an intake by hand: `/karimo:clickup intake {task_id}`.

---

## Settings

In `.karimo/config.yaml` under `integrations.clickup`:

| Setting | Default | Meaning |
|---------|---------|---------|
| `enabled` | `false` | Turns the integration on |
| `mode.default` | `companion` | `companion`, `remote` or `direct`, used when no mode was chosen or remembered |
| `mode.remember_last` | `true` | Reuse the last mode you picked |
| `remote.wait_minutes` | `10` | How long a remote session waits for an answer |
| `sync.progress_comments` | `milestones` | `all`, `milestones` or `none` |
| `sync.link_prs` | `true` | Add `[CU-{id}]` to PR titles |
| `sync.create_dependencies` | `true` | Mirror `depends_on` in ClickUp |
| `statuses.*` | see table above | Use different status names |

To turn it off for one PRD, add this to `.karimo/prds/{slug}/.execution_config.json`:

```json
{ "clickup": { "enabled": false } }
```

---

## When ClickUp Is Unavailable

KARIMO keeps running. Failed updates go to `.karimo/prds/{slug}/clickup-outbox.jsonl` and are resent, in order, with the next update. Run `/karimo:clickup sync` to resend them now. Updates ClickUp rejects outright, such as a status the Space does not have, are dropped with a warning. `/karimo:doctor` reports missing statuses and queued updates.
