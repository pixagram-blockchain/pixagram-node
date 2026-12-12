# Pixagram API node

Full public API node for the Pixagram blockchain: consensus node, HAF indexer,
Pixamind social layer, JSON-RPC routing and TLS.

This node **does not produce blocks**. If that is what you want, use
[pixagram-blockchain/witness](https://github.com/pixagram-blockchain/witness) —
a two-container stack that needs a fraction of the resources.

## Architecture

```
Internet → Caddy (TLS) → Jussi (routing + field translation) → hived / Pixamind
```

Jussi sends chain queries to hived and social queries to Pixamind: `bridge`,
`follow_api`, `tags_api`, the `pixamind_*` namespaces (NFT marketplace, post
history, promoted posts) and the comment and vote methods of `database_api`.

It also rewrites Hive-derived field names on the wire (`hbd_balance` →
`pxs_balance`, `reward_hive` → `reward_pixa`, and so on). From 1.31 the node
writes Pixa's names itself and still reads Hive's, so the rewriting has little
left to do; it stays so that a client sees the same names on every version.

Pixamind replaces Hivemind (same database schemas, roles and entrypoint
commands).

Each service is named after the repository its image is built from, and so is
the image:

| Service | Image | Repository | Purpose |
|---|---|---|---|
| `pixacore` | `pixarex/pixacore:1.31.1` | [pixacore](https://github.com/pixagram-blockchain/pixacore) | Consensus node (hived) |
| `haf` | `pixarex/haf:1.31.1` | [haf](https://github.com/pixagram-blockchain/haf) | HAF node — hived plus PostgreSQL |
| `pixamind_setup` | `pixarex/pixamind:1.0.0` | [pixamind](https://github.com/pixagram-blockchain/pixamind) | One-shot schema and role creation |
| `pixamind_sync` | `pixarex/pixamind:1.0.0` | pixamind | Block processor |
| `pixamind` | `pixarex/pixamind:1.0.0` | pixamind | PostgREST social API |
| `jussi` | `openresty/openresty:alpine` | | Request routing, field translation |
| `ssl-proxy` | `caddy:alpine` | | TLS termination, automatic certificates |

Up to 1.30.1 the first five were called `pixagram`, `pixagram_haf`, `hivemind_setup`,
`hivemind_sync` and `hivemind`. Two things keep an older name on purpose:

- the data directories `pixagram/` (consensus node) and `pixagram-haf/` (HAF). They hold
  the block log and the database of a node that is running; a renamed directory would start
  the node from nothing next to the data it left behind;
- inside PostgreSQL, the role `hivemind` and the schemas `hivemind_app` and
  `hivemind_endpoints`, which Pixamind keeps so that Hivemind's clients and tools still work.

## Required: a synchronised clock

Run an NTP daemon on this machine. An API node does not produce blocks, so a
drifting clock will not cost you missed blocks directly — but this node is a P2P
peer that relays blocks onward, and it stamps every response it serves. A node
that is seconds out of step relays late and reports a view of the chain that
disagrees with everyone else's.

It matters far more if you ever add a witness to this stack. Block slots are 3
seconds; a witness whose clock is a second or two slow emits its block at the
boundary of the *next* witness's slot, and that witness — not the one with the
bad clock — is the one recorded as missing a block. On this network a single
witness running 2.672 s slow caused 121 of 123 same-height block collisions and
109 missed blocks for one unlucky peer.

**Check:**

```bash
timedatectl | grep -E 'synchronized|NTP service'
```

Ubuntu ships `systemd-timesyncd` enabled. **Debian cloud images frequently ship
with no time daemon at all.** If yours has none:

```bash
sudo apt-get update && sudo apt-get install -y chrony
sudo systemctl enable --now chrony
```

**Verify the real offset** from the machine itself — comparing `date` over SSH
measures your connection latency, not your clock:

```bash
python3 - <<'PY'
import socket, struct, time, statistics
def probe(host):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(4)
    try:
        t1 = time.time(); s.sendto(b'\x1b' + 47 * b'\0', (host, 123))
        d, _ = s.recvfrom(1024); t4 = time.time()
    finally:
        s.close()
    u = struct.unpack('!12I', d[:48])
    t2 = u[8] + u[9] / 2**32 - 2208988800
    t3 = u[10] + u[11] / 2**32 - 2208988800
    return ((t2 - t1) + (t3 - t4)) / 2
offsets = []
for host in ('pool.ntp.org', 'time.google.com', 'time.cloudflare.com'):
    for _ in range(3):
        try: offsets.append(probe(host))
        except Exception: pass
print(f'clock offset: {statistics.median(offsets):+.4f}s  ({len(offsets)} samples)'
      if offsets else 'could not reach any NTP server')
PY
```

Under ~50 ms is fine.

---

## Sizing

Measured on a production node at 1.75M blocks, two weeks of uptime.

| | |
|---|---|
| RAM, actually resident | **5.4 GB** |
| CPU, steady state | **0.21 vCPU** (2.7% of 8) |
| CPU, peak during initial sync | 2.46 vCPU |
| Disk, chain data | 5.1 GB |
| Disk, total including images | ~15 GB |

**Recommended: 4 vCPU / 16 GB / 100 GB SSD.**

Those RAM figures are PSS, not RSS. `docker stats` sums to about 10 GB because
it double-counts shared memory — PostgreSQL's shared buffers and hived's mmap
are counted once per process that maps them.

One thing to know before you shrink the box: HAF ships PostgreSQL tuned for
full Hive, with `shared_buffers` at 16 GiB against a database that is currently
about 1.3 GB. Postgres will not start if it cannot reserve that, so below
roughly 24 GB of RAM you must retune it. The override directory is bind-mounted
and empty by default:

```bash
cat > pixagram-haf/haf_postgresql_conf.d/local.conf <<'EOF'
shared_buffers = 2GB
effective_cache_size = 4GB
maintenance_work_mem = 512MB
EOF
```

With that in place the stack is comfortable on 8–16 GB.

## Setup

```bash
git clone https://github.com/pixagram-blockchain/pixagram-node.git
cd pixagram-node

# Your public hostname. Caddy obtains and renews the certificate for it.
echo 'SITE_ADDRESS=api.example.com' > .env
chmod 600 .env

docker compose up -d
docker compose logs -f haf
```

`SITE_ADDRESS` defaults to `:80` — plain HTTP, no certificate requests. That is
deliberate: a hardcoded hostname in a public template means everyone who runs it
unedited asks Let's Encrypt for a certificate they cannot pass the challenge
for, and those failures count against that domain's rate limits.

First sync pulls the chain over P2P and indexes it into HAF and Pixamind. The
`pixamind_setup` container is a one-shot: it must exit 0 before `pixamind_sync`
and `pixamind` will start.

## Ports

| Port | Exposure | Purpose |
|---|---|---|
| `80`, `443` | public | TLS termination and the public API |
| `2001` | public | hived P2P — needed to sync and to serve peers |
| `2002` | public | HAF node P2P |
| `7777` | local | hived HTTP, direct |
| `7778` | local | Pixamind, direct |
| `7779` | local | HAF node HTTP, direct |

## Verify

```bash
# chain
curl -s -X POST https://your-host -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"condenser_api.get_dynamic_global_properties","params":[],"id":1}'

# social layer
curl -s -X POST https://your-host -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"bridge.get_ranked_posts","params":{"sort":"created","tag":"","limit":1},"id":1}'
```

Compare `head_block_number` against `https://api.pixagram.com`. Pixamind's own
progress is in `hivemind_app.hive_state.last_completed_block_num`, and
`pixamind_api.get_info` says what the node runs. Pixamind indexes irreversible
blocks only; on this chain the last irreversible block is the head block or the
one before it, so a healthy node is a block behind at most.

## The stack check

`.github/workflows/stack-check.yml` does all of the above on a fresh machine for every pull
request that changes the compose file or a service's files: it pulls the images, starts the
stack, waits for both nodes and the social indexer to reach the head of the chain, and then asks
through Caddy and Jussi what a client asks, comparing with `https://api.pixagram.com`. A green
check on a pull request that changes an image tag means that image synced mainnet from the first
block inside this stack.

A second job, "upgrade", does what an operator does at a release: it starts the stack of the
branch the pull request targets, lets it sync and index, applies the pull request with the
commands of the upgrade section below, and asks the same questions again. A green upgrade job
means the new images took over the data of the old ones, and that no container of the old stack
was left behind.

The steps are in `.github/scripts/stack-check.sh`; `bash .github/scripts/stack-check.sh describe`
prints the services, containers and images it reads from the compose file.

## Restarting

Every long-running service is `unless-stopped`, so the stack comes back by
itself after a host reboot. `init_permissions` and `pixamind_setup` stay at
`no` because they are one-shot.

Upstream ships the consensus node and the social API without any restart policy, which
docker treats as `no`. That is worth knowing if you compare against other
deployments: a reboot brings such a box back with HAF, Jussi and Caddy healthy
and hived not running, which looks fine and serves nothing.

Jussi is nginx, which resolves its upstreams when it parses its config and hard
-fails if Pixamind is not up yet. It recovers on its own through its restart
policy, but expect it to flap for up to a minute after a cold start.

## Watching it

A restart policy brings back a service that exits. It does nothing for one that is still running and has stopped
keeping up, which is how a Hivemind index can serve the same newest post for hours while every container stays
up. [`watchdog/`](watchdog/) is one small script for that case: once a minute it compares the chain's head
with how far HAF and Hivemind have got, restarts the part that has fallen behind, and tells you. It never
replays or resyncs. Its README has the rest.

## Upgrading

`block_log*` is the chain itself — never delete it. Everything else under
`blockchain/` is derived state and is rebuilt by a replay:

```bash
docker compose down
rm -f pixagram/blockchain/shared_memory.bin
rm -rf pixagram/blockchain/account-history-rocksdb-storage \
       pixagram/blockchain/comments-rocksdb-storage
HIVED_EXTRA_ARGS=--replay-blockchain docker compose up -d pixacore
# once it logs "entering live mode":
docker compose up -d
```

Both steps are needed when enabling a plugin that adds a chainbase index:
keeping the state file gives you "Inconsistency occurs. A new index is created",
and skipping the replay gives you "Headblock and statefile are inconsistent".

### To 1.31.1 (hardfork 31)

Hardfork 31 is set for **2026-12-21 12:00:00 UTC** and applies once 17 of the 21 scheduled
witnesses run 1.31. It brings the native NFTs, the new voting bar and the new author reward
curve. Every hived on the network - API nodes included - has to run 1.31.1 before it applies:
a node left on 1.30.1 does not know the hardfork and stops following the chain.

1.31.1 is 1.31.0 with a build fix; 1.31.0 has no Docker image.

From this release the images are under `pixarex` on Docker Hub and are named after their
repositories on GitHub: `pixarex/pixacore`, `pixarex/haf` and `pixarex/pixamind`. The images up
to 1.30.1 were published as `pixadock/pixagram`, `pixadock/pixagram-haf` and
`pixadock/hivemind`.

The services are renamed the same way: `pixagram` is now `pixacore`, `pixagram_haf` is `haf`,
and `hivemind_setup`, `hivemind_sync` and `hivemind` are `pixamind_setup`, `pixamind_sync` and
`pixamind`. Their containers follow (`pixacore_container`, `haf_container`, `pixamind_setup`,
`pixamind_sync_container`, `pixamind_container`). Scripts, cron jobs and monitoring that call
`docker compose ... pixagram` or `docker logs pixagram_container` have to be changed with this
upgrade. The data directories `pixagram/` and `pixagram-haf/` are not renamed.

Four things change on an API node:

- the services' names, as above;

- the consensus node and the HAF node move to 1.31.1;
- Pixamind (`pixarex/pixamind`) replaces Hivemind (`pixadock/hivemind`): it indexes the NFT
  marketplace and serves it as `pixamind_nft.*`;
- Jussi gets the routes for Pixamind's namespaces. Without them `pixamind_nft.*` goes to hived,
  which answers "Could not find API".

HAF and Pixamind resync together, as for the hardforks before. **The social API (`bridge.*`,
feeds, profiles, `pixamind_*`) answers nothing useful until Pixamind has caught up.** That is
about a quarter of an hour on four cores: this repository's stack check brings the whole stack
from nothing to the head of the chain in about 12 minutes. On a node that serves an application,
either accept that gap, or bring the new stack up on a second machine first, compare the two
(below), then switch traffic.

```bash
git pull                                            # the 1.31.1 images, Pixamind, the new service names and Jussi routes

# 1. the new images, while the old stack still serves. If this fails, stop here: nothing has changed
docker compose pull

# 2. stop the whole stack. --remove-orphans is what stops the services under their old names:
#    without it they keep running, and the new ones cannot open their ports
docker compose down --remove-orphans

# 3. consensus node: rebuild the state file from block_log (about a minute)
HIVED_EXTRA_ARGS="--force-replay --exit-before-sync" docker compose run --rm --no-deps pixacore

# 4. HAF + Pixamind: drop derived state, they resync together
sudo rm -rf pixagram-haf/haf_db_store pixagram-haf/blockchain pixagram-haf/logs pixagram-haf/p2p

# 5. start everything
docker compose up -d
```

`docker compose ps -a` then lists the containers under the new names only.

Jussi needs no restart after these steps: it starts with the stack and takes the address
Pixamind has then. It needs one only when Pixamind's container is recreated while Jussi keeps
running, as in the upgrades before this one: it then answers 502 on `bridge.*` until
`docker compose restart jussi`.

Check, once `pixamind_sync` logs live blocks:

```bash
# the versions: 1.31.1, and Pixamind's
curl -s -X POST https://your-host -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"database_api.get_version","params":{},"id":1}'
curl -s -X POST https://your-host -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"pixamind_api.get_info","params":{},"id":1}'

# the marketplace's rules, from the node
curl -s -X POST https://your-host -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"database_api.get_nft_params","params":{},"id":1}'
```

To compare a new node with the one in service before switching (the tools are in the Pixamind
image; `docs/pixamind/MIGRATION.md` lists the differences to expect):

```bash
docker compose exec pixamind_sync bash -lc '
  source /home/hivemind/.hivemind-venv/bin/activate
  pixamind corpus sample --url https://api.pixagram.com --out /tmp/pixa.jsonl
  pixamind apidiff --left https://api.pixagram.com --right http://jussi:8080 --corpus /tmp/pixa.jsonl'
```

### Earlier upgrades

The sections below are the record of the upgrades before 1.31.1. Their commands use the service
names of that time (`pixagram`, `pixagram_haf`, `hivemind_*`), which the compose file no longer has.

### To 1.30.1

1.30.1 is a maintenance release without a hardfork, so 1.30.0 and 1.30.1 nodes run side by side.
Hivemind 1.28.8 needs the new HAF, so HAF and Hivemind resync together:

```bash
git pull                                            # 1.30.1 tags in docker-compose.yml
docker compose pull

# 1. consensus node: rebuild the state file from block_log, then start normally
docker compose stop pixagram
HIVED_EXTRA_ARGS="--force-replay --exit-before-sync" docker compose run --rm --no-deps pixagram
docker compose up -d pixagram

# 2. HAF + Hivemind: drop derived state and let them resync together
docker compose stop pixagram_haf hivemind_sync hivemind hivemind_setup
docker compose rm -f pixagram_haf hivemind_sync hivemind hivemind_setup
sudo rm -rf pixagram-haf/haf_db_store pixagram-haf/blockchain pixagram-haf/logs pixagram-haf/p2p
docker compose up -d

# 3. Jussi keeps the old Hivemind address and answers 502 on bridge.* until restarted
docker compose restart jussi
```

### To 1.30.0 (hardfork 30)

Hardfork 30 activated on **2026-10-07 12:00:00 UTC** at block 949330. Every hived on the
network - API nodes included - must run 1.30.0; a node left on 1.29.0 applies the old rules
after that block and drifts from the network. The procedure is the same as for 1.29.0 below:

```bash
git pull                                            # 1.30.0 tags in docker-compose.yml
docker compose pull pixagram pixagram_haf

# 1. consensus node: rebuild the state file from block_log, then start normally
docker compose stop pixagram
HIVED_EXTRA_ARGS="--force-replay --exit-before-sync" docker compose run --rm --no-deps pixagram
docker compose up -d pixagram

# 2. HAF + Hivemind: drop derived state and let them resync together
docker compose stop pixagram_haf hivemind_sync hivemind hivemind_setup
docker compose rm -f pixagram_haf hivemind_sync hivemind hivemind_setup
sudo rm -rf pixagram-haf/haf_db_store pixagram-haf/blockchain pixagram-haf/logs pixagram-haf/p2p
docker compose up -d

# 3. Jussi keeps the old Hivemind address and answers 502 on bridge.* until restarted
docker compose restart jussi
```

### To 1.29.0 (hardfork 29)

Hardfork 29 activated on **2026-09-18 12:00:00 UTC** at block 402205. Every hived on the network - API
nodes included - had to run 1.29.0 before then; after activation the network rejects blocks
and state produced by older versions.

hived stamps its build configuration into `shared_memory.bin` and refuses a state file
written by another version ("Blockchain config from shared memory file mismatch current
version of app"), so a plain `restart` is not enough. HAF's serializer likewise cannot
replay into a database that already holds blocks. The upgrade is therefore: replay the
consensus node from its block log, and rebuild HAF and Hivemind from scratch - the whole
chain resyncs in minutes.

```bash
git pull                                            # 1.29.0 tags in docker-compose.yml
docker compose pull pixagram pixagram_haf

# 1. consensus node: rebuild the state file from block_log (~20 s), then start normally
docker compose stop pixagram
HIVED_EXTRA_ARGS="--force-replay --exit-before-sync" docker compose run --rm --no-deps pixagram
docker compose up -d pixagram

# 2. HAF + Hivemind: drop derived state and let them resync together
docker compose stop pixagram_haf hivemind_sync hivemind hivemind_setup
docker compose rm -f pixagram_haf hivemind_sync hivemind hivemind_setup
sudo rm -rf pixagram-haf/haf_db_store pixagram-haf/blockchain pixagram-haf/logs pixagram-haf/p2p
docker compose up -d

# 3. Jussi keeps the old Hivemind address and answers 502 on bridge.* until restarted
docker compose restart jussi
```

HAF is healthy within a few minutes; `hivemind_sync` logs live `blocks N-N` lines after
10-15 minutes. Start Hivemind together with HAF as above - started against an
already-synced HAF, its massive-to-live hand-over has tripped on
`hive_notification_cache_pkey`.

## Notes

- `.env` and every datadir are in `.gitignore`. Keep it that way — this repo is
  public and the datadir would otherwise leak your peer list and logs.
- `metadata` must stay in the plugin list. From hived 1.28.7 the account
  metadata index moved out of the core chain object into that plugin, so
  without it every account profile reads back empty.
- If you see `Permission denied` on startup, fix ownership:
  `sudo chown -R 1000:1000 ./pixagram ./pixagram-haf`
