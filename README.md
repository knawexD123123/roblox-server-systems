# Roblox server systems: data, purchases, upgrades

Code samples taken from a shipped simulator, cleaned up to stand on their own. Strict-typed Luau, server-authoritative.

| File | What it shows |
|---|---|
| `PlayerData.luau` | Session-locked DataStore profiles: a lease kept in the same `UpdateAsync` as the data, fenced saves (a server that lost the lease can't write), retries with jittered backoff, schema guard, migrations + reconcile, staggered autosave, and a `BindToClose` that waits for saves already in flight. |
| `PlayerData.test.luau` | Tests for the above against an in-memory store and a fake clock: lease lockout, takeover after a crash, fencing, outages, newer schemas, migrations, shutdown. |
| `Store.luau` | Idempotent `ProcessReceipt`: grant, save, and only then `PurchaseGranted`. Receipt ids are stored in the profile, so a retried receipt never pays twice. Game-pass ownership is re-checked with Roblox before it is trusted. |
| `Catalog.luau` | The Robux item list, looked up by key, product id or pass id. |
| `Shop.luau` | Coin upgrades. Rate-limited remote, every argument type-checked, the price computed on the server, and a pure `buy` function that can be tested without a player. |

`Shop.luau` expects an `Economy.cost(id, level)` module, which returns the next level's price or `nil` at the cap.
