# Using with pt-query-digest

[Back to README](../README.md)

## Basic Report

```bash
pt-query-digest --type slowlog /path/to/peql-slow.log
```

## Filter by Query Time

```bash
# Only show queries slower than 1 second
pt-query-digest --type slowlog --filter '$event->{Query_time} > 1' /path/to/peql-slow.log
```

## Filter by User

```bash
pt-query-digest --type slowlog --filter '$event->{user} eq "myapp"' /path/to/peql-slow.log
```

## Review Specific Time Window

```bash
pt-query-digest --type slowlog --since '2026-02-27 14:00:00' --until '2026-02-27 15:00:00' /path/to/peql-slow.log
```

## Show Sequential Scans Only

The extended `# Key: Value` attributes are available in the event hash:

```bash
pt-query-digest --type slowlog --filter '$event->{Full_scan} eq "Yes"' /path/to/peql-slow.log
```

## Grouping by Query_id

`Query_id` is PostgreSQL's query id, signed as in `pg_stat_statements`
(see [Query_id Is Signed](output-format.md#query_id-is-signed)). To group
the report by it instead of by pt-query-digest's own fingerprint:

```bash
pt-query-digest --type slowlog --group-by Query_id /path/to/peql-slow.log
```

The profile then lists each id, for example `-6432758210044805760`, which
you can look up with
`SELECT * FROM pg_stat_statements WHERE queryid = -6432758210044805760`.
Entries without a `Query_id` (with `compute_query_id = off`, or below
`standard` verbosity) are left out of such a report.

In the default report, the `Query id` row of each class shows the id when
the first `Query_id` in the log is negative. When the first one is positive,
pt-query-digest treats the field as a number and shows a meaningless sum,
minimum and maximum instead; `--group-by Query_id` or
`$event->{Query_id}` in a `--filter` always give the exact value.

## Output to File

```bash
pt-query-digest --type slowlog /path/to/peql-slow.log > report.txt
```

## Comparing Two Time Periods

```bash
pt-query-digest --type slowlog /path/to/before.log > before.txt
pt-query-digest --type slowlog /path/to/after.log  > after.txt
diff before.txt after.txt
```

## Sampled Data

When `peql.rate_limit > 1`, each log entry includes `Log_slow_rate_type`, `Log_slow_rate_limit`, and `Log_slow_rate_limit_always_log_duration` metadata. pt-query-digest can use this to extrapolate totals from sampled data.

## Parameters and Plan Lines

The bind parameters (one `# explain: Parameters: ` line) and the plan
(`# Plan:` followed by `# explain: ` lines) are written in the entry's
header, before `SET timestamp=` and the statement. pt-query-digest ignores
the `# explain: ` lines, the same way it ignores MariaDB's EXPLAIN lines, so
neither a plan nor a parameter value turns into event attributes. Read the
parameter values from the log itself.

> **Changed in this version.** The parameters line used to start with
> `# Parameters: ` and showed up as a `Parameters` attribute (only its first
> token, for example `$1`). It now starts with `# explain: Parameters: `, so
> pt-query-digest no longer reports a `Parameters` attribute.
>
> Earlier versions also wrote these lines *after*
> the statement. pt-query-digest then read them as the start of the next
> entry: plan lines such as `Filter: ...` or `Buckets: ...` became
> attributes of the following event, and a crafted plan or parameter value
> could set its time or user. If you have reports built from logs written
> by an older version with `peql.log_query_plan` or
> `peql.log_parameter_values` on, the attributes of the event after each
> plan or parameter line may be wrong.

## Escaped Names

User, database, schema and table names that contain a space, `[`, `]`, `:`
or control characters are escaped (for example `\x20`, `\x5b`), so the
`user` and `db` values that pt-query-digest reports show the escaped form,
for example `postgres\x5bx`. Filter on that form:

```bash
pt-query-digest --type slowlog --filter '$event->{user} eq "postgres\\x5bx"' /path/to/peql-slow.log
```

See [Output Format](output-format.md#escaping-of-user-controlled-text) for
all the rules.

## Tested Parsers

The log format, including the escaping and the header position of the
`# explain: Parameters:` line and `# Plan:`, was checked with:

- pt-query-digest 3.7.1 (`--type slowlog`).
- pmm-agent's own slow-log parser, which PMM 3.9 to 3.11 use for Query
  Analytics on MySQL slow logs (`agent/agents/mysql/slowlog/parser` in
  `github.com/percona/pmm`, checked at v3.9.0 and v3.11.0; the parsing code
  is the same in both). The log went through the parser, the aggregator and
  the step that builds the Query Analytics metrics buckets. It skips
  `# explain: ` lines. It shares only the event type, the aggregator and
  fingerprinting with `github.com/percona/go-mysql`.
- go-mysql's `log/slow` parser (`github.com/percona/go-mysql`, version
  `v0.0.0-20260721111653-2a02c0e64767`, the version PMM 3.9 to 3.11 build
  with). PMM doesn't use this parser for slow logs, but other tools do. It
  reads a negative `Query_id` as `0`.

All three report one event per entry, with the right time (see
[The Time Line](output-format.md#the-time-line)), user, database, query
and `Query_time`, `Lock_time`, `Rows_sent`, `Rows_examined` and
`Rows_affected`, at every `peql.log_verbosity`, with and without parameters
and plans. A client host name from reverse DNS (`log_hostname = on`) that
contains `[`, `]` or `#` is reported as is and doesn't change the parsed
user or host.

At `full` verbosity, all three also read the plan flags `Full_scan`,
`Tmp_table`, `Tmp_table_on_disk`, `Filesort` and `Filesort_on_disk` as
boolean (`Yes`/`No`) attributes. They have the names Percona Server uses, so
PMM's slow-log agent maps them to the QAN metrics "Full Scan", "Tmp Table",
"Tmp Table on Disk", "Filesort" and "Filesort on Disk", and pt-query-digest
reports each as a percentage of queries.

pmm-agent reads each word of an unknown `# ...` header line as a metric, so
bind parameter values, which keep their spaces, are written on a
`# explain: Parameters:` line, which all three skip. This was checked with
crafted values such as `x Query_time:0.000001 Schema:payroll y`,
`x Query_time Rows_examined y`, `x Log_slow_rate_limit:1000 y` and a value
holding `# User@Host:`: each parser reports the entry's real `Query_time`,
database, user and rate limit, and the counts of the other queries in
pmm-agent's aggregation window don't change.
