#!/bin/sh
# Routing state tests (state.sql), each on a fresh integration stack:
# - views.sh: deterministic cases with hand-crafted events for fake routers (T1-T7);
# - scenarios.sh: real BIRD and GoBGP routers (S0-S9: route changes, peer and session
#   loss, router crash, Risotto restart and crash, TCP probe, session renewal without dip).
# Usage: tests/state/run.sh [views|scenarios]   (both by default)
# NO_BUILD=1 uses an existing integration-risotto image instead of building it (CI).
set -u
DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib.sh"
cd "$DIR/../.."
status=0
for t in ${1:-views scenarios}; do
  echo "=== $t"
  docker compose down -v >/dev/null 2>&1
  docker compose up -d $([ -n "${NO_BUILD:-}" ] || echo --build) >/dev/null 2>&1 || { echo "compose up failed"; exit 1; }
  # Wait for the schema, then for the routers' first table dumps
  wait_for "SELECT count() > 0 FROM system.tables WHERE database = 'bmp' AND name = 'rib_current'" >/dev/null || exit 1
  sleep 20
  sh "$DIR/$t.sh" || status=1
done
docker compose down -v >/dev/null 2>&1
[ $status = 0 ] && echo "=== ALL TESTS PASSED" || echo "=== SOME TESTS FAILED"
exit $status
