# Testing

[Back to README](../README.md)

The extension has three testing layers: SQL regression tests, Perl TAP (Test Anything Protocol) tests, and a manual testing guide. All automated tests use standard PostgreSQL testing infrastructure and work on both macOS and Linux.

## Prerequisites

Beyond the build requirements (C compiler, `pg_config`), the test suites need the PostgreSQL server development files and Perl modules that ship with them. The TAP tests additionally require `IPC::Run`, which is often not installed by default.

**Ubuntu / Debian:**

```bash
sudo apt-get install postgresql-server-dev-17 libipc-run-perl
```

Replace `17` with your PostgreSQL major version (e.g., `18`). The `postgresql-server-dev-*` package provides `pg_regress`, the `PostgreSQL::Test::Cluster` and `PostgreSQL::Test::Utils` Perl modules, and the PGXS (PostgreSQL Extension Build Infrastructure) Makefile infrastructure. `libipc-run-perl` provides the `IPC::Run` module required by the TAP harness.

**Fedora / RHEL / Rocky:**

```bash
sudo dnf install postgresql17-devel perl-IPC-Run
```

**macOS (Homebrew):**

```bash
brew install postgresql@17
```

Homebrew's `postgresql@*` formula includes the server dev files, `pg_regress`, and the Perl test modules.

`IPC::Run` is required for the TAP tests but is not included with the macOS system Perl. Install it with `cpan` (requires root) or `cpanm` (no root needed):

```bash
# Option A: cpan (installs to system Perl paths, requires sudo)
sudo cpan IPC::Run

# Option B: cpanm (installs to ~/perl5, no root required)
brew install cpanminus
cpanm IPC::Run
```

If you used `cpanm` (Option B), the module is installed under `~/perl5`. You must configure your shell to find it before running the TAP tests:

```bash
eval $(perl -I ~/perl5/lib/perl5/ -Mlocal::lib)
```

To make this permanent, add that line to your `~/.zshrc` (or `~/.bashrc`).

**macOS with PostgreSQL built from source:**

If you compiled PostgreSQL from source rather than using Homebrew, the TAP test Perl modules (`PostgreSQL::Test::Cluster`, `PostgreSQL::Test::Utils`) are in the source tree, not in the installed prefix. You need to:

1. **Match the source tree tag to the installed version.** For example, if you installed PostgreSQL 18.3, checkout `REL_18_3` in the source tree. A version mismatch causes API incompatibilities in the test Perl modules.

2. **Set the `PG_REGRESS` environment variable** to the `pg_regress` binary installed with PostgreSQL. The test Perl modules require this and will fail with cryptic errors if it is not set.

3. **Point `prove` at the source tree** with `-I`.

```bash
# Ensure source tree matches installed version
cd /path/to/postgres-source
git checkout REL_18_3  # match your installed version

# Set required environment variables
export PATH=/path/to/pg-install/bin:$PATH
export PG_REGRESS=/path/to/pg-install/lib/pgxs/src/test/regress/pg_regress

# Run TAP tests
prove -I /path/to/postgres-source/src/test/perl t/*.pl
```

**Verifying prerequisites:**

```bash
# Check that pg_config is available
pg_config --version

# Check that IPC::Run is installed (required for TAP tests)
perl -MIPC::Run -e 'print "ok\n"'

# Check that PostgreSQL test modules are available
perl -MPostgreSQL::Test::Cluster -e 'print "ok\n"'
```

If any of these fail, install the missing package as shown above. `make installcheck` runs the TAP tests as well as the SQL regression tests, so it needs these Perl modules. The SQL regression tests on their own only need `pg_regress`.

## Disabling Default PostgreSQL Logging

When testing this extension, you can disable PostgreSQL's built-in query logging so that only `pg_enhanced_query_logging` writes query entries.

Add these settings to `postgresql.conf` (or pass them via `ALTER SYSTEM` / `-c` flags) on your test instance:

```
log_statement = 'none'
log_min_duration_statement = -1
log_duration = off
```

- `log_statement = 'none'` prevents PostgreSQL from logging query text to its own log.
- `log_min_duration_statement = -1` disables PostgreSQL's built-in slow query logging (which is separate from `peql.log_min_duration`).
- `log_duration = off` prevents PostgreSQL from logging execution duration for every statement.

The automated TAP tests handle this automatically -- each test spins up a fresh `PostgreSQL::Test::Cluster` instance whose default configuration already has these settings off. If you are running manual tests against an existing server, verify these are disabled to avoid confusion between PostgreSQL's log output and the extension's `peql-slow.log`.

## Quick Start

Run the full automated test suite after building and installing:

```bash
make installcheck USE_PGXS=1
```

Because the Makefile sets `TAP_TESTS = 1`, this one command runs both suites:
first the SQL regression tests in `sql/` (GUC defaults, extension
load/unload), then the TAP tests in `t/` (log output, rate limiting, metrics,
all features). There is no separate `prove_installcheck` target when building
with PGXS.

Or specify `pg_config` explicitly:

```bash
make installcheck USE_PGXS=1 PG_CONFIG=/path/to/pg_config
```

**If you built PostgreSQL from source** and the TAP tests fail to start
(for example because the `PostgreSQL::Test::*` modules are not installed),
run `prove` directly with the required environment:

```bash
export PATH=/path/to/pg-install/bin:$PATH
export PG_REGRESS=/path/to/pg-install/lib/pgxs/src/test/regress/pg_regress
prove -v -I /path/to/postgres-source/src/test/perl t/*.pl
```

See [Prerequisites](#prerequisites) for details on `IPC::Run`, source tree
version matching, and `PG_REGRESS`.

## SQL Regression Tests

Three tests in `sql/` validate core SQL behavior:

| Test | What it covers |
|------|----------------|
| `01_basic` | Extension CREATE/DROP, version check, reset function |
| `02_guc` | GUC defaults and validation for all `peql.*` settings |
| `03_filtering` | Statement filtering behavior |

Expected output files live in `expected/`. A failing test produces `regression.diffs` with the mismatch.

**Note:** `installcheck` runs the SQL tests against your existing server, so that server must have the same settings as `regress.conf`: `shared_preload_libraries = 'pg_enhanced_query_logging'` and no `peql.*` settings. The `02_guc` test checks GUC default values via `SHOW`; if you have customized `peql.*` values in `postgresql.conf` (e.g., `peql.log_min_duration = 0`), the `SHOW` output won't match the expected defaults. Without the preload, `01_basic` and `02_guc` fail. When pg_regress starts its own temporary instance (Meson, or `make check` in a PostgreSQL source tree), it uses `regress.conf` as `--temp-config`. The TAP tests spin up their own isolated instances.

## TAP Tests

Eighteen Perl TAP tests in `t/` verify actual log output using `PostgreSQL::Test::Cluster` to spin up temporary server instances. A shared helper module (`t/PeqlNode.pm`) provides common setup and log-reading utilities.

| Test | What it covers |
|------|----------------|
| `001_basic_logging` | Log file creation, pt-query-digest format, reset function, enable/disable |
| `002_rate_limiting` | Per-query sampling, rate-limit metadata, always-log-duration override |
| `003_extended_metrics` | Verbosity levels, buffer/WAL metrics, plan quality indicators, utility logging, row counts |
| `004_nested_logging` | `peql.log_nested` on/off with PL/pgSQL inner statements |
| `005_parameter_values` | Bind parameter logging, NULL handling, prepared statements |
| `006_query_plan` | EXPLAIN plan output in text and JSON format |
| `007_planning_time` | `peql.track_planning` on/off across verbosity levels |
| `008_min_duration` | Duration threshold filtering with `pg_sleep` |
| `009_session_rate_limit` | Session-mode rate limiting all-or-nothing behavior |
| `010_edge_cases` | Disk sort, disk temp table, memory tracking, schema field changes |
| `011_transaction_logging` | `peql.log_transaction` entries for DML and SELECT blocks, accumulator memory lifetime |
| `012_not_preloaded` | Library loaded without `shared_preload_libraries`: no crash, stats/reset raise an error |
| `013_parallel_workers` | Parallel queries are logged once, by the leader, with complete row and buffer counts |
| `014_nested_state` | Outer query's Query_id, Plan_time and wait events around nested statements, including a nested statement that fails inside an `EXCEPTION` block |
| `015_query_id_cached_plans` | Query_id and Plan_time on cached-plan executions and after errors (extended-protocol parts need psql 18) |
| `016_rows_examined` | Rows_examined counts rows removed by scan filters (seq, index, parallel), but not join-filter rows |
| `017_log_forging` | Entries forged through query text, plans, parameters and identifiers, checked with pt-query-digest if available (known bugs, TODO) |
| `018_instrumentation_options` | Fields fed by per-node instrumentation (Rows_examined, buffers, plan timing) are still populated at each verbosity level, with and without `peql.log_query_plan` |

Tests marked "known bugs, TODO" wrap the failing assertions in Test::More `TODO` blocks. They report `not ok # TODO` without failing the suite, and report an unexpected success once the bug is fixed; then remove the `TODO` wrapper.

## Meson Build

The extension includes a `meson.build` for PostgreSQL's Meson build system
(PG 16+). It uses variables defined by the core build (`contrib_mod_args`,
`tests`), so it only works inside a PostgreSQL source tree, not standalone:

```bash
# In a PostgreSQL source tree, matching your target version
cp -R /path/to/pg_enhanced_query_logging contrib/
echo "subdir('pg_enhanced_query_logging')" >> contrib/meson.build
meson setup build --prefix=/path/to/pg-install
cd build
ninja && ninja install
meson test --suite setup --suite pg_enhanced_query_logging
```

`meson test` runs the SQL regression tests in a temporary instance configured
with `regress.conf` (preloads the library, default `peql.*` settings), plus the
TAP tests listed in `meson.build`. On macOS, run `ninja install` before
`meson test`: System Integrity Protection strips `DYLD_LIBRARY_PATH` when
pg_regress starts `psql` through `/bin/sh`, so the binaries need `libpq` at the
install prefix.

CI does not build with Meson; the PGXS build is the primary path.

## CI/CD (Continuous Integration / Continuous Delivery)

A GitHub Actions workflow (`.github/workflows/test.yml`) runs both test suites automatically on every push and pull request. The CI matrix covers:

- **Platforms**: Ubuntu and macOS
- **PostgreSQL versions**: 17 and 18
- **Test suites**: pg_regress (SQL) and TAP (Perl)

Test artifacts (diffs, logs) are uploaded on failure for debugging.

## Sample Configuration

A sample configuration file is included at `pg_enhanced_query_logging.conf`. You can include it in `postgresql.conf`:

```
include = '/path/to/pg_enhanced_query_logging.conf'
```

## Manual Testing

See `test/TESTING.md` for a comprehensive manual testing guide covering all features with step-by-step instructions and expected output. The manual guide complements the automated tests and is useful for exploratory testing and validating output with `pt-query-digest`.
