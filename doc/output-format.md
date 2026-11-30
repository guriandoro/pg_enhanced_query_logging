# Output Format

[Back to README](../README.md)

The log format is designed to be parsed by `pt-query-digest --type slowlog`. Every entry follows the MySQL slow query log structure with `# Key: Value` header lines.

## Minimal Verbosity

The core fields required by pt-query-digest, emitted at all verbosity levels:

```
# Time: 2026-02-27T14:30:00.123456+01:00
# User@Host: alice[alice] @ 192.168.1.10 []
# Query_time: 0.523411  Lock_time: 0.000000  Rows_sent: 42  Rows_examined: 15000
SET timestamp=1772147400;
SELECT * FROM orders WHERE status = 'pending';
```

## Standard Verbosity

Adds connection metadata:

```
# Time: 2026-02-27T14:30:00.123456+01:00
# User@Host: alice[alice] @ 192.168.1.10 []
# Thread_id: 12345  Schema: mydb.public
# Bytes_sent: 4096
# Query_id: -6432758210044805760
# Query_time: 0.523411  Lock_time: 0.000000  Rows_sent: 42  Rows_examined: 15000
# Rows_affected: 0
SET timestamp=1772147400;
SELECT * FROM orders WHERE status = 'pending';
```

## Full Verbosity

Adds buffer, WAL, JIT, plan quality, and memory metrics:

```
# Time: 2026-02-27T14:30:00.123456+01:00
# User@Host: alice[alice] @ 192.168.1.10 []
# Thread_id: 12345  Schema: mydb.public
# Bytes_sent: 4096
# Query_id: -6432758210044805760
# Query_time: 0.523411  Lock_time: 0.000000  Rows_sent: 42  Rows_examined: 15000
# Rows_affected: 0
# Shared_blks_hit: 128  Shared_blks_read: 42  Shared_blks_dirtied: 0  Shared_blks_written: 0
# Local_blks_hit: 0  Local_blks_read: 0  Local_blks_dirtied: 0  Local_blks_written: 0
# Temp_blks_read: 0  Temp_blks_written: 0
# Shared_blk_read_time: 0.001234  Shared_blk_write_time: 0.000000
# WAL_records: 0  WAL_bytes: 0  WAL_fpi: 0
# Plan_time: 0.002100
# Full_scan: Yes  Tmp_table: No  Tmp_table_on_disk: No  Filesort: No  Filesort_on_disk: No
# Mem_allocated: 32768
SET timestamp=1772147400;
SELECT * FROM orders WHERE status = 'pending';
```

## Parameters and Plan

With `peql.log_parameter_values = on` and `peql.log_query_plan = on`, the
bind parameter values and the `EXPLAIN ANALYZE` output are written in the
entry's header, after all other `#` lines and just before `SET timestamp=`:

```
# Time: 2026-02-27T14:30:00.123456+01:00
# User@Host: alice[alice] @ 192.168.1.10 []
# Query_time: 0.523411  Lock_time: 0.000000  Rows_sent: 42  Rows_examined: 15000
# explain: Parameters: $1 = 'pending', $2 = NULL, $3 = '2026-01-01 00:00:00+00', $4 = '{"a": 1, "b": "x y"}'
# Plan:
# explain: Seq Scan on orders  (cost=0.00..1350.00 rows=512 width=48) (actual time=0.015..0.890 rows=42 loops=1)
# explain:   Filter: ((status = $1) OR (note = $2) OR (created > $3) OR (doc = $4))
SET timestamp=1772147400;
SELECT * FROM orders WHERE status = $1 OR note = $2 OR created > $3 OR doc = $4;
```

- All bind parameters are on one line that starts with
  `# explain: Parameters: `, followed by `$1 = ...`, `$2 = ...`, separated
  by `, `. Each value is the type's text output in single quotes, or `NULL`.
  The line starts with `# explain: ` so that slow-log parsers skip it, the
  same way they skip plan lines: pmm-agent's parser (PMM 3.9 and later) and
  go-mysql drop any line that starts with `# explain:`, and pt-query-digest
  ignores it (the lowercase name is not a `# Key: Value` field). So a value
  can keep its spaces and `:` (timestamps, JSON, free text) without any of
  its words being read as a metric. Only escaping that keeps the value on
  one line is applied (see [Escaping](#escaping-of-user-controlled-text)).
  The parameters line, if any, always comes before `# Plan:`; to read the
  values, take the first `# explain: Parameters: ` line before `# Plan:`
  (a plan line can hold any text, including `Parameters:`).
- `# Plan:` opens the plan. Each line of the EXPLAIN output, in any
  `peql.log_query_plan_format`, follows as a `# explain: ` line. This is the
  prefix MariaDB uses for EXPLAIN in its slow log: pt-query-digest ignores
  these lines (the lowercase name is not a `# Key: Value` field), and
  pmm-agent's slow-log parser skips them. If EXPLAIN fails, the plan is
  `# explain: <unavailable>`.
- Nothing follows the statement, so a plan or a parameter value can no
  longer be read as the header of the next entry.

> **Changed in this version.** Earlier versions wrote `# Parameters:` and
> `# Plan:` *after* the statement (after `query;`), and each plan line was
> prefixed with just `# `. Now both are in the header, before
> `SET timestamp=`, and plan lines are prefixed with `# explain: `. Scripts
> that read the old layout (for example, ones that look for the plan after
> the query text, or that strip a leading `# ` from plan lines) must be
> updated.
>
> The bind parameters line now starts with `# explain: Parameters: `
> instead of `# Parameters: `, and a space after `:` in a value is no
> longer written as `\x20` (values keep their spaces and colons). pmm-agent
> read every word of the old `# Parameters:` line as a metric, so a crafted
> value could change an entry's `Query_time`, database or
> `Log_slow_rate_limit` in PMM Query Analytics; it skips `# explain:` lines.
> Scripts and filters that match `^# Parameters:` must match
> `^# explain: Parameters:` instead, and ones that decode `\x20` in values
> no longer need to. pt-query-digest no longer shows a `Parameters`
> attribute.
>
> The temp-table flags on the `# Full_scan:` line are now named
> `Tmp_table` and `Tmp_table_on_disk`, as in the Percona Server slow log,
> so that PMM Query Analytics shows them and pt-query-digest `--history`
> stores them in its `Tmp_table_cnt`/`Tmp_table_sum` columns. Earlier versions
> wrote `Temp_table` and `Temp_table_on_disk`; those names are not written
> any more. Values (`Yes`/`No`) and their meaning are unchanged. Filters
> and scripts that match the old names must be updated.
>
> The `# Time:` line now ends with its offset from UTC
> (`2026-02-27T14:30:00.123456+01:00`) and is written in `log_timezone`.
> Earlier versions wrote no offset and used each session's `TimeZone`, so
> a session with a different `TimeZone` logged a different wall-clock time
> for the same moment. Scripts that match the line with a pattern that ends
> at the microseconds must allow for the offset. See
> [The Time Line](#the-time-line).

## The Time Line

```
# Time: 2026-02-27T14:30:00.123456+01:00
```

The time the entry was written, with microseconds and the offset from UTC,
in the format MySQL uses with `log_timestamps = SYSTEM`. It is shown in the
server's `log_timezone`, the same zone as PostgreSQL's own server log, so
every entry in the file uses the same zone, whatever `TimeZone` each
session sets. `SET timestamp=` holds the same instant as Unix epoch
seconds.

- PMM's slow-log parser reads the line as an RFC 3339 time and needs the
  offset; without it, PMM gets no time for the event.
- pt-query-digest reads the first 19 characters (`2026-02-27T14:30:00`) and
  ignores the fraction and the offset. Its `ts` values and `Time range` are
  wall-clock times in `log_timezone`. When sessions keep the server's
  default `TimeZone` (usually the same zone as `log_timezone`), these are
  the same times earlier versions showed. Run `--since` and `--until` with
  times in `log_timezone`.
- If the time can't be shown in `log_timezone` (which shouldn't happen), it
  is written in UTC with a `Z` suffix, as MySQL does with
  `log_timestamps = UTC`: `2026-02-27T13:30:00.123456Z`.

## Escaping of User-Controlled Text

pt-query-digest and PMM (pmm-agent's own slow-log parser) read the log line
by line: a `# Key: value` line is a header field, `;` + newline + `#` ends an
entry, and in pmm-agent any line that starts with `# ` after the query
starts a new entry. Both also give some statement lines a meaning: a line
that starts with `use ` sets the database, `SET timestamp` and
`SET insert_id` lines are dropped or read as settings, and lines that look
like a MySQL server banner (`Time ...`, `Tcp port: ...`, `/... started with:`,
`... mysqld, Version ...`) are dropped. So that a user can't forge, split or
hide entries, or change their database, through names, values or statement
text, PEQL escapes them:

| Where | What is escaped |
|-------|-----------------|
| All of the below | `\` as `\\`; newline, carriage return and tab as `\n`, `\r`, `\t`; other control characters and DEL as `\xNN`. Bytes >= 0x80 (UTF-8) are kept. |
| Identifiers: the user in `User@Host`, the database and schema in `Schema`, the schema and table names in `Table_io` | Also space, `[`, `]` and `:` as `\x20`, `\x5b`, `\x5d`, `\x3a`. Each name is a single token. For example, the role `postgres[x` is logged as `postgres\x5bx[postgres\x5bx]`. |
| The client host in `User@Host` | Also space as `\x20`. `[local]` and IPv6 addresses are kept. |
| Values on the `# explain: Parameters:` line | Single quotes are doubled (`''`); `#` as `\x23`. Spaces, `:` and everything else are kept, so `2026-01-01 00:00:00+00` and `{"a": 1}` are written as they are. |
| `# explain:` plan lines | `#` as `\x23`; a `;` at the end of a line as `\x3b`. A newline inside a string literal in a text-format plan starts another `# explain: ` line. |
| Statement text | Kept byte for byte, except that a line a parser would not read as query text gets one leading space (`" # ..."`, `" use x;"`). These are lines that start with `#`, `use ` (any case), `SET timestamp`, `SET insert_id` or `SET last_insert_id`, `Time` or `Tcp` (also `TCP`, `TcP`, ...) followed by whitespace, a line that starts with `/` and ends with `with:` (unless it is the last line), and a line that starts with `/` or an uppercase letter and contains `mysqld, Version`. Other statements are never changed, and the extra space doesn't change pt-query-digest or PMM fingerprints. |

Ordinary names (lowercase letters, digits, `_`) are never changed.

pmm-agent splits every header line other than `Time` and `User@Host` on
spaces and reads each word as a metric (`Key:value` sets metric `Key`, and
a bare word sets a metric of that name to 0). That is why identifiers are
single tokens, and why parameter values, which keep their spaces, go on a
`# explain: ` line, which pmm-agent skips.

## Field Reference

| Field | Source | Verbosity | Description |
|-------|--------|-----------|-------------|
| `Time` | `GetCurrentTimestamp()` | all | When the entry was written: ISO-8601 timestamp with microsecond precision and UTC offset, in `log_timezone` (see [The Time Line](#the-time-line)) |
| `User@Host` | `MyProcPort` | all | Connecting user and remote host |
| `Thread_id` | `MyProcPid` | standard+ | PostgreSQL backend PID (Process ID) |
| `Schema` | `fetch_search_path()` | standard+ | Database and schema in `db.schema` format |
| `Bytes_sent` | `rows * plan_width` | standard+ | Estimated bytes sent to the client (planner row width times rows processed) |
| `Query_id` | `PlannedStmt->queryId` | standard+ | Query identifier for cross-referencing with `pg_stat_statements` (requires `compute_query_id = on` or `auto`). Taken from the plan being executed, so executions of a prepared statement or cached plan carry the id of the prepared query, the same id `pg_stat_statements` uses. Written as a signed 64-bit integer, so it can be negative; see [Query_id Is Signed](#query_id-is-signed) |
| `Query_time` | `Instrumentation.total` | all | Total execution time in seconds |
| `Lock_time` | -- | all | Reserved (always 0; PostgreSQL doesn't expose per-query lock wait time the same way MySQL does) |
| `Rows_sent` | `es_processed` (SELECT) | all | Rows returned to the client |
| `Rows_examined` | Scan-node `ntuples` + `nfiltered1` + `nfiltered2` | all | Rows read by scan nodes, including rows the scan's own filter or recheck rejected (full verbosity; falls back to `Rows_sent` below it) |
| `Rows_affected` | `es_processed` (DML, Data Manipulation Language) | standard+ | Rows modified by INSERT/UPDATE/DELETE |
| `Shared_blks_hit` | `BufferUsage` | full | Shared buffer hits |
| `Shared_blks_read` | `BufferUsage` | full | Shared blocks read from disk |
| `Shared_blks_dirtied` | `BufferUsage` | full | Shared blocks dirtied |
| `Shared_blks_written` | `BufferUsage` | full | Shared blocks written |
| `Local_blks_hit` | `BufferUsage` | full | Local buffer hits |
| `Local_blks_read` | `BufferUsage` | full | Local blocks read |
| `Local_blks_dirtied` | `BufferUsage` | full | Local blocks dirtied |
| `Local_blks_written` | `BufferUsage` | full | Local blocks written |
| `Temp_blks_read` | `BufferUsage` | full | Temp blocks read |
| `Temp_blks_written` | `BufferUsage` | full | Temp blocks written |
| `Shared_blk_read_time` | `BufferUsage` | full | Time spent reading shared blocks (seconds) |
| `Shared_blk_write_time` | `BufferUsage` | full | Time spent writing shared blocks (seconds) |
| `WAL_records` | `WalUsage` | full | WAL records generated |
| `WAL_bytes` | `WalUsage` | full | WAL bytes generated |
| `WAL_fpi` | `WalUsage` | full | Full-page images written |
| `Plan_time` | Planner hook | full | Planning time in seconds (requires `peql.track_planning`). Shown only when the statement was planned for this execution; an execution that reuses a cached plan (prepared statements, plans cached by PL/pgSQL) has no planning and no `Plan_time` line |
| `Full_scan` | Plan tree (SeqScan) | full | Whether the query performed a sequential scan |
| `Tmp_table` | Plan tree (Material) | full | Whether a materialization node was used |
| `Tmp_table_on_disk` | `temp_blks_written > 0` | full | Whether temp data spilled to disk |
| `Filesort` | Plan tree (Sort) | full | Whether a sort operation was performed |
| `Filesort_on_disk` | Tuplesort stats | full | Whether the sort spilled to disk |
| `Table_io` | Per-node `BufferUsage` | full | Per-table I/O attribution showing buffer hits and reads for the top 5 tables |
| `Mem_allocated` | `MemoryContextMemAllocated()` | full | Bytes allocated in the query memory context (requires `peql.track_memory`) |
| `Wait_events` | Periodic sampling | full | Histogram of wait events observed during execution (requires `peql.track_wait_events`). Includes the waits of statements run inside the query, such as those in a PL/pgSQL function; with `peql.log_nested = on` those statements' entries show their own waits too |
| `JIT_functions` | `JitInstrumentation` | full | Number of JIT-compiled functions |
| `JIT_generation_time` | `JitInstrumentation` | full | Time spent generating JIT code (seconds) |
| `JIT_inlining_time` | `JitInstrumentation` | full | Time spent inlining JIT code (seconds) |
| `JIT_optimization_time` | `JitInstrumentation` | full | Time spent optimizing JIT code (seconds) |
| `JIT_emission_time` | `JitInstrumentation` | full | Time spent emitting JIT code (seconds) |
| `Log_slow_rate_type` | GUC | all (when sampling) | Rate limit mode (`session` or `query`) |
| `Log_slow_rate_limit` | GUC | all (when sampling) | Configured rate limit value |
| `Log_slow_rate_limit_always_log_duration` | GUC | all (when sampling) | Duration threshold (ms) that bypasses the rate limiter (`-1` = disabled) |
| `Log_slow_rate_auto_max_queries` | GUC | all (when adaptive) | Configured max queries/second cluster-wide |
| `Log_slow_rate_auto_max_bytes` | GUC | all (when adaptive) | Configured max bytes/second cluster-wide |
| `Parameters` | Bind parameters | all (when `peql.log_parameter_values = on`) | Bind parameter values on one `# explain: Parameters: ` line, escaped (see above) |
| `Plan` | `EXPLAIN ANALYZE` | all (when `peql.log_query_plan = on`) | Opens the plan; followed by `# explain: ` lines |

## Query_id Is Signed

PostgreSQL query ids are signed 64-bit integers, and about half of them are
negative. PEQL writes `Query_id` in the same signed form that
`pg_stat_statements.queryid`, `pg_stat_activity.query_id` and `EXPLAIN
(VERBOSE)` show, so a logged id can be compared with them as is:

```sql
SELECT calls, total_exec_time, query
FROM pg_stat_statements
WHERE queryid = -6432758210044805760;
```

What log readers see:

- **pt-query-digest** keeps the exact value, but how it reports it depends
  on the first `Query_id` it reads. If that value is negative, `Query_id` is
  a string attribute and each class shows its id (`# Query id
  -6432758210044805760`). If it is positive, `Query_id` is a numeric
  attribute and the report shows a sum, minimum and maximum (such as
  `224.54P`), which mean nothing for an id. In both cases
  `$event->{Query_id}` holds the exact value, and
  `--group-by Query_id` groups the report by PostgreSQL's id. See
  [Using with pt-query-digest](pt-query-digest.md#grouping-by-query_id).
- **PMM's slow-log parser** (`github.com/percona/go-mysql/log/slow`) reads
  every unknown header field as an unsigned integer and ignores parse
  errors, so a negative `Query_id` becomes `0` and a positive one is kept.
  PMM Query Analytics doesn't use this field: it identifies slow-log queries
  by a hash of their fingerprint, and for PostgreSQL it gets the id from
  `pg_stat_statements` or `pg_stat_monitor`, in the same signed form PEQL
  writes.

PEQL doesn't write the id as unsigned: that would break direct comparison
with `pg_stat_statements` and with the PostgreSQL ids in PMM, and
pt-query-digest would always treat it as a number. If a tool needs an
unsigned value, convert it in SQL with
`CASE WHEN queryid < 0 THEN queryid::numeric + 18446744073709551616 ELSE queryid::numeric END`
(2^64 = 18446744073709551616).

## Key Naming Conventions

The field names are chosen to work with pt-query-digest's `# (\w+): (\S+)` parser:

- Fields ending in `_time` are parsed as float/time metrics
- `Yes`/`No` values are parsed as booleans
- Everything else is parsed as integers
