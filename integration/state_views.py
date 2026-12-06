# Generates state.sql (the routing state: the RIB table, the lifecycle tables and the
# views) from one template. Usage: python3 state_views.py <state.sql> [retention days]
#
# ClickHouse recomputes a CTE at each reference and only pushes constants into reads,
# hence the scalars and the single references.
import sys

KEY_R = ["peer_addr", "peer_distinguisher", "is_post_policy", "is_adj_rib_out",
         "prefix_addr", "prefix_len", "path_id"]
KEY = ["router_addr"] + KEY_R
TYPES = {
    "router_addr": "IPv6", "peer_addr": "IPv6", "peer_distinguisher": "UInt64", "is_post_policy": "Bool",
    "is_adj_rib_out": "Bool", "prefix_addr": "IPv6", "prefix_len": "UInt8", "path_id": "UInt32",
    "time_received_ns": "DateTime64(9)", "router_port": "UInt16", "peer_type": "UInt8", "peer_bgp_id": "IPv4",
    "peer_asn": "UInt32", "afi": "UInt16", "safi": "UInt8", "origin": "LowCardinality(String)",
    "as_path": "Array(UInt32)", "next_hop": "IPv6", "multi_exit_disc": "UInt32", "local_preference": "UInt32",
    "only_to_customer": "UInt32", "atomic_aggregate": "Bool", "aggregator_asn": "UInt32",
    "aggregator_bgp_id": "IPv4", "communities": "Array(Tuple(UInt32, UInt16))",
    "extended_communities": "Array(Tuple(UInt8, UInt8, String))",
    "large_communities": "Array(Tuple(UInt32, UInt32, UInt32))", "originator_id": "IPv4",
    "cluster_list": "Array(UInt32)",
}
COLS = ["time_received_ns", "router_port", "peer_type", "peer_bgp_id", "peer_asn", "afi", "safi", "origin",
        "as_path", "next_hop", "multi_exit_disc", "local_preference", "only_to_customer", "atomic_aggregate",
        "aggregator_asn", "aggregator_bgp_id", "communities", "extended_communities", "large_communities",
        "originator_id", "cluster_list"]
ATTRS = [c for c in COLS if c != "time_received_ns"]
OUT = ["session_id", "session_start_ns", "sequence", "stale", "refreshing"] + KEY + COLS
SOURCE_ASN = "if(empty(as_path), 0, as_path[-1])"
NIL = "toUUID('00000000-0000-0000-0000-000000000000')"
J = ", ".join


def coldefs(cols, indent="    "):
    return ",\n".join(f"{indent}{c:<20} {TYPES[c]}" for c in cols)


def version(ss, seq):
    """A version (session_start_ns, sequence) as one number: compared on every route."""
    return f"bitOr(bitShiftLeft(toUInt128(toUnixTimestamp64Nano({ss})), 64), toUInt128({seq}))"


def router_state(RF):
    """Latest session of each router (of RF): whether it ended, and when. A session ends
    with a Termination (real or synthetic), or when its collector restarted: a later run
    of the same collector (same name, other id) started after it."""
    return f"""SELECT s.router_addr AS router_addr, s.session_id AS latest_session_id,
                s.session_start_ns AS latest_session_ns, s.prev_renewed AS prev_renewed,
                -- Start of the session's collector run (of the session itself if unknown),
                -- then of the next run of the same collector (1970 if none)
                if(has(arrayMap(x -> x.1, r.runs), s.collector_id),
                   arrayFirst(x -> x.1 = s.collector_id, r.runs).2, s.session_start_ns) AS run_ns,
                arrayFirst(x -> x.1 != s.collector_id AND x.2 > run_ns, r.runs).2 AS restart_ns,
                -- A session ended for renewal is not stale while the router reconnects
                toBool((s.s_ended AND NOT (s.s_renewed AND s.s_end_ns > now64(9) - peer_up_grace))
                       OR restart_ns > toDateTime64(0, 9)) AS ended,
                if(s.s_ended, s.s_end_ns, restart_ns) AS ended_ns
            FROM (
                -- The latest session of each router, and whether the one before it was
                -- renewed by Risotto
                SELECT router_addr, argMax(session_id, ss) AS session_id, max(ss) AS session_start_ns,
                    argMax(cn, ss) AS collector_name, argMax(cid, ss) AS collector_id,
                    argMax(e, ss) AS s_ended, argMax(e_ns, ss) AS s_end_ns, argMax(rn, ss) AS s_renewed,
                    count() = 2 AND argMin(rn, ss) AS prev_renewed
                FROM (
                    SELECT router_addr, session_id, min(session_start_ns) AS ss,
                        any(collector_name) AS cn, any(collector_id) AS cid,
                        max(ended) AS e, min(ended_ns) AS e_ns, max(renewed) AS rn
                    FROM bmp.rib_router_sessions WHERE {RF}
                    GROUP BY router_addr, session_id
                    ORDER BY ss DESC LIMIT 2 BY router_addr
                )
                GROUP BY router_addr
            ) AS s
            LEFT JOIN (
                SELECT collector_name, arraySort(x -> x.2, groupArray((collector_id, started_ns))) AS runs
                FROM (SELECT collector_name, collector_id, min(started_ns) AS started_ns
                      FROM bmp.rib_collector_runs GROUP BY collector_name, collector_id)
                GROUP BY collector_name
            ) AS r ON s.collector_name = r.collector_name
            SETTINGS join_use_nulls = 0"""


def peer_ctx(RF, PK, PEER="true"):
    """One small row per peer that is up (of the routers RF): what the visibility of its
    routes depends on, from the lifecycle state tables."""
    return f"""peer_ctx AS (
        SELECT {PK} AS pk, ended,
            {version("pv.1", "pv.2")} AS peer_version,
            {version("last_down.1", "last_down.2")} AS last_down_version,
            pv.3 = latest_session_id AS in_latest_session,
            eor_since_up,
            -- The router's latest session is being dumped: a peer that came up in it has
            -- sent no End-of-RIB yet, or no peer came up in it yet, it started less than
            -- peer_up_grace ago and replaces a session renewed by Risotto (the router is
            -- re-sending its table). Applies to the peers without Peer Up in that session.
            pv.3 != latest_session_id
                AND (max(pv.3 = latest_session_id AND NOT eor_since_up) OVER (PARTITION BY router_addr)
                     OR (NOT max(pv.3 = latest_session_id) OVER (PARTITION BY router_addr)
                         AND prev_renewed AND NOT ended AND latest_session_ns > now64(9) - peer_up_grace)) AS dumping
        FROM (
            SELECT p.router_addr AS router_addr, p.peer_addr AS peer_addr, p.peer_distinguisher AS peer_distinguisher,
                greatest(p.last_up, p.last_down) AS pv, p.last_down AS last_down,
                e.last_eor > {version("pv.1", "pv.2")} AS eor_since_up,
                s.latest_session_id AS latest_session_id, s.latest_session_ns AS latest_session_ns,
                s.prev_renewed AS prev_renewed, s.ended AS ended
            FROM (
                SELECT router_addr, peer_addr, peer_distinguisher, max(last_up) AS last_up, max(last_down) AS last_down
                FROM bmp.rib_peer_state WHERE {RF}
                GROUP BY router_addr, peer_addr, peer_distinguisher
            ) AS p
            INNER JOIN ({router_state(RF)}) AS s ON p.router_addr = s.router_addr
            LEFT JOIN (
                SELECT router_addr, peer_addr, peer_distinguisher, max(version) AS last_eor
                FROM bmp.rib_peer_eors WHERE {RF}
                GROUP BY router_addr, peer_addr, peer_distinguisher
            ) AS e ON p.router_addr = e.router_addr AND p.peer_addr = e.peer_addr
                AND p.peer_distinguisher = e.peer_distinguisher
            -- Peers that are up, of routers whose session did not end too long ago
            WHERE p.last_up > p.last_down AND NOT (s.ended AND s.ended_ns < now64(9) - stale_retention)
        )
        WHERE {PEER}
    )"""


# Visibility of a route r (version r.version) from its peer's context c
VISIBLE = """-- Received after the peer's latest Peer Up, in the router's latest session
            r.version > c.peer_version AND c.in_latest_session AS current,
            current
            -- The router has a new session where the peer has no Peer Up yet: the route was
            -- current in its session, and the new session's dump is in progress
            OR (c.dumping AND r.version > c.peer_version)
            -- The peer came up again: the routes received before (and after its last Peer
            -- Down) stay until its first End-of-RIB
            OR (c.in_latest_session AND NOT c.eor_since_up
                AND r.version < c.peer_version AND r.version > c.last_down_version) AS visible"""

HEAD = """
    -- Routes of a session that ended longer ago than this are dropped
    toIntervalDay(7) AS stale_retention,
    -- A session renewed by Risotto keeps its routes (not stale) this long while the router
    -- reconnects, and so does its successor while it has no Peer Up yet
    toIntervalMinute(5) AS peer_up_grace,"""

ROW = ["version", "session_id", "session_start_ns", "sequence"]


def block_one(R):
    """CTEs for ONE router R, ending with `state`: its visible routes. The latest version
    of each route of its latest session (and of the previous one while the latest is
    being dumped), checked against its peer's context."""
    PEERP = "{peer:IPv6}"
    PEER = f"({PEERP} = toIPv6('::') OR peer_addr = {PEERP})"
    return f"""WITH{HEAD}
    -- The router's latest session, and the previous one while the latest is being
    -- dumped (a peer that came up in it has not sent its End-of-RIB yet, or none came up
    -- yet in its first minutes). Reading an extra session is safe: visibility decides.
    (SELECT max(session_start_ns) FROM bmp.rib_router_sessions WHERE router_addr = {R}) AS r_session,
    (SELECT max(session_start_ns) FROM bmp.rib_router_sessions WHERE router_addr = {R} AND session_start_ns < r_session) AS r_prev,
    (SELECT count() > 0 FROM bmp.rib_peer_state AS p
     LEFT JOIN (SELECT peer_addr, peer_distinguisher, max(version) AS v FROM bmp.rib_peer_eors
                WHERE router_addr = {R} GROUP BY ALL) AS e
       ON p.peer_addr = e.peer_addr AND p.peer_distinguisher = e.peer_distinguisher
     WHERE p.router_addr = {R} AND p.last_up.1 = r_session AND e.v < {version("p.last_up.1", "p.last_up.2")})
    OR (r_session > now64(9) - peer_up_grace
        AND (SELECT count() = 0 FROM bmp.rib_peer_state WHERE router_addr = {R} AND last_up.1 = r_session)) AS r_dumping,
    if(r_dumping, r_prev, r_session) AS from_session,
    {peer_ctx(f"router_addr = {R}", "cityHash64(peer_addr, peer_distinguisher)", PEER)},
    state AS (
        SELECT r.session_id AS session_id, r.session_start_ns AS session_start_ns, r.sequence AS sequence,
            c.ended AS stale, toBool(NOT current) AS refreshing, {R} AS router_addr,
            {J(f"r.{c} AS {c}" for c in KEY_R + COLS)},
            {VISIBLE}
        FROM (
            -- Latest version of each route, withdrawals left out (FINAL)
            SELECT {J(ROW + KEY_R + COLS)}
            FROM bmp.rib FINAL
            WHERE router_addr = {R} AND session_start_ns >= from_session AND {PEER}
        ) AS r
        INNER JOIN peer_ctx AS c ON cityHash64(r.peer_addr, r.peer_distinguisher) = c.pk
        WHERE visible
    )"""


def block(RF="true", final=False):
    """CTEs for every router at once, with a route filter (RF), for lookups across
    routers (prefix, source AS): every version of the few matching routes (through the
    projections), the latest per route kept, then the visibility rules (which hide the
    routes of older sessions). Ends with `state`. With final (the whole state): the
    latest version of every route with FINAL, merged in key order and partition by
    partition instead of sorted in memory."""
    if final:
        latest = f"""SELECT {J(ROW + KEY + COLS)}, true AS announced
            FROM bmp.rib FINAL
            WHERE {RF}
            SETTINGS do_not_merge_across_partitions_select_final = 1"""
    else:
        latest = f"""SELECT {J(ROW + KEY + COLS)}, NOT is_deleted AS announced
            FROM bmp.rib
            WHERE {RF}
            ORDER BY {J(KEY)}, version DESC
            LIMIT 1 BY {J(KEY)}"""
    return f"""WITH{HEAD}
    {peer_ctx("true", "cityHash64(router_addr, peer_addr, peer_distinguisher)")},
    state AS (
        SELECT r.session_id AS session_id, r.session_start_ns AS session_start_ns, r.sequence AS sequence,
            c.ended AS stale, toBool(NOT current) AS refreshing,
            {J(f"r.{c} AS {c}" for c in KEY + COLS)},
            {VISIBLE}
        FROM (
            {latest}
        ) AS r
        INNER JOIN peer_ctx AS c ON cityHash64(r.router_addr, r.peer_addr, r.peer_distinguisher) = c.pk
        WHERE r.announced AND visible
    )"""


def out_select(extra=""):
    cols = ",\n    ".join(OUT + [f"{SOURCE_ASN} AS source_asn"])
    return f"SELECT\n    {cols}\nFROM state" + (f"\nWHERE {extra}" if extra else "")


def tables(retention):
    z = f"(toDateTime64(0, 9), toUInt64(0), {NIL})"
    return f"""-- Lifecycle state, kept up to date on insert by the materialized views below: the
-- views read it as is. One row per peer, session, collector run or (peer, RIB view,
-- family) once merged, read with GROUP BY: a few thousand rows for hundreds of routers.
-- No TTL: a peer can stay up for months after its Peer Up expired from the logs.
-- Last Peer Up and Peer Down of each peer, as versions (session start, sequence) and
-- the session they belong to
CREATE TABLE IF NOT EXISTS bmp.rib_peer_state
(
    router_addr          IPv6,
    peer_addr            IPv6,
    peer_distinguisher   UInt64,
    last_up              SimpleAggregateFunction(max, Tuple(DateTime64(9), UInt64, UUID)),
    last_down            SimpleAggregateFunction(max, Tuple(DateTime64(9), UInt64, UUID))
)
ENGINE = AggregatingMergeTree()
ORDER BY (router_addr, peer_addr, peer_distinguisher);

CREATE MATERIALIZED VIEW IF NOT EXISTS bmp.rib_peer_state_mv TO bmp.rib_peer_state AS
SELECT router_addr, peer_addr, peer_distinguisher,
    if(event = 'up', (session_start_ns, sequence, session_id), {z}) AS last_up,
    if(event = 'down', (session_start_ns, sequence, session_id), {z}) AS last_down
FROM bmp.peer_events;

-- Each BMP session of each router: its collector, whether and when it ended
CREATE TABLE IF NOT EXISTS bmp.rib_router_sessions
(
    router_addr          IPv6,
    session_id           UUID,
    session_start_ns     SimpleAggregateFunction(min, DateTime64(9)),
    collector_name       SimpleAggregateFunction(any, String),
    collector_id         SimpleAggregateFunction(any, UUID),
    ended                SimpleAggregateFunction(max, Bool),
    ended_ns             SimpleAggregateFunction(min, DateTime64(9)),
    -- Ended by Risotto for renewal: the router reconnects right away
    renewed              SimpleAggregateFunction(max, Bool)
)
ENGINE = AggregatingMergeTree()
ORDER BY (router_addr, session_id);

CREATE MATERIALIZED VIEW IF NOT EXISTS bmp.rib_router_sessions_mv TO bmp.rib_router_sessions AS
SELECT router_addr, session_id, session_start_ns, toString(collector_name) AS collector_name, collector_id,
    event = 'termination' AS ended,
    if(event = 'termination', time_received_ns, toDateTime64('2200-01-01', 9)) AS ended_ns,
    event = 'termination' AND has(information.value, 'session renewal') AS renewed
FROM bmp.sessions
WHERE event != 'collector_start';

-- Each run of each collector (a Risotto start): a new run of a collector ends the
-- sessions of its earlier runs, even without Termination (e.g. after a crash)
CREATE TABLE IF NOT EXISTS bmp.rib_collector_runs
(
    collector_name       String,
    collector_id         UUID,
    started_ns           SimpleAggregateFunction(min, DateTime64(9))
)
ENGINE = AggregatingMergeTree()
ORDER BY (collector_name, collector_id);

CREATE MATERIALIZED VIEW IF NOT EXISTS bmp.rib_collector_runs_mv TO bmp.rib_collector_runs AS
SELECT toString(collector_name) AS collector_name, collector_id, time_received_ns AS started_ns
FROM bmp.sessions
WHERE event = 'collector_start';

-- Latest End-of-RIB of each peer, per RIB view and address family
CREATE TABLE IF NOT EXISTS bmp.rib_peer_eors
(
    router_addr          IPv6,
    peer_addr            IPv6,
    peer_distinguisher   UInt64,
    is_post_policy       Bool,
    is_adj_rib_out       Bool,
    afi                  UInt16,
    safi                 UInt8,
    version              SimpleAggregateFunction(max, UInt128)
)
ENGINE = AggregatingMergeTree()
ORDER BY (router_addr, peer_addr, peer_distinguisher, is_post_policy, is_adj_rib_out, afi, safi);

CREATE MATERIALIZED VIEW IF NOT EXISTS bmp.rib_peer_eors_mv TO bmp.rib_peer_eors AS
SELECT router_addr, peer_addr, peer_distinguisher, is_post_policy, is_adj_rib_out, afi, safi,
    {version("session_start_ns", "sequence")} AS version
FROM bmp.end_of_ribs;

-- The latest version of each route: merges keep the latest version of each route
-- (withdrawals marked deleted), so the full table re-sent by each renewed session
-- replaces the previous one. Partitioned by router (16 buckets, never by time): every
-- version of a route is in the same partition, so the merges deduplicate it and stay
-- small. Parts are merged once they are an hour old even without new inserts, so the
-- table holds about one copy of each RIB (two in the hour after a renewal). The routes
-- of sessions that started {retention} days ago expire (row TTL): those of a router that
-- stopped reporting. Projections: every column sorted by prefix (lookups across
-- routers), and row positions by source AS.
CREATE TABLE IF NOT EXISTS bmp.rib
(
    -- Version of the route: its BMP session and its position in it, as one number
    version              UInt128,
    session_id           UUID,
    session_start_ns     DateTime64(9),
    sequence             UInt64,
    time_received_ns     DateTime64(9),
{coldefs(KEY + ATTRS)},
    -- Last AS of the AS path (0 if empty)
    source_asn           UInt32,
    is_deleted           UInt8,
    PROJECTION by_prefix (SELECT * ORDER BY prefix_addr, prefix_len),
    PROJECTION by_source_asn (SELECT _part_offset ORDER BY source_asn)
)
ENGINE = ReplacingMergeTree(version, is_deleted)
PARTITION BY cityHash64(router_addr) % 16
ORDER BY ({J(KEY)})
TTL toDateTime(session_start_ns) + INTERVAL {retention} DAY DELETE
SETTINGS deduplicate_merge_projection_mode = 'rebuild', min_age_to_force_merge_seconds = 3600;

CREATE MATERIALIZED VIEW IF NOT EXISTS bmp.rib_mv TO bmp.rib AS
SELECT {version("session_start_ns", "sequence")} AS version, session_id, session_start_ns, sequence,
    time_received_ns, {J(KEY + ATTRS)},
    {SOURCE_ASN} AS source_asn, toUInt8(NOT announced) AS is_deleted
FROM bmp.updates;"""


def header(retention):
    return f"""-- Routing state reconstructed from the BMP messages: the latest version of each
-- route, checked against the lifecycle of its peer, session and collector.
-- Generated by integration/state_views.py: edit the generator, not this file.
--
-- Semantics:
-- - A Peer Down withdraws all the routes of the peer (RFC 7854, section 4.9).
-- - The end of a BMP session is a loss of observability: the routes are kept,
--   flagged as stale. A session has ended when it has a Termination (real or
--   synthetic), or when its collector restarted (a later run of the same collector).
--   A session renewed by Risotto is not stale for the first 5 minutes after its end,
--   while the router reconnects.
--   Stale routes are dropped when their session ended more than 7 days ago.
-- - A route is current when it was received after its peer's latest Peer Up, in
--   its router's latest session.
-- - After a new Peer Up, the routes received before it stay visible, flagged as
--   refreshing, until the peer's first End-of-RIB: routes not re-sent by then were
--   withdrawn. A peer without Peer Up in its router's new session: until every peer
--   that came up in the new session sent an End-of-RIB (or, after a renewal and
--   while none came up, for the first 5 minutes of the session).
--
-- Storage:
-- - bmp.rib: latest version of each route, kept up to date on insert
--   (ReplacingMergeTree, partitioned by router), {retention} days of retention.
-- - Lifecycle state (bmp.rib_peer_state, bmp.rib_router_sessions,
--   bmp.rib_collector_runs, bmp.rib_peer_eors): small, kept up to date on insert, no TTL.
--
-- Requirement: Risotto renews every BMP session (--bmp-session-max-age plus its
-- jitter) well within {retention} - 7 days, so that the latest session of every router
-- holds its full table and its stale routes live 7 days. With the defaults: a daily
-- renewal and {retention} days."""


# Table and view comments (system.tables.comment): what a user browsing the public
# database sees first. bmp.rib especially: read directly, it looks like the current
# state but keeps the routes of downed peers and ended sessions.
TABLE_COMMENTS = {
    "rib": "Raw storage, NOT the current routing state: the latest version of every route "
           "received, including routes of peers that went down and of BMP sessions that ended. "
           "For current routes query bmp.rib_router, bmp.rib_prefix, bmp.rib_source_asn or "
           "bmp.rib_current.",
    "rib_peer_state": "Internal lifecycle state of the bmp.rib_* views: last Peer Up and Peer Down of each peer.",
    "rib_router_sessions": "Internal lifecycle state of the bmp.rib_* views: each BMP session of each router.",
    "rib_collector_runs": "Internal lifecycle state of the bmp.rib_* views: each run of each collector.",
    "rib_peer_eors": "Internal lifecycle state of the bmp.rib_* views: latest End-of-RIB of each peer.",
}
VIEW_COMMENTS = {
    "rib_router": "Current routes of one router: bmp.rib_router(router = '<addr>', peer = '::'). "
                  "Peer Down applied; stale (session ended) and refreshing routes flagged. "
                  "Pre- and post-policy rows: filter on is_post_policy.",
    "rib_prefix": "Current routes of one prefix on every router: bmp.rib_prefix(prefix = '<addr>', len = <n>). "
                  "Pre- and post-policy rows: filter on is_post_policy.",
    "rib_source_asn": "Current routes originated by one AS on every router: bmp.rib_source_asn(asn = <n>). "
                      "Pre- and post-policy rows: filter on is_post_policy.",
    "rib_current": "Current routes of every router (computes the whole state: prefer the "
                   "parameterized views). Pre- and post-policy rows: filter on is_post_policy.",
}


def sql_str(s):
    return "'" + s.replace("\\", "\\\\").replace("'", "\\'") + "'"


def comments():
    # ALTER, not COMMENT clauses: CREATE TABLE IF NOT EXISTS leaves an existing table as
    # is, and a COMMENT after a view's final `FROM state` parses as the table's alias.
    # Last in the file, since CREATE OR REPLACE VIEW resets a view's comment.
    return "-- Comments shown in system.tables (idempotent)\n" + "\n".join(
        f"ALTER TABLE bmp.{t} MODIFY COMMENT {sql_str(c)};"
        for t, c in {**TABLE_COMMENTS, **VIEW_COMMENTS}.items())


def generate(retention="9"):
    return "\n\n".join([
        header(retention),
        tables(retention),
        "-- Current routes of one router: SELECT ... FROM bmp.rib_router(router = '::ffff:192.0.2.1', peer = '::')\n"
        "-- (peer = '::' for all its peers, or one peer's address to read only that peer's routes)\n"
        f"CREATE OR REPLACE VIEW bmp.rib_router AS\n{block_one('{router:IPv6}')}\n{out_select()};",
        "-- Current routes of one prefix on every router: SELECT ... FROM bmp.rib_prefix(prefix = '::ffff:1.0.4.0', len = 24)\n"
        "CREATE OR REPLACE VIEW bmp.rib_prefix AS\n"
        + block("prefix_addr = {prefix:IPv6} AND prefix_len = {len:UInt8}")
        + f"\n{out_select()};",
        "-- Current routes originated by one AS, on every router: SELECT ... FROM bmp.rib_source_asn(asn = 13335)\n"
        "-- (add WHERE router_addr = ... for one router). Withdrawals carry no AS path: every\n"
        "-- version of the prefixes the AS announced is read\n"
        "CREATE OR REPLACE VIEW bmp.rib_source_asn AS\n"
        + block("(prefix_addr, prefix_len) IN (SELECT prefix_addr, prefix_len FROM bmp.rib WHERE source_asn = {asn:UInt32})")
        + "\n" + out_select("source_asn = {asn:UInt32}") + ";",
        "-- Current routes of every router (ad-hoc use: computes the whole state)\n"
        f"CREATE OR REPLACE VIEW bmp.rib_current AS\n{block(final=True)}\n{out_select()};",
        comments(),
    ])


if __name__ == "__main__":
    open(sys.argv[1], "w").write(generate(*sys.argv[2:]) + "\n")
