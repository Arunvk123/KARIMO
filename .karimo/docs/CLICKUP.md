# ClickUp Integration

Track KARIMO work in ClickUp. Each repository links to one Space, each PRD becomes a Folder, and each task and its status are kept up to date as KARIMO runs.

**Status:** outbound sync (KARIMO → ClickUp). Asking questions through ClickUp and starting KARIMO from ClickUp are planned; see [the spec](../../specs/clickup-integration/SPEC.md).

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

## Settings

In `.karimo/config.yaml` under `integrations.clickup`:

| Setting | Default | Meaning |
|---------|---------|---------|
| `enabled` | `false` | Turns the integration on |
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
