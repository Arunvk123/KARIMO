# /karimo:clickup — ClickUp Sync Tools

Check the ClickUp link and resend updates that could not reach ClickUp. To link a repository, use `/karimo:configure --clickup`.

## Usage

```
/karimo:clickup check          # Verify token, Space and statuses
/karimo:clickup sync           # Resend queued updates for all PRDs
/karimo:clickup sync {slug}    # Resend queued updates and refresh one PRD's tasks
```

## Behavior

Run the CLI as `bash "$(command -v karimo-clickup || echo .claude/plugins/karimo/bin/karimo-clickup)" <command>`.

### check

Run `karimo-clickup check` and show the output. On a `FAIL` line, recommend `/karimo:configure --clickup`.

### sync

1. Run `karimo-clickup outbox flush [{slug}]`.
2. With a slug, also run `karimo-clickup tasks sync {slug}`.
3. Report how many calls remain in each `.karimo/prds/*/clickup-outbox.jsonl`. If some remain, ClickUp is still unreachable and they will be retried on the next update.

If `integrations.clickup.enabled` is not `true`, say that ClickUp is not linked and suggest `/karimo:configure --clickup`.

## Related

- [CLICKUP.md](../../../../.karimo/docs/CLICKUP.md)
