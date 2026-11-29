use strict;
use warnings;
use File::Basename;
use lib dirname(__FILE__);
use PeqlNode;
use PostgreSQL::Test::Utils;
use Test::More;

# A parallel query is one statement: it should produce one log entry, written
# by the leader backend.  Parallel workers run the executor hooks too, so
# they must not write entries of their own.

my $node = setup_peql_node(extra_conf => qq{
max_worker_processes = 8
max_parallel_workers = 8
max_parallel_workers_per_gather = 2
});

$node->safe_psql('postgres', q{
CREATE TABLE peql_par_t AS SELECT g AS id, md5(g::text) AS pad
	FROM generate_series(1, 200000) g;
ANALYZE peql_par_t;
});
_ignore_siginfo();

my $par_settings = q{
SET max_parallel_workers_per_gather = 2;
SET parallel_setup_cost = 0;
SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
SET parallel_leader_participation = on;
SET peql.log_min_duration = 0;
};

# ── Test 1: the plan really is parallel (precondition) ──
my $plan = $node->safe_psql('postgres',
	$par_settings . 'EXPLAIN (COSTS OFF) SELECT count(*) FROM peql_par_t');
_ignore_siginfo();
like($plan, qr/Gather/, 'precondition: query plan uses Gather');

# ── Test 2: one parallel query, count entries and distinct Thread_id ──
$node->safe_psql('postgres', 'SELECT pg_enhanced_query_logging_reset()');
_ignore_siginfo();

# Query text is distinctive so only entries for it are counted.  Use
# EXPLAIN ANALYZE-free plain execution, and check workers were launched via
# a second run of EXPLAIN ANALYZE below (kept out of the log by its own text).
$node->safe_psql('postgres',
	$par_settings . q{SELECT count(*) /* peql_par_marker */ FROM peql_par_t});
_ignore_siginfo();

my $content = slurp_file(peql_log_path($node));
my @entries = grep { /peql_par_marker/ && !/EXPLAIN/ }
	split(/(?=^# Time:)/m, $content);

my %thread_ids;
for my $e (@entries)
{
	$thread_ids{$1} = 1 if $e =~ /# Thread_id: (\d+)/;
	note(join('  ', grep { /User\@Host|Rows_examined|Shared_blks_hit/ }
		split(/\n/, $e)));
}

cmp_ok(scalar(@entries), '>=', 1, 'the parallel query was logged');

is(scalar(@entries), 1,
	'one parallel query produces exactly one log entry');
is(scalar(keys %thread_ids), 1,
	'all entries for the query carry one Thread_id');

# The entry comes from the leader: it has the client's user and database,
# which a parallel worker (no MyProcPort) cannot report.
my $leader_entry = $entries[0] // '';
like($leader_entry, qr/^# User\@Host: \S+\[\S+\] \@/m,
	'the entry carries the leader session user');

# Core folds the workers' node instrumentation into the leader's plan
# state, so Rows_examined covers the whole table, not the leader's share.
my ($examined) = $leader_entry =~ /Rows_examined: (\d+)/;
is($examined, 200000,
	'leader entry Rows_examined counts rows scanned by the workers too');

# Likewise for buffers: the workers' buffer usage is added to the leader's
# before Gather finishes, so hit + read covers every heap page.
my $relpages = $node->safe_psql('postgres',
	q{SELECT pg_relation_size('peql_par_t') / current_setting('block_size')::int});
_ignore_siginfo();
my ($hit, $read) =
	$leader_entry =~ /Shared_blks_hit: (\d+)\s+Shared_blks_read: (\d+)/;
cmp_ok(($hit // 0) + ($read // 0), '>=', $relpages,
	'leader entry buffer counts cover every page of the table');

# ── Test 2b: transaction-aware mode, parallel query inside BEGIN/COMMIT ──
# Workers run inside a parallel transaction block; they must not keep
# their own accumulator, and the leader writes one transaction entry.
$node->safe_psql('postgres', 'SELECT pg_enhanced_query_logging_reset()');
_ignore_siginfo();
$node->safe_psql('postgres', $par_settings . q{
SET peql.log_transaction = on;
BEGIN;
SELECT count(*) /* peql_par_txn_marker */ FROM peql_par_t;
COMMIT;
});
_ignore_siginfo();

$content = slurp_file(peql_log_path($node));
my @txn_entries = grep { /peql_par_txn_marker/ }
	split(/(?=^# Time:)/m, $content);
is(scalar(@txn_entries), 1,
	'transaction mode: one entry for a transaction with a parallel query');
like($txn_entries[0] // '', qr/Statements: 1\b/,
	'transaction mode: the entry counts the one leader statement');

# ── Test 3: confirm workers were actually launched for this kind of query ──
# Without this, a count of 1 could just mean that no workers ran.
my $explain = $node->safe_psql('postgres',
	$par_settings . q{EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF)
		SELECT count(*) /* peql_par_explain */ FROM peql_par_t});
_ignore_siginfo();
like($explain, qr/Workers Launched: [1-9]/,
	'precondition: parallel workers were launched');

$node->stop;
done_testing();
