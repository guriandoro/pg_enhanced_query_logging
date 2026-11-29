# CLAUDE.md

Guidance for AI coding agents working on pg_enhanced_query_logging (PEQL).
User-facing docs live in `doc/`; see `doc/contributing.md` and `doc/testing.md`.

## Build and test

- Build: `make USE_PGXS=1` (meson is also supported). Pick a PostgreSQL
  version with `PG_CONFIG=/path/to/pg_config`.
- Test: `make installcheck USE_PGXS=1`. Because the Makefile sets
  `TAP_TESTS = 1`, this runs **both** the pg_regress suite (`sql/`,
  `expected/`) and the TAP suite (`t/*.pl`).
- There is **no** `prove_installcheck` target under PGXS (it only exists in
  an in-tree contrib build). Don't use it in docs, scripts or CI.
- TAP tests need `IPC::Run` and the `PostgreSQL::Test::*` Perl modules; see
  `doc/testing.md` for setup and for running `prove` directly.

## Code conventions

- PostgreSQL C style (tabs, K&R braces). All C code is in
  `pg_enhanced_query_logging.c`.
- Prefix C symbols with `peql_` and GUCs with `peql.`.
- Supports PostgreSQL 17+ (18 is primary). Wrap PG18-only headers, macros
  and hook signatures in `PG_VERSION_NUM` guards.
- Log output must stay parseable by `pt-query-digest`.
- SQL-visible changes need a version bump: a full script
  `pg_enhanced_query_logging--X.sql` plus an upgrade script `--W--X.sql`,
  both listed in the Makefile `DATA` and in `meson.build`, and a new
  `default_version` in the `.control` file.
- File I/O: use `AllocateFile()`/`FreeFile()` in normal transaction context.
  The log writer (`peql_flush_to_file()`) is a deliberate exception: it uses
  raw `open(O_APPEND)`/`write()`/`close()` so that each entry is one atomic
  `write(2)`, and because it runs from `ExecutorEnd`, where the
  ResourceOwner may be in an unusual state. Don't "fix" it to use
  `AllocateFile`, and never use stdio for the log file.

## Git workflow

- This is a maintainer-owned project. Docs and other small, low-risk changes
  can be fast-forwarded straight to `master`; a pull request isn't needed.
- Open a PR for C or SQL changes, so the CI matrix (Ubuntu PG 17/18,
  macOS PG 17) can catch version-specific breakage before it lands.
- No AI attribution trailers in commit messages or PR descriptions.
