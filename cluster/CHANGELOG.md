# Unreleased

## Breaking changes

- Write and checkout timeouts now raise `Redis::TimeoutError` instead of
  `Redis::ConnectionError`, matching the standalone client (see the main
  [CHANGELOG](../CHANGELOG.md)). Code that rescues `Redis::ConnectionError` for these cases
  must rescue `Redis::TimeoutError`. (#1427)

# 6.1.1

No cluster-specific changes. The pub/sub fix in the `redis` gem applies to `Redis::Cluster` too
(see the main [CHANGELOG](../CHANGELOG.md)).

# 6.1.0

All commands added to the `redis` gem in 6.1.0 are available on `Redis::Cluster` (see the main
[CHANGELOG](../CHANGELOG.md)); the entries below cover cluster-specific behaviour.

## New features

- Add the `BLESS` key-protection commands (Redis 8.12): `bless_get`, `bless_set` and
  `bless_clear` route by the key's hash slot; `bless_scan` and `bless_scan_each` walk every
  shard the way `scan` does, with the node index encoded in the returned cursor, so a full
  iteration covers the whole cluster. Inside `pipelined`/`multi`, `bless_scan` is sent to a
  single node and returns only that node's keys. (#1395)
- Add `Redis::Cluster#keyspace_notifications`: a cluster-aware keyspace notification manager
  that subscribes on **every primary** (notifications are node-local in cluster and are not
  forwarded on the cluster bus, so a plain `subscribe` silently receives ~1/N of the events),
  dispatches parsed notifications from a single dispatcher thread, and reconciles reactively on
  node connection errors (`#refresh` is also public for post-scale-out reconciliation). Requires
  `notify-keyspace-events` to be enabled on every node, replicas included. See
  specs/keyspace-notifications/user-guide.md. (#1375)
- The `HOTKEYS` commands (Redis 8.6) raise `NotImplementedError` on `Redis::Cluster`, also
  inside `pipelined`/`multi`: a tracking session is state of a single node, so connect to that
  node with `Redis.new(host:, port:)` instead. (#1408)
- `waitaof` (Redis 7.2) is sent to every primary and each count in the reply is the minimum
  across primaries, so thresholds keep their single-node meaning. `Redis::Cluster.new` now
  accepts `command_routings:`, a `{ 'command' => { request_policy:, response_policy: } }` hash
  merged over the driver's routing table. (#1387)
- `cluster('slot-stats', ...)` replies (Redis 8.2) are reshaped into `[slot, Hash]` pairs.
  (#1391)
- Freeze `Redis::Cluster::Client::ERROR_MAPPING` from `redis/ractorize` so that errors can be
  translated in non-main Ractors. (#1403)

## Maintenance

- Bump the exact `redis-cluster-client` pin from `0.16.7` to `0.18.0`: adds the node-by-node
  `BLESS SCAN` routing `bless_scan` relies on (0.17.3), routes the informational `CLUSTER`,
  `SCRIPT`, `MEMORY` and `CLIENT` subcommands by their command tips instead of rejecting them,
  follows `MOVED` redirections to nodes not yet in the topology, and splits multi-key `unlink`,
  `exists` and `touch` across slots the way `del` already was. (#1375, #1395)

# 6.0.0

## Breaking changes

- Route commands by their server-declared command tips (redis-cluster-client 0.16.6+):
  `SLOWLOG GET` now returns one entry list per master; `SLOWLOG LEN` and `LATENCY RESET` return
  the sum across all masters; `FUNCTION LOAD`/`DELETE`/`FLUSH`/`RESTORE` now execute on all
  masters; commands with keys in subcommands (e.g. `XINFO STREAM`) route to the key's slot owner.
- Use RESP3 (`HELLO 3`) by default; pass `protocol: 2` to keep RESP2. `GEOPOS` and
  `GEOSEARCH`/`GEORADIUS` with `WITHCOORD` now return coordinates as `Float` instead of `String`.
  See [the RESP3 migration guide](../specs/migration-resp3.md). (#1351)
- Require Ruby 3.2+. (#1353, #1365)

## New features

- Identify the client to every node via `CLIENT SETINFO` (`lib-name=redis-rb`,
  `lib-ver=<version>`). Extend the reported name with `driver_info:`, or disable with
  `driver_info: false`. (#1369)

## Experimental

- Add `himport_prepare`, `himport_set`, `himport_discard` and `himport_discard_all`
  (Redis 8.10 `HIMPORT`). Prepare/discard fan out to all masters; `himport_set` routes by its
  key's hash slot. Lost fieldsets are re-prepared and retried automatically; disable with
  `himport_auto_prepare: false`. The API may change in a future minor release. (#1364)

## Maintenance

- Pin `redis-cluster-client` to the exact version `0.16.7`.
