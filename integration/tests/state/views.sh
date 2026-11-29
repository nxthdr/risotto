# Deterministic tests of the routing state views (state.sql), with hand-crafted
# events for fake routers.
set -u
q() { docker exec integration-clickhouse-1 clickhouse-client --query "$1" 2>&1; }
FAIL=0
for i in $(seq 1 40); do [ "$(q "SELECT count() > 0 FROM bmp.sessions WHERE event = 'collector_start'")" = "1" ] && break; sleep 3; done
# The fake sessions belong to the running collector run
CID="toUUID('$(q "SELECT argMax(collector_id, time_received_ns) FROM bmp.sessions WHERE event = 'collector_start' AND collector_name = 'risotto'")')"
S1="'$(q "SELECT toString(now64(9) - INTERVAL 60 SECOND)")'"
S2="'$(q "SELECT toString(now64(9) - INTERVAL 30 SECOND)")'"
# Session id of a (router, session start): deterministic
sid() { echo "toUUID(UUIDNumToString(sipHash128('$1', toString($2))))"; }
C="collector_name, collector_id"
# collector fields: ${CN:-risotto} and ${COLL:-$CID} (not CI: GitHub Actions sets CI=true)
cv() { echo "'${CN:-risotto}', ${COLL:-$CID}"; }
ses()   { q "INSERT INTO bmp.sessions (date, time_inserted_ns, time_received_ns, session_start_ns, session_id, $C, sequence, router_addr, event, synthetic, information) VALUES (today(), now64(9), ${4:-now64(9)}, $2, $(sid $1 "$2"), $(cv), $3, '$1', '${5:-initiation}', false, [(0, '${6:-}')])"; }
term()  { ses "$1" "$2" "$3" "$4" termination "${5:-}"; }
peer()  { q "INSERT INTO bmp.peer_events (date, time_inserted_ns, time_received_ns, session_start_ns, session_id, $C, sequence, router_addr, peer_addr, event) VALUES (today(), now64(9), now64(9), $2, $(sid $1 "$2"), $(cv), $3, '$1', '$4', '$5')"; }
route() { q "INSERT INTO bmp.updates (date, time_inserted_ns, time_received_ns, session_start_ns, session_id, $C, sequence, router_addr, peer_addr, is_post_policy, prefix_addr, prefix_len, afi, safi, announced) VALUES (today(), now64(9), now64(9), $2, $(sid $1 "$2"), $(cv), $3, '$1', '$4', true, '$5', 24, 1, 1, ${6:-true})"; }
eor()   { q "INSERT INTO bmp.end_of_ribs (date, time_inserted_ns, time_received_ns, session_start_ns, session_id, $C, sequence, router_addr, peer_addr, is_post_policy, afi, safi) VALUES (today(), now64(9), now64(9), $2, $(sid $1 "$2"), $(cv), $3, '$1', '$4', true, 1, 1)"; }
run()   { q "INSERT INTO bmp.sessions (date, time_inserted_ns, time_received_ns, session_start_ns, $C, router_addr, event, synthetic) VALUES (today(), now64(9), $3, $3, '$1', $2, '::', 'collector_start', true)"; }
# Expect the visible routes of a router: "prefix:flag prefix:flag", flag c (current), r (refreshing), s (stale)
expect() {
  local got; got=$(q "SELECT arrayStringConcat(arraySort(groupArray(concat(replaceOne(toString(prefix_addr),'::ffff:',''), ':', if(stale, 's', if(refreshing, 'r', 'c'))))), ' ') FROM bmp.rib_current WHERE router_addr = toIPv6('$1')")
  if [ "$got" = "$2" ]; then echo "  ok    $3: [$got]"; else echo "  FAIL  $3: expected [$2] got [$got]"; FAIL=1; fi
  local one; one=$(q "SELECT arrayStringConcat(arraySort(groupArray(concat(replaceOne(toString(prefix_addr),'::ffff:',''), ':', if(stale, 's', if(refreshing, 'r', 'c'))))), ' ') FROM bmp.rib_router(router = '$1', peer = '::')")
  if [ "$one" != "$got" ]; then echo "  FAIL  rib_router disagrees: [$one]"; FAIL=1; fi
  check_dims
}
check_dims() {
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
STATE="SELECT groupArray((router_addr, prefix_addr, stale, refreshing)) FROM (SELECT * FROM bmp.rib_current ORDER BY ALL)"
# The logs expire (7 days): the state only depends on bmp.rib and the lifecycle tables
expire_logs() {
  local before; before=$(q "$STATE")
  for t in updates peer_events sessions end_of_ribs; do q "ALTER TABLE bmp.$t DELETE WHERE router_addr IN ($1) SETTINGS mutations_sync = 2"; done
  if [ "$before" = "$(q "$STATE")" ]; then echo "  ok    logs expired: state unchanged"; else echo "  FAIL  expiring the logs changed the state"; FAIL=1; fi
}
R1=::ffff:192.0.2.1; R2=::ffff:192.0.2.2; R3=::ffff:192.0.2.3
P1=::ffff:198.51.100.1; P2=::ffff:198.51.100.2

echo "### T1 router reconnect bridged by End-of-RIB"
ses $R1 "$S1" 0; peer $R1 "$S1" 1 $P1 up; route $R1 "$S1" 2 $P1 10.0.1.0; route $R1 "$S1" 3 $P1 10.0.2.0; eor $R1 "$S1" 4 $P1
peer $R1 "$S1" 5 $P2 up; route $R1 "$S1" 6 $P2 10.0.3.0; eor $R1 "$S1" 7 $P2
expect $R1 "10.0.1.0:c 10.0.2.0:c 10.0.3.0:c" "session 1 complete"
ses $R1 "$S2" 0
expect $R1 "" "new session, no Peer Up yet, previous not renewed: accepted dip until the first Peer Up"
peer $R1 "$S2" 1 $P1 up
expect $R1 "10.0.1.0:r 10.0.2.0:r 10.0.3.0:r" "P1 up in new session: all refreshing"
expire_logs "toIPv6('$R1')"
route $R1 "$S2" 2 $P1 10.0.1.0
expect $R1 "10.0.1.0:c 10.0.2.0:r 10.0.3.0:r" "P1 re-sends 10.0.1.0"
eor $R1 "$S2" 3 $P1
expect $R1 "10.0.1.0:c" "P1 End-of-RIB: 10.0.2.0 withdrawn while unobserved, P2 did not come back"

echo "### T2 peer down then up: old routes not brought back"
ses $R2 "$S1" 0; peer $R2 "$S1" 1 $P1 up; route $R2 "$S1" 2 $P1 10.0.1.0; eor $R2 "$S1" 3 $P1
peer $R2 "$S1" 4 $P1 down
expect $R2 "" "Peer Down withdraws"
peer $R2 "$S1" 5 $P1 up
expect $R2 "" "Peer Up again: routes withdrawn by the Peer Down stay withdrawn"
route $R2 "$S1" 6 $P1 10.0.1.0
expect $R2 "10.0.1.0:c" "re-announced"
route $R2 "$S1" 7 $P1 10.0.1.0 false
expect $R2 "" "withdrawn"

echo "### T3 stale routes expire 7 days after their session ended"
SO="'$(q "SELECT toString(now64(9) - INTERVAL 8 DAY - INTERVAL 12 HOUR)")'"
R4=::ffff:192.0.2.4
for r in $R3 $R4; do
  ses $r "$SO" 0 "$SO"; peer $r "$SO" 1 $P1 up; route $r "$SO" 2 $P1 10.0.1.0; eor $r "$SO" 3 $P1
done
term $R3 "$SO" 4 "now64(9) - INTERVAL 6 DAY" "session renewal"
term $R4 "$SO" 4 "now64(9) - INTERVAL 8 DAY" "session renewal"
expect $R3 "10.0.1.0:s" "ended 6 days ago: stale"
expect $R4 "" "ended 8 days ago: dropped"
expire_logs "toIPv6('$R3'), toIPv6('$R4')"

echo "### T4 routers sharing a peer address"
R5=::ffff:192.0.2.5; R6=::ffff:192.0.2.6
ses $R5 "$S1" 0; peer $R5 "$S1" 1 $P1 up; route $R5 "$S1" 2 $P1 10.0.5.0; eor $R5 "$S1" 3 $P1
ses $R6 "$S1" 0; peer $R6 "$S1" 1 $P1 up; route $R6 "$S1" 2 $P1 10.0.6.0; eor $R6 "$S1" 3 $P1
expect $R5 "10.0.5.0:c" "only its own routes (peer shared with another router)"
expect $R6 "10.0.6.0:c" "only its own routes (peer shared with another router)"

echo "### T5 collector restarts end the sessions of their own earlier runs only"
R7=::ffff:192.0.2.7; R8=::ffff:192.0.2.8
A="toUUID('01900000-0000-7000-8000-00000000000a')"; B="toUUID('01900000-0000-7000-8000-00000000000b')"
run c7 "$A" "now64(9) - INTERVAL 120 SECOND"
CN=c7 COLL=$A ses $R7 "$S1" 0; CN=c7 COLL=$A peer $R7 "$S1" 1 $P1 up; CN=c7 COLL=$A route $R7 "$S1" 2 $P1 10.0.7.0; CN=c7 COLL=$A eor $R7 "$S1" 3 $P1
# R8: a session of a run whose start was not recorded
CN=c8 COLL=$A ses $R8 "$S1" 0; CN=c8 COLL=$A peer $R8 "$S1" 1 $P1 up; CN=c8 COLL=$A route $R8 "$S1" 2 $P1 10.0.8.0; CN=c8 COLL=$A eor $R8 "$S1" 3 $P1
run other "$B" "now64(9)"
expect $R7 "10.0.7.0:c" "another collector started: still current"
expect $R5 "10.0.5.0:c" "another collector started: risotto's sessions still current"
run c7 "$B" "now64(9)"
expect $R7 "10.0.7.0:s" "its collector restarted: stale"
run c8 "$B" "now64(9)"
expect $R8 "10.0.8.0:s" "its collector restarted (earlier run unknown): stale"
# sh keeps assignments made before a function call: back to the running collector
unset CN COLL

echo "### T6 session renewal: the new session re-sends the table, the old one can expire"
R9=::ffff:192.0.2.9
# Fresh times: the renewal grace counts from now
N1="'$(q "SELECT toString(now64(9) - INTERVAL 20 SECOND)")'"
ses $R9 "$N1" 0; peer $R9 "$N1" 1 $P1 up; route $R9 "$N1" 2 $P1 10.0.1.0; route $R9 "$N1" 3 $P1 10.0.2.0; eor $R9 "$N1" 4 $P1
peer $R9 "$N1" 5 $P2 up; route $R9 "$N1" 6 $P2 10.0.3.0; eor $R9 "$N1" 7 $P2
term $R9 "$N1" 8 "now64(9)" "session renewal"
expect $R9 "10.0.1.0:c 10.0.2.0:c 10.0.3.0:c" "renewal Termination: still current while the router reconnects"
N2="'$(q "SELECT toString(now64(9))")'"
ses $R9 "$N2" 0
expect $R9 "10.0.1.0:r 10.0.2.0:r 10.0.3.0:r" "new session: refreshing"
peer $R9 "$N2" 1 $P1 up; peer $R9 "$N2" 2 $P2 up
route $R9 "$N2" 3 $P1 10.0.1.0; eor $R9 "$N2" 4 $P1
expect $R9 "10.0.1.0:c 10.0.3.0:r" "P1 re-sent its table (10.0.2.0 gone), P2 still dumping"
route $R9 "$N2" 5 $P2 10.0.3.0; eor $R9 "$N2" 6 $P2
expect $R9 "10.0.1.0:c 10.0.3.0:c" "dump complete"
before=$(q "$STATE")
q "ALTER TABLE bmp.rib DELETE WHERE router_addr = toIPv6('$R9') AND session_start_ns = $N1 SETTINGS mutations_sync = 2"
[ "$before" = "$(q "$STATE")" ] && echo "  ok    previous session expired: state unchanged" || { echo "  FAIL  expiring the previous session changed the state"; FAIL=1; }

echo "### T7 a router that does not come back after its renewal turns stale"
R10=::ffff:192.0.2.10
ses $R10 "$S1" 0; peer $R10 "$S1" 1 $P1 up; route $R10 "$S1" 2 $P1 10.0.1.0; eor $R10 "$S1" 3 $P1
term $R10 "$S1" 4 "now64(9) - INTERVAL 6 MINUTE" "session renewal"
expect $R10 "10.0.1.0:s" "renewed 6 minutes ago, no new session: stale"

echo "### drops"
q "SELECT 'sessions with losses (fake sessions are complete):', count() FROM bmp.drops WHERE lost > 0 FORMAT TSV"
[ $FAIL = 0 ] && echo "ALL PASSED" || echo "SOME FAILED"
exit $FAIL
