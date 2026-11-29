use strict;
use warnings;
use File::Basename;
use lib dirname(__FILE__);
use PeqlNode;
use PostgreSQL::Test::Utils;
use Test::More;

# Query_id and Plan_time must describe the statement being logged, also when
# the plan comes from the plan cache (no parse analysis, no planning) and
# after a previous statement failed.

my $node = setup_peql_node(extra_conf => q{
compute_query_id = on
peql.track_planning = on
peql.log_utility = off
});

$node->safe_psql('postgres', q{
CREATE TABLE qid_t (id int);
});

sub entries_for
{
	my ($content, $marker) = @_;
	return grep { /\Q$marker\E/ } split /(?=^# Time: )/m, $content;
}

sub query_id_of
{
	my ($entry) = @_;
	return $entry =~ /^# Query_id: (-?\d+)$/m ? $1 : undef;
}

# Run a script through psql so that backslash commands (\parse, \bind_named)
# can drive the extended protocol.  Errors do not abort the script.
sub run_script
{
	my ($node, $script) = @_;
	my ($ret, $out, $err) = $node->psql('postgres', $script,
		on_error_stop => 0);
	_ignore_siginfo();
	return ($out, $err);
}

# psql's \parse and \bind_named, used to drive the extended protocol, first
# appeared in psql 18.
my $has_bind_named = $node->pg_version >= 18;
my $no_bind_named = 'psql \parse/\bind_named need PostgreSQL 18 or later';

my ($out, $err, @entries, @ids);

# ── Test 1: extended protocol, named prepared statement run 3 times ──
SKIP:
{
	skip $no_bind_named, 3 unless $has_bind_named;

	$node->safe_psql('postgres', "SELECT pg_enhanced_query_logging_reset()");
	($out, $err) = run_script($node, q{
SET peql.log_verbosity = 'full';
SELECT /* qid_ext_marker */ count(*) FROM qid_t \parse qid_ext
\bind_named qid_ext \g
\bind_named qid_ext \g
\bind_named qid_ext \g
});
	@entries = entries_for(slurp_file(peql_log_path($node)), 'qid_ext_marker');

	is(scalar(@entries), 3, "extended protocol: 3 executions logged")
		or diag("psql stderr: $err");

	@ids = map { query_id_of($_) } @entries;
	{
		local $TODO = 'executions on a cached plan skip parse analysis and are '
			. 'logged without Query_id';
		is(scalar(grep { defined } @ids), 3,
			"extended protocol: every execution has a Query_id");
		is(scalar(keys %{{ map { ($_ // 'undef') => 1 } @ids }}), 1,
			"extended protocol: all executions carry the same Query_id");
	}
}

# ── Test 2: SQL-level PREPARE / EXECUTE ──
# Every EXECUTE statement is itself parse-analysed, so each execution gets a
# Query_id; it is the id of the EXECUTE statement, not of the prepared query.
$node->safe_psql('postgres', "SELECT pg_enhanced_query_logging_reset()");
run_script($node, q{
SET peql.log_verbosity = 'full';
SELECT /* qid_sql_marker */ count(*) FROM qid_t;
PREPARE qid_sql AS SELECT /* qid_sql_marker */ count(*) FROM qid_t;
EXECUTE qid_sql;
EXECUTE qid_sql;
EXECUTE qid_sql;
});
@entries = entries_for(slurp_file(peql_log_path($node)), 'qid_sql_marker');
my $plain_id = query_id_of(shift @entries);
@ids = map { query_id_of($_) } @entries;

is(scalar(@entries), 3, "SQL PREPARE/EXECUTE: 3 executions logged");
is(scalar(grep { defined } @ids), 3,
	"SQL PREPARE/EXECUTE: every execution has a Query_id");
is(scalar(keys %{{ map { ($_ // 'undef') => 1 } @ids }}), 1,
	"SQL PREPARE/EXECUTE: all executions carry the same Query_id");
{
	local $TODO = 'EXECUTE of a prepared statement is logged with the id of '
		. 'the EXECUTE statement, not the id of the prepared query';
	is($ids[0] // 'none', $plain_id // 'x',
		"SQL PREPARE/EXECUTE: Query_id matches the id of the same query run directly");
}

# ── Test 3: stale values after a failed statement ──
# First run the failing statement while it succeeds (empty table) to learn
# its Query_id, then make it fail and run a cached-plan statement.
$node->safe_psql('postgres', "SELECT pg_enhanced_query_logging_reset()");
run_script($node, q{
SET peql.log_verbosity = 'full';
SELECT /* qid_err_marker */ 1 / (id - id) FROM qid_t;
});
my ($err_entry) = entries_for(slurp_file(peql_log_path($node)), 'qid_err_marker');
my $err_id = query_id_of($err_entry // '');
ok(defined $err_id, "failing statement: Query_id learned from a successful run");

SKIP:
{
	skip $no_bind_named, 4 unless $has_bind_named;

	$node->safe_psql('postgres', "INSERT INTO qid_t VALUES (1)");
	$node->safe_psql('postgres', "SELECT pg_enhanced_query_logging_reset()");
	($out, $err) = run_script($node, q{
SET peql.log_verbosity = 'full';
SELECT /* qid_cached_marker */ count(*) FROM qid_t \parse qid_cached
\bind_named qid_cached \g
SELECT /* qid_err_marker */ 1 / (id - id) FROM qid_t;
\bind_named qid_cached \g
});
	like($err, qr/division by zero/, "failing statement raised an error");

	@entries = entries_for(slurp_file(peql_log_path($node)), 'qid_cached_marker');
	is(scalar(@entries), 2, "cached statement logged before and after the error");

	my $after = $entries[1] // '';
	my $after_id = query_id_of($after);
	{
		local $TODO = 'values left by a failed statement leak into the next '
			. 'cached-plan execution';
		isnt($after_id // 'none', $err_id // 'x',
			"after an error: cached-plan execution does not report the failed statement's Query_id");
		unlike($after, qr/^# Plan_time: /m,
			"after an error: cached-plan execution does not report a Plan_time");
	}
}

is($node->safe_psql('postgres', 'SELECT 1'), '1', "server still up");

$node->stop;
done_testing();
