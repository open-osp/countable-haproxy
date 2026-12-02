# countable-haproxy
Dockerized haproxy for web server nodes

## Operations

`./reload.sh` validates `haproxy.cfg` with `haproxy -c`, deploys it into the `proxy`
container, reloads HAProxy with `SIGHUP` (no downtime), and only records the deploy once
the reload is confirmed.

```
./reload.sh                    # deploy haproxy.cfg, or skip if it is already running
./reload.sh --force            # reload even when nothing changed
./reload.sh --rollback [FILE]  # go back to a previous config and reload it
./reload.sh haproxy.cfg.<timestamp>.bak  # shorthand: a bare FILE implies --rollback
```

Files the script keeps next to `haproxy.cfg` (all gitignored):

| File | Meaning |
| --- | --- |
| `haproxy.cfg.current` | The exact config confirmed to be running. A `haproxy.cfg` matching it means "nothing to do". |
| `haproxy.cfg.<timestamp>.bak` | Up to 3 previous configs; the newest sorts last. |
| `haproxy.cfg.rejected` | The config a rollback discarded, overwritten on each rollback. |

Bare `--rollback` restores the running config when `haproxy.cfg` differs from it — undoing a
change that never deployed, without touching the live proxy — and otherwise the newest backup.
Backups at or after the restored one are dropped, so a second `--rollback` goes further back.

On the first deploy after `docker compose up -d` (no `haproxy.cfg.current` yet), if
`haproxy.cfg` was edited with a rename-based save (vim, VSCode atomic save, `sed -i`), the
bind mount inside the container still holds the config HAProxy is running, and `reload.sh`
salvages it into `haproxy.cfg.current` before deploying, so it enters the backup ring.
An in-place write (`cat >`, `tee`) before that first run leaves no copy anywhere to salvage;
the script says so, and git history is the fallback.

Verification before recording a deploy: the `proxy` container must still be running and its
recent logs must be free of `[ALERT]`, `[CRIT]` or `[EMERG]`. If that check fails, the script
exits non-zero and leaves the deploy unrecorded, so the next run retries rather than skipping.
