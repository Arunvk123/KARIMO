# /karimo:clickup — ClickUp Sync Tools

Check the ClickUp link and resend updates that could not reach ClickUp. To link a repository, use `/karimo:configure --clickup`.

## Usage

```
/karimo:clickup check          # Verify token, Space and statuses
/karimo:clickup sync           # Resend queued updates for all PRDs
/karimo:clickup sync {slug}    # Resend queued updates and refresh one PRD's tasks
/karimo:clickup mode           # Show the interaction mode
/karimo:clickup mode remote    # Switch mode: companion, remote or direct
/karimo:clickup answers {slug} # Pick up answers given in ClickUp and list open questions
```

## Behavior

Run the CLI as `bash "$(command -v karimo-clickup || echo .claude/plugins/karimo/bin/karimo-clickup)" <command>`.

### check

Run `karimo-clickup check` and show the output. On a `FAIL` line, recommend `/karimo:configure --clickup`.

### sync

1. Run `karimo-clickup outbox flush [{slug}]`.
2. With a slug, also run `karimo-clickup tasks sync {slug}`.
3. Report how many calls remain in each `.karimo/prds/*/clickup-outbox.jsonl`. If some remain, ClickUp is still unreachable and they will be retried on the next update.

### mode

Without an argument, run `karimo-clickup mode banner` and show it. With `companion`, `remote` or `direct`, run `karimo-clickup mode resolve --mode {mode}` (this remembers it for later sessions in `.karimo/local-state.json`), then show the banner.

| Mode | Meaning |
|------|---------|
| `companion` | You are at the terminal. Questions are asked here and mirrored to ClickUp. |
| `remote` | You are away. Questions go to ClickUp and the terminal; the first answer wins. |
| `direct` | ClickUp is off for this session. |

### answers

1. Run `karimo-clickup clarify collect {slug}` to record answers that were given in ClickUp.
2. Run `karimo-clickup clarify list {slug}` and show each question with its status (`open`, `answered`, `applied`) and, for answered ones, who answered and where.
3. If a question is still `open`, say which ClickUp task it is on and that moving the task to To Do after replying resumes the work.

If `integrations.clickup.enabled` is not `true`, say that ClickUp is not linked and suggest `/karimo:configure --clickup`.

## Related

- [CLICKUP.md](../../../../.karimo/docs/CLICKUP.md)
