# Helpers shared by the state tests (sourced).
q() { docker exec integration-clickhouse-1 clickhouse-client --query "$1" 2>&1; }
# Wait until a ClickHouse query returns 1 (timeout 90s); on timeout, show the last answer and the state
wait_for() {
  local got
  for i in $(seq 1 30); do got=$(q "$1"); case "$got" in 1|true) return 0;; esac; sleep 3; done
  echo "TIMEOUT: $1"; echo "  last answer: $got" | head -3; snap "at timeout"; return 1
}
snap() {
  echo "--- $1"
  q "SELECT replaceOne(toString(router_addr),'::ffff:','') AS router, replaceOne(toString(peer_addr),'::ffff:','') AS peer,
       count() AS routes, max(stale) AS stale, max(refreshing) AS refreshing,
       arrayStringConcat(arraySort(groupUniqArray(concat(replaceOne(toString(prefix_addr),'::ffff:',''),'/',toString(prefix_len)))), ' ') AS prefixes
     FROM bmp.rib_current GROUP BY ALL ORDER BY ALL FORMAT PrettyCompactMonoBlock"
}
routes() { q "SELECT count() FROM bmp.rib_current WHERE router_addr = toIPv6('::ffff:$1')"; }
# Wait until the lines printed by a command ($2, evaluated) are the expected ones ($3),
# in any order (timeout 30s); on timeout, show the missing and unexpected lines
expect_lines() {
  local label=$1 got want i w g; want=$(printf '%s\n' "$3" | sed '/^$/d' | sort)
  for i in $(seq 1 10); do
    got=$(eval "$2" | sed '/^$/d' | sort)
    [ "$got" = "$want" ] && { echo "  ok    $label"; return 0; }
    sleep 3
  done
  w=$(mktemp); g=$(mktemp); echo "$want" > "$w"; echo "$got" > "$g"
  echo "  FAIL  $label"
  comm -23 "$w" "$g" | sed 's/^/    missing:    /'; comm -13 "$w" "$g" | sed 's/^/    unexpected: /'
  rm -f "$w" "$g"; return 1
}
# Address without the IPv4-mapped prefix
A="replaceOne(toString(%s),'::ffff:','')"
a() { printf "$A" "$1"; }
# The RIB of a route: Adj-RIB-In pre- or post-policy, or Loc-RIB (RFC 9069, peer type 3)
RIB="if(peer_type = 3, 'loc-rib', if(is_post_policy, 'post', 'pre'))"
# Routes of the state, one line each: router peer peer_asn pre|post|loc-rib prefix as_path next_hop origin communities
# (IPv6 next hops are Docker-assigned: only their presence is checked)
rib_rows() {
  q "SELECT concatWithSeparator(' ', $(a router_addr), $(a peer_addr), toString(peer_asn), $RIB,
       concat($(a prefix_addr), '/', toString(prefix_len)), toString(as_path),
       if(afi = 2, if(next_hop = toIPv6('::'), 'none', 'v6'), $(a next_hop)), origin, toString(communities), if(stale, 'stale', 'current'))
     FROM bmp.rib_current WHERE ${1:-1} FORMAT TSV"
}
# Route Monitoring rows logged since $1, one line each:
# router peer pre|post|loc-rib prefix announce|withdraw as_path
log_rows() {
  q "SELECT DISTINCT concatWithSeparator(' ', $(a router_addr), $(a peer_addr), $RIB,
       concat($(a prefix_addr), '/', toString(prefix_len)), if(announced, 'announce', 'withdraw'), toString(as_path))
     FROM bmp.updates WHERE time_received_ns >= '$1' AND ${2:-1} FORMAT TSV"
}
# Peer Up/Down events logged since $1, one line each: router peer peer_asn event
peer_rows() {
  q "SELECT DISTINCT concatWithSeparator(' ', $(a router_addr), $(a peer_addr), toString(peer_asn), toString(event))
     FROM bmp.peer_events WHERE time_received_ns >= '$1' AND ${2:-1} FORMAT TSV"
}
now() { q "SELECT toString(now64(9))"; }
