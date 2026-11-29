# Real-router scenarios (BIRD, GoBGP) for the routing state views (state.sql).
set -u
FAIL=0
DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib.sh"
cd "$DIR/../.."
R30="toIPv6('::ffff:10.0.0.30')"; R40="toIPv6('::ffff:10.0.0.40')"; R20="toIPv6('::ffff:10.0.0.20')"; R10="toIPv6('::ffff:10.0.0.10')"
bird() { docker exec integration-$1-1 birdc $2 $3 >/dev/null; }
state_rows() { q "SELECT router_addr, peer_addr, is_post_policy, prefix_addr, prefix_len, as_path, next_hop, stale FROM bmp.rib_current ORDER BY ALL FORMAT TSV"; }
state() { state_rows | cksum; }
check_views() {
  for r in $(q "SELECT DISTINCT router_addr FROM bmp.rib_current"); do
    a=$(q "SELECT count(), sum(cityHash64(peer_addr, prefix_addr, stale, refreshing)) FROM bmp.rib_current WHERE router_addr = toIPv6('$r')")
    b=$(q "SELECT count(), sum(cityHash64(peer_addr, prefix_addr, stale, refreshing)) FROM bmp.rib_router(router = '$r', peer = '::')")
    [ "$a" = "$b" ] || { echo "  FAIL  rib_router disagrees for $r: [$a] vs [$b]"; FAIL=1; }
  done
  local H="count(), sum(cityHash64(router_addr, peer_addr, prefix_addr, stale, refreshing))"
  for p in $(q "SELECT DISTINCT concat(toString(prefix_addr), '|', toString(prefix_len)) FROM bmp.rib_current"); do
    a=$(q "SELECT $H FROM bmp.rib_current WHERE prefix_addr = toIPv6('${p%|*}') AND prefix_len = ${p#*|}")
    b=$(q "SELECT $H FROM bmp.rib_prefix(prefix = '${p%|*}', len = ${p#*|})")
    [ "$a" = "$b" ] || { echo "  FAIL  rib_prefix disagrees for $p: [$a] vs [$b]"; FAIL=1; }
  done
  for s in $(q "SELECT DISTINCT source_asn FROM bmp.rib_current"); do
    a=$(q "SELECT $H FROM bmp.rib_current WHERE source_asn = $s")
    b=$(q "SELECT $H FROM bmp.rib_source_asn(asn = $s)")
    [ "$a" = "$b" ] || { echo "  FAIL  rib_source_asn disagrees for $s: [$a] vs [$b]"; FAIL=1; }
  done
}
# The logs expire: the state only depends on bmp.rib and the lifecycle tables
expire() {
  check_views
  local before; before=$(state)
  for t in updates peer_events sessions end_of_ribs; do q "ALTER TABLE bmp.$t DELETE WHERE time_inserted_ns < now64(9) SETTINGS mutations_sync = 2"; done
  [ "$(state)" = "$before" ] && echo "  logs expired: state unchanged ok" || { echo "  FAIL  EXPIRE CHANGED STATE"; FAIL=1; snap "after expire"; }
}
ok() { "$@" || { FAIL=1; return 1; }; }
# After a Risotto restart: wait for the new collector run (started after $1) and for
# both BIRD routers to have a session in it. Until then the state still shows the
# previous run, which can already match the expected counts.
new_run() {
  local run="(SELECT argMax(collector_id, started_ns) FROM bmp.rib_collector_runs)"
  ok wait_for "SELECT max(started_ns) > '$1' FROM bmp.rib_collector_runs" &&
  ok wait_for "SELECT uniqExact(router_addr) = 2 FROM bmp.rib_router_sessions WHERE collector_id = $run"
}

# The BIRD routes, exactly: each router sees the other's static routes over the Uplink
# BGP session, pre- and post-policy (bird30 tags its routes with (65030,41) on export)
BIRD_ROUTES="
10.0.0.30 10.0.0.40 65040 pre 172.16.40.0/24 [65040] 10.0.0.40 IGP [] current
10.0.0.30 10.0.0.40 65040 post 172.16.40.0/24 [65040] 10.0.0.40 IGP [] current
10.0.0.30 10.0.0.40 65040 pre fd49:3040:beef::/48 [65040] v6 IGP [] current
10.0.0.30 10.0.0.40 65040 post fd49:3040:beef::/48 [65040] v6 IGP [] current
10.0.0.40 10.0.0.30 65030 pre 172.16.10.0/24 [65030] 10.0.0.30 IGP [(65030,41)] current
10.0.0.40 10.0.0.30 65030 post 172.16.10.0/24 [65030] 10.0.0.30 IGP [(65030,41)] current
10.0.0.40 10.0.0.30 65030 pre fd49:3040:cafe::/48 [65030] v6 IGP [(65030,41)] current
10.0.0.40 10.0.0.30 65030 post fd49:3040:cafe::/48 [65030] v6 IGP [(65030,41)] current"
# The same routes in the Route Monitoring log
BIRD_LOG() { echo "$BIRD_ROUTES" | awk -v k="$1" 'NF { print $1, $2, $4, $5, k, (k == "withdraw" ? "[]" : $6) }'; }

wait_for "SELECT count() = 8 FROM bmp.rib_current"; snap "S0 baseline"
ok expect_lines "baseline routes" 'rib_rows' "$BIRD_ROUTES"
expire

echo "### S1 announce/withdraw on GoBGP"
t0=$(now)
docker exec integration-gobgp10-1 gobgp global rib add 172.16.10.0/24 -a ipv4 >/dev/null
ok wait_for "SELECT count() = 4 FROM bmp.rib_current WHERE router_addr IN ($R10, $R20)" && echo "announce: ok"
# GoBGP also reports its Loc-RIB (RFC 9069): gobgp10 has the route as a local one
# (no BGP neighbor sent it), gobgp20 as its best path, learned from gobgp10
GOBGP_ROUTES="
10.0.0.10 0.0.0.0 65010 loc-rib 172.16.10.0/24 [] 0.0.0.0 INCOMPLETE [] current
10.0.0.20 10.0.0.10 65010 pre 172.16.10.0/24 [65010] 10.0.0.10 INCOMPLETE [] current
10.0.0.20 10.0.0.10 65010 post 172.16.10.0/24 [65010] 10.0.0.10 INCOMPLETE [] current
10.0.0.20 0.0.0.0 65020 loc-rib 172.16.10.0/24 [65010] 10.0.0.10 INCOMPLETE [] current"
ok expect_lines "announced route" 'rib_rows "router_addr IN ($R10, $R20)"' "$GOBGP_ROUTES"
ok expect_lines "BIRD routes untouched" 'rib_rows "router_addr NOT IN ($R10, $R20)"' "$BIRD_ROUTES"
ok expect_lines "announcement logged" 'log_rows "$t0"' "
10.0.0.10 0.0.0.0 loc-rib 172.16.10.0/24 announce []
10.0.0.20 10.0.0.10 pre 172.16.10.0/24 announce [65010]
10.0.0.20 10.0.0.10 post 172.16.10.0/24 announce [65010]
10.0.0.20 0.0.0.0 loc-rib 172.16.10.0/24 announce [65010]"
expire
t0=$(now)
docker exec integration-gobgp10-1 gobgp global rib del 172.16.10.0/24 -a ipv4 >/dev/null
ok wait_for "SELECT count() = 0 FROM bmp.rib_current WHERE router_addr IN ($R10, $R20)" && echo "withdraw: ok"
ok expect_lines "withdrawal logged" 'log_rows "$t0"' "
10.0.0.10 0.0.0.0 loc-rib 172.16.10.0/24 withdraw []
10.0.0.20 10.0.0.10 pre 172.16.10.0/24 withdraw []
10.0.0.20 10.0.0.10 post 172.16.10.0/24 withdraw []
10.0.0.20 0.0.0.0 loc-rib 172.16.10.0/24 withdraw []"

echo "### S2 BGP peer down/up"
t0=$(now)
bird bird30 disable Uplink
ok wait_for "SELECT count() = 0 FROM bmp.rib_current WHERE router_addr IN ($R30, $R40)" && echo "peer down withdraws: ok"
# BIRD withdraws the routes, then reports the Peer Down, on both sides
ok expect_lines "withdrawals logged" 'log_rows "$t0"' "$(BIRD_LOG withdraw)"
ok expect_lines "Peer Down logged" 'peer_rows "$t0"' "
10.0.0.30 10.0.0.40 65040 down
10.0.0.40 10.0.0.30 65030 down"
expire
t0=$(now)
bird bird30 enable Uplink
ok wait_for "SELECT count() = 8 FROM bmp.rib_current" && echo "peer up restores: ok"
ok expect_lines "routes restored" 'rib_rows' "$BIRD_ROUTES"
ok expect_lines "announcements logged" 'log_rows "$t0"' "$(BIRD_LOG announce)"
ok expect_lines "Peer Up logged" 'peer_rows "$t0"' "
10.0.0.30 10.0.0.40 65040 up
10.0.0.40 10.0.0.30 65030 up"
expire

echo "### S3 router closes BMP session"
bird bird30 disable bmp1
ok wait_for "SELECT count() = 4 AND min(stale) FROM bmp.rib_current WHERE router_addr = $R30" && echo "kept and stale: ok"
expire

echo "### S4 peer down while unobserved, then reconnect"
bird bird30 disable Uplink
ok wait_for "SELECT count() = 0 FROM bmp.rib_current WHERE router_addr = $R40" && echo "observed side withdrawn: ok"
bird bird30 enable bmp1
ok wait_for "SELECT count() = 0 FROM bmp.rib_current WHERE router_addr = $R30" && echo "superseded by new session: ok"
bird bird30 enable Uplink
ok wait_for "SELECT count() = 8 AND max(stale) = 0 FROM bmp.rib_current" && echo "restored: ok"
expire

echo "### S5 router crash"
docker kill integration-bird40-1 >/dev/null
ok wait_for "SELECT count() = 4 AND min(stale) FROM bmp.rib_current WHERE router_addr = $R40" && echo "kept and stale: ok"
expire
docker start integration-bird40-1 >/dev/null
ok wait_for "SELECT count() = 8 AND max(stale) = 0 FROM bmp.rib_current" && echo "restored: ok"

docker exec integration-gobgp10-1 gobgp global rib add 172.16.10.0/24 -a ipv4 >/dev/null
ok wait_for "SELECT count() = 12 AND max(stale) = 0 FROM bmp.rib_current"
expire

echo "### S6 Risotto graceful restart"
t0=$(now)
docker compose restart risotto >/dev/null 2>&1
new_run "$t0"
ok wait_for "SELECT countIf(NOT stale) = 8 AND countIf(stale) = 4 FROM bmp.rib_current" && echo "BIRD current, GoBGP stale: ok"
expire

echo "### S7 Risotto crash"
t0=$(now)
docker kill integration-risotto-1 >/dev/null; docker start integration-risotto-1 >/dev/null
new_run "$t0"
ok wait_for "SELECT countIf(NOT stale) = 8 AND countIf(stale) = 4 FROM bmp.rib_current" && echo "BIRD current, GoBGP stale: ok"
expire

echo "### S8 TCP probe from a router address (no BMP message): state unchanged"
# A port scan, a monitoring check or a reachability test opens a TCP connection
# from the router's address without sending BMP: it must not become a session
before=$(state_rows)
t0=$(q "SELECT toString(now64(9))")
docker exec integration-bird30-1 bash -c 'exec 3<>/dev/tcp/10.0.0.99/4000; exec 3>&-'
sleep 15   # beyond the flush interval of the Kafka engine
# The probe would show up as a (synthetic) Termination of the router
probe=$(q "SELECT count() FROM bmp.sessions WHERE router_addr = $R30 AND event = 'termination' AND time_received_ns >= '$t0'")
[ "$probe" = 0 ] && echo "  no session recorded for the probe: ok" || { echo "  FAIL  probe recorded as a session ($probe Terminations)"; FAIL=1; }
ok expect_lines "state unchanged" 'state_rows' "$before"

echo "### S9 session renewal every ~20 s: no dip, no change"
RISOTTO_SESSION_MAX_AGE=20 RISOTTO_SESSION_MAX_AGE_JITTER=5 docker compose up -d risotto >/dev/null 2>&1
# Recreating Risotto is a collector restart: wait for the BIRD sessions of the new run
RUN="(SELECT argMax(collector_id, started_ns) FROM bmp.rib_collector_runs)"
ok wait_for "SELECT uniqExact(router_addr) = 2 FROM bmp.rib_router_sessions WHERE collector_id = $RUN"
# (compose may start the container twice): let the restart settle, then wait for the dump
sleep 20
ok wait_for "SELECT uniqExact(router_addr) = 2 FROM bmp.rib_router_sessions WHERE collector_id = $RUN"
ok wait_for "SELECT countIf(NOT stale) = 8 AND countIf(stale) = 4 AND countIf(refreshing) = 0 FROM bmp.rib_current"
expected=$(q "SELECT countIf(NOT stale), countIf(stale) FROM bmp.rib_current")
bad=0; n=0
start=$(date +%s)
while [ $(( $(date +%s) - start )) -lt 90 ]; do
  got=$(q "SELECT countIf(NOT stale), countIf(stale) FROM bmp.rib_current")
  n=$((n + 1)); [ "$got" = "$expected" ] || { bad=$((bad + 1)); echo "  sample differs: [$got]"; }
  sleep 1
done
renewals=$(q "SELECT count() FROM bmp.sessions WHERE has(information.value, 'session renewal')")
echo "  $renewals renewals, $n samples, $bad differing"
[ "$bad" = 0 ] && [ "$renewals" -ge 4 ] && echo "renewal without dip: ok" || { echo "  FAIL  renewal"; FAIL=1; }
check_views
q "SELECT 'rib partitions', uniqExact(partition), 'rows', sum(rows) FROM system.parts WHERE active AND database = 'bmp' AND table = 'rib' FORMAT TSV"

echo "### drops"
q "SELECT 'sessions with losses', count() FROM bmp.drops WHERE lost > 0 FORMAT TSV"
snap "final"
q "SELECT 'consumer exceptions', length(exceptions.text) FROM system.kafka_consumers"
[ $FAIL = 0 ] && echo "ALL PASSED" || echo "SOME FAILED"
exit $FAIL
