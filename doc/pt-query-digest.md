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

`# Parameters:` and the plan (`# Plan:` followed by `# explain: ` lines) are
written in the entry's header, before `SET timestamp=` and the statement.
pt-query-digest ignores the `# explain: ` lines, the same way it ignores
MariaDB's EXPLAIN lines, so a plan never turns into event attributes. The
`# Parameters:` line shows up as a `Parameters` attribute on its own event;
pt-query-digest keeps only its first token (for example `$1`), so read the
values from the log itself.

> **Changed in this version.** Earlier versions wrote these lines *after*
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

The log format, including the escaping and the header position of
`# Parameters:` and `# Plan:`, was checked with:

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
  with). PMM doesn't use this parser for slow logs, but other tools do.

All three report one event per entry, with the right user, database, query
and `Query_time`, `Lock_time`, `Rows_sent`, `Rows_examined` and
`Rows_affected`, at every `peql.log_verbosity`, with and without parameters
and plans. A client host name from reverse DNS (`log_hostname = on`) that
contains `[`, `]` or `#` is reported as is and doesn't change the parsed
user or host.

One case is still open for pmm-agent: it reads each word of the
`# Parameters:` line as a metric, so a crafted bind parameter value can
change the entry's `Query_time` and other metrics and its database, and the
query counts of the whole aggregation window. See the known limitation in
[Output Format](output-format.md#escaping-of-user-controlled-text).
