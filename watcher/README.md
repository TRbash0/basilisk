# basilisk-watch

Follows one Basilisk instance and prints an alert, one JSON object per line, when something needs attention. It only
reads. It has no key and sends no transaction, and it uses nothing outside the Go standard library.

```bash
go run ./cmd/basilisk-watch -rpc "$RPC_URL" -address 0xBasilisk -from <deployment block>
```

```json
{"time":"2027-01-16T08:00:24Z","block":3,"tx":"0x…","severity":"critical","rule":"delayed-exit","asset":"0x…",
 "message":"claim 5: 9000 (90.0% of the balance) waits for 0x… until 2027-01-17 08:00 UTC; above the limit. Guardian: hold(5)"}
```

| Rule | Severity | Meaning |
|---|---|---|
| `delayed-exit` | critical from 10% of the balance, or if a gaze objected | Look at it now. The message names the claim to hold. |
| `loosening-announced` | critical | The limits will be weakened. The message names the change to cancel. |
| `missing-quarantine` | critical | The protocol was told to delay an amount and kept it. Its integration is broken or bypassed. |
| `meter-mismatch`, `state-mismatch` | critical | The contract does not follow the published rules. |
| `limit-nearly-used` | warning | Less than a quarter of the limit is left. The message names who got the most within the window: one large account, or a run of many. |
| `frozen`, `held`, `clawed-back`, `redirected`, `owner-change`, `loosening-applied`, `reorganisation` | warning | Somebody used a key, or the chain changed. |
| `config-set`, `released`, `unheld`, `unfrozen`, `loosening-cancelled` | info | For the record. |

`-webhook URL` also posts warnings and critical alerts. `-once` processes what is there and exits with status 3 if
an alert was critical, which is convenient for cron. `-confirmations` sets how far it stays behind the head.

The watcher replays the logs from the start, so `-from` must not be later than the deployment.
