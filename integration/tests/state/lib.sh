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
