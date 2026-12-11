#!/usr/bin/env bash
# What the stack check does to this setup, one step per command:
#
#   stack-check.sh describe      print each role's service, container and image, read from the compose file
#   stack-check.sh start         pull the images and start the stack, with PostgreSQL's small-machine settings
#   stack-check.sh wait-nodes    wait until the consensus node and the HAF node follow the head of the chain
#   stack-check.sh wait-social   wait until the social indexer has caught up and serves posts through Jussi
#   stack-check.sh ask           ask, through Caddy and Jussi, what a client asks, and compare with the public node
#   stack-check.sh upgrade       apply the compose file of the current checkout to a running older stack,
#                                the way the README's upgrade sections do
#   stack-check.sh logs          print the end of each service's log
#
# The services are found by what they do, not by their names: the consensus node opens the P2P port
# 2001, the HAF node 2002, the social API serves on 8080, and the indexer's two other services run its
# `setup` and `sync` commands. Their names, containers, images and ports are read from the compose
# file of the current directory.
set -euo pipefail

PUBLIC_NODE=${PUBLIC_NODE:-https://api.pixagram.com}
HERE=${HERE:-http://localhost}          # Caddy, plain HTTP (SITE_ADDRESS is left at its default)

rpc() { curl -s -m 30 -X POST "$1" -H 'Content-Type: application/json' \
          -d "{\"jsonrpc\":\"2.0\",\"method\":\"$2\",\"params\":$3,\"id\":1}"; }
head_of() { rpc "$1" condenser_api.get_dynamic_global_properties '[]' | jq -r '.result.head_block_number // 0' 2>/dev/null || echo 0; }
say() { echo "$*"; [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "$*" >> "$GITHUB_STEP_SUMMARY"; }
ok()  { echo "ok   $*"; [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "- $*" >> "$GITHUB_STEP_SUMMARY"; }

describe() {
  JSON=$(docker compose config --format json)
  with_port()    { jq -r --argjson p "$1" '.services | to_entries[] | select(any(.value.ports[]?; .target == $p)) | .key' <<<"$JSON" | head -n 1; }
  with_command() { jq -r --arg c "$1" '.services | to_entries[] | select((.value.command // [])[0] == $c) | .key' <<<"$JSON" | head -n 1; }
  field()        { jq -r --arg s "$1" --arg f "$2" '.services[$s][$f]' <<<"$JSON"; }
  published()    { jq -r --arg s "$1" --argjson p "$2" '.services[$s].ports[] | select(.target == $p) | .published' <<<"$JSON" | head -n 1; }

  NODE=$(with_port 2001); HAF=$(with_port 2002); SOCIAL=$(with_port 8080)
  SETUP=$(with_command setup); SYNC=$(with_command sync)
  for role in NODE HAF SOCIAL SETUP SYNC; do
    [ -n "${!role}" ] || { echo "The compose file has no service for the role $role."; exit 1; }
  done
  NODE_C=$(field "$NODE" container_name); HAF_C=$(field "$HAF" container_name); SOCIAL_C=$(field "$SOCIAL" container_name)
  SETUP_C=$(field "$SETUP" container_name); SYNC_C=$(field "$SYNC" container_name)
  NODE_IMAGE=$(field "$NODE" image); HAF_IMAGE=$(field "$HAF" image); SOCIAL_IMAGE=$(field "$SYNC" image)
  NODE_URL=http://localhost:$(published "$NODE" 7777)
  HAF_URL=http://localhost:$(published "$HAF" 7778)
  SOCIAL_URL=http://localhost:$(published "$SOCIAL" 8080)
  HAF_DIR=$(jq -r --arg s "$HAF" '.services[$s].volumes[] | select(.target == "/home/hived/datadir") | .source' <<<"$JSON")
  DATABASE_URL=$(jq -r --arg s "$SYNC" '.services[$s].environment.POSTGRES_URL' <<<"$JSON")
}

cmd_describe() {
  describe
  echo "consensus node: service $NODE, container $NODE_C, image $NODE_IMAGE"
  echo "HAF node:       service $HAF, container $HAF_C, image $HAF_IMAGE"
  echo "social indexer: services $SETUP, $SYNC, $SOCIAL, containers $SETUP_C, $SYNC_C, $SOCIAL_C, image $SOCIAL_IMAGE"
}

cmd_start() {
  cmd_describe
  # the README's settings for a machine with less than 24 GB
  printf 'shared_buffers = 2GB\neffective_cache_size = 4GB\nmaintenance_work_mem = 512MB\n' \
    | sudo tee "$HAF_DIR/haf_postgresql_conf.d/local.conf" > /dev/null
  docker compose pull
  docker compose up -d
  docker compose ps -a
}

cmd_wait_nodes() {
  describe
  local started node haf chain c n
  started=$(date +%s)
  for _ in $(seq 1 480); do                        # two hours at most
    for c in "$NODE_C" "$HAF_C"; do
      n=$(docker inspect -f '{{.RestartCount}}' "$c")
      if [ "$n" != 0 ]; then echo "$c stopped and was restarted $n time(s)."; exit 1; fi
    done
    node=$(head_of "$NODE_URL"); node=${node:-0}
    haf=$(head_of "$HAF_URL"); haf=${haf:-0}
    chain=$(head_of "$PUBLIC_NODE"); chain=${chain:-0}
    echo "$(date -u +%T)  node $node  HAF node $haf  chain $chain"
    if [ "$chain" -gt 0 ] && [ "$node" -ge $((chain - 3)) ] && [ "$haf" -ge $((chain - 3)) ]; then
      say "Both nodes caught up in $(( ($(date +%s) - started) / 60 )) minutes ($NODE_IMAGE, $HAF_IMAGE)."
      return 0
    fi
    sleep 15
  done
  echo "The nodes did not catch up."; exit 1
}

# The indexer reaches the head a little before it serves posts (it still ends its first sync): wait
# for the first post through Caddy and Jussi, and print what is answered until then. Jussi is
# restarted only if it answers with a gateway error for a minute, which is what a stale address of
# the social API looks like (README, Restarting); the summary says so if it happened.
serves_posts() {
  local t0 code bad=0
  t0=$(date +%s)
  for _ in $(seq 1 60); do                         # five minutes at most
    code=$(curl -s -m 30 -o social-answer.json -w '%{http_code}' -X POST "$HERE" -H 'Content-Type: application/json' \
             -d '{"jsonrpc":"2.0","method":"bridge.get_ranked_posts","params":{"sort":"created","tag":"","limit":1},"id":1}' || true)
    if [ "$code" = 200 ] && [ "$(jq -r '.result | length' social-answer.json 2>/dev/null)" = 1 ]; then
      say "The social API served a post through Caddy and Jussi $(( $(date +%s) - t0 )) seconds later."
      return 0
    fi
    echo "$(date -u +%T)  HTTP $code  $(head -c 200 social-answer.json 2>/dev/null)"
    case "$code" in
      502|503|504|000) bad=$((bad + 1)) ;;
      *) bad=0 ;;
    esac
    if [ "$bad" -ge 12 ]; then
      docker compose restart jussi
      say "Jussi answered with a gateway error for a minute and was restarted."
      bad=0
    fi
    sleep 5
  done
  echo "The social API did not serve a post through Caddy and Jussi."; exit 1
}

cmd_wait_social() {
  describe
  local started setup mine chain
  started=$(date +%s)
  for _ in $(seq 1 480); do                        # two hours at most
    setup=$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$SETUP_C" 2>/dev/null || echo "not created yet")
    case "$setup" in
      "exited 0") ;;
      exited*) echo "The setup of the social indexer failed: $setup"; docker logs --tail 60 "$SETUP_C"; exit 1 ;;
    esac
    mine=$(rpc "$SOCIAL_URL" hive.db_head_state '{}' | jq -r '.result.db_head_block // 0' 2>/dev/null || echo 0); mine=${mine:-0}
    chain=$(rpc "$NODE_URL" condenser_api.get_dynamic_global_properties '[]' | jq -r '.result.last_irreversible_block_num // 0' 2>/dev/null || echo 0); chain=${chain:-0}
    echo "$(date -u +%T)  setup: $setup  indexed $mine  irreversible $chain"
    if [ "$chain" -gt 0 ] && [ "$mine" -ge $((chain - 20)) ]; then
      say "The social indexer caught up $(( ($(date +%s) - started) / 60 )) minutes after the nodes ($SOCIAL_IMAGE)."
      serves_posts
      return 0
    fi
    sleep 15
  done
  echo "The social indexer did not catch up."; exit 1
}

cmd_ask() {
  describe
  local want num id theirs same post pick c

  # the version the compose file pins (the tag of the node's image), a mainnet build, through Caddy and Jussi
  want=${NODE_IMAGE##*:}
  rpc "$HERE" database_api.get_version '{}' > version.json; cat version.json; echo
  test "$(jq -r .result.blockchain_version version.json)" = "$want"
  test "$(jq -r .result.node_type version.json)" = mainnet
  ok "the node answers through Caddy and Jussi: version $want, mainnet"

  # the same block as the public node at the same height
  same=no
  for _ in $(seq 1 10); do
    rpc "$HERE" database_api.get_dynamic_global_properties '{}' > mine.json
    num=$(jq -r .result.head_block_number mine.json); id=$(jq -r .result.head_block_id mine.json)
    sleep 6
    theirs=$(rpc "$PUBLIC_NODE" block_api.get_block "{\"block_num\":$num}" | jq -r '.result.block.block_id // empty')
    echo "block $num: here $id, public node ${theirs:-none}"
    if [ -n "$theirs" ] && [ "$theirs" = "$id" ]; then same=yes; break; fi
  done
  test "$same" = yes
  ok "block $num is $id, as on the public node"

  # Pixa's field names on an account
  rpc "$HERE" condenser_api.get_accounts '[["initminer"]]' > account.json
  test "$(jq -r '.result[0].name' account.json)" = initminer
  jq -e '.result[0] | has("pxs_balance") and has("reward_pixa_balance") and (has("hbd_balance") | not)' account.json > /dev/null
  ok "an account reads with Pixa's field names"

  # the newest posts, from the social API
  rpc "$HERE" bridge.get_ranked_posts '{"sort":"created","tag":"","limit":5}' > created.json
  test "$(jq -r '.result | length' created.json)" = 5
  ok "bridge.get_ranked_posts returns the newest posts"

  # a post paid out long ago reads as on the public node (fields a newer indexer adds are left out;
  # a vote or a reply made today would show on both)
  post='{"author":"greenmaster","permlink":"guadalajara-4729b5a5"}'
  pick='.result | {author, permlink, title, created, category, depth, payout, payout_at, is_paidout, net_rshares, author_payout_value, curator_payout_value, pending_payout_value, max_accepted_payout, percent_pxs, children, votes: (.active_votes | length), body_length: (.body | length)}'
  rpc "$HERE" bridge.get_post "$post" | jq -S "$pick" > post-here.json
  rpc "$PUBLIC_NODE" bridge.get_post "$post" | jq -S "$pick" > post-public.json
  cat post-here.json
  diff post-public.json post-here.json
  ok "a settled post reads as on the public node (payout $(jq -r .payout post-here.json), $(jq -r .votes post-here.json) votes)"

  # Pixamind's own methods, when this setup runs Pixamind
  if grep -q '/pixamind:' <<<"$SOCIAL_IMAGE"; then
    rpc "$HERE" pixamind_api.get_info '{}' > info.json; jq -c '.result | {name, version, chain: .chain.name, context}' info.json
    test "$(jq -r .result.name info.json)" = pixamind
    test "$(jq -r .result.context.forking info.json)" = false
    ok "pixamind_api.get_info: Pixamind $(jq -r .result.version info.json), stage $(jq -r .result.context.stage info.json)"
    rpc "$HERE" pixamind_nft.list_market '{}' > market.json; jq -c .result market.json
    jq -e '.result | has("editions")' market.json > /dev/null
    ok "pixamind_nft.list_market answers through Jussi"
    rpc "$HERE" database_api.find_comments '{"comments":[["greenmaster","guadalajara-4729b5a5"]]}' > comments.json
    test "$(jq -r '.result.comments[0].author' comments.json)" = greenmaster
    ok "database_api.find_comments is answered by Pixamind"
    test "$(docker exec "$SYNC_C" psql "$DATABASE_URL" -At -c 'select count(*) from pixamind.projection_failures')" = 0
    ok "no step of Pixamind's own indexing failed"
  else
    echo "This setup runs Hivemind: Pixamind's methods are not asked."
  fi

  for c in "$NODE_C" "$HAF_C" "$SYNC_C" "$SOCIAL_C"; do
    test "$(docker inspect -f '{{.RestartCount}}' "$c")" = 0
  done
  ok "no service restarted ($NODE_C, $HAF_C, $SYNC_C, $SOCIAL_C)"
}

# The upgrade of the README: the compose file of the current checkout replaces the one the running
# containers were started from. The images are pulled while the old stack still serves, so that a
# pull that fails leaves it serving. `down --remove-orphans` also stops services that were renamed.
# The consensus node replays its block log; HAF's database and the social index are dropped and
# synced again.
cmd_upgrade() {
  cmd_describe
  docker compose pull
  docker compose down --remove-orphans
  HIVED_EXTRA_ARGS="--force-replay --exit-before-sync" docker compose run -T --rm --no-deps "$NODE" 2>&1 | tail -n 25
  sudo rm -rf "$HAF_DIR/haf_db_store" "$HAF_DIR/blockchain" "$HAF_DIR/logs" "$HAF_DIR/p2p"
  docker compose up -d
  docker compose ps -a
}

cmd_logs() {
  docker compose ps -a
  for s in $(docker compose config --services); do
    echo "::group::$s"
    docker compose logs --no-color --tail=60 "$s" 2>&1 | cut -c1-400
    echo "::endgroup::"
  done
}

case "${1:-}" in
  describe|start|ask|upgrade|logs) "cmd_$1" ;;
  wait-nodes) cmd_wait_nodes ;;
  wait-social) cmd_wait_social ;;
  *) sed -n '2,16p' "$0"; exit 2 ;;
esac
