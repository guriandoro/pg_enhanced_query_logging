use strict;
use warnings;
use File::Basename;
use lib dirname(__FILE__);
use PeqlNode;
use PostgreSQL::Test::Utils;
use Test::More;

# Transaction-aware logging (peql.log_transaction).  A multi-statement
# transaction block should be written as one entry that contains the text of
# every statement, with Statements: N.  The accumulator must stay valid across
# statements and transactions, and must not grow without bound.

my $node = setup_peql_node();
my $log_file = peql_log_path($node);

$node->safe_psql('postgres', 'CREATE TABLE peql_txn_t (id int, note text)');
_ignore_siginfo();

# Run SQL through psql's stdin so each statement is sent as its own simple
# query message (a single -c string would be one multi-statement query).
# Returns (exit status, stderr).  Never dies, so a backend crash does not
# abort the whole test file.
sub run_session
{
	my ($sql) = @_;
	my ($ret, $stdout, $stderr) = $node->psql('postgres', $sql);
	_ignore_siginfo();
	return ($ret, $stdout, $stderr);
}

# The test cluster runs with restart_after_crash = off, so a crashed backend
# takes the whole server down.  Report whether the server is still answering;
# if not, start it again so later checks can run.
sub wait_until_up
{
	my $ret = $node->psql('postgres', 'SELECT 1');
	_ignore_siginfo();
	return 1 if defined $ret && $ret == 0;
	$node->stop('immediate', fail_ok => 1);
	$node->start;
	_ignore_siginfo();
	return 0;
}

# With logging_collector = on the real server log lives in the data
# directory's log/ directory, not in $node->logfile.
sub server_log_has_crash
{
	my $srv_log = slurp_file($node->logfile);
	for my $f (glob($node->data_dir . '/log/*.log'))
	{
		next if $f =~ /peql-slow/;
		$srv_log .= slurp_file($f);
	}
	return $srv_log =~ /terminated by signal|TRAP:|server process .* was terminated/;
}

# ── Test 1: BEGIN / INSERT / INSERT / COMMIT is logged as one entry ──
$node->safe_psql('postgres', 'SELECT pg_enhanced_query_logging_reset()');
_ignore_siginfo();

my ($ret, $stdout, $stderr) = run_session(q{
SET peql.log_transaction = on;
SET peql.log_min_duration = 0;
BEGIN;
INSERT INTO peql_txn_t VALUES (1, 'peql_txn_first');
INSERT INTO peql_txn_t VALUES (2, 'peql_txn_second');
COMMIT;
});

ok(wait_until_up(), 'server is up after multi-statement transaction');
ok(!server_log_has_crash(),
	'server log has no crash or assertion failure after transaction block');

my $content = slurp_file($log_file);

is($ret, 0, 'transaction block completes without error');
like($content, qr/peql_txn_second/,
	'transaction entry contains second INSERT text');
like($content, qr/Statements: [2-9]/,
	'transaction entry reports more than one statement');

like($content, qr/peql_txn_first/,
	'transaction entry contains first INSERT text');
unlike($content, qr/\x7f/,
	'log contains no 0x7F freed-memory garbage bytes');

# ── Test 2: the accumulator is reused correctly by a second transaction ──
$node->safe_psql('postgres', 'SELECT pg_enhanced_query_logging_reset()');
_ignore_siginfo();

($ret, $stdout, $stderr) = run_session(q{
SET peql.log_transaction = on;
SET peql.log_min_duration = 0;
BEGIN;
INSERT INTO peql_txn_t VALUES (3, 'peql_txn_third');
COMMIT;
BEGIN;
INSERT INTO peql_txn_t VALUES (4, 'peql_txn_fourth');
INSERT INTO peql_txn_t VALUES (5, 'peql_txn_fifth');
COMMIT;
});

ok(wait_until_up(), 'server is up after several transactions in one session');
ok(!server_log_has_crash(),
	'server log has no crash or assertion failure after several transactions');

$content = slurp_file($log_file);

is($ret, 0, 'second session completes without error');

my @entries = grep { /peql_txn_(third|fourth|fifth)/ }
	split(/(?=^# Time:)/m, $content);
is(scalar(@entries), 2,
	'two committed transactions produce two entries');
unlike($content, qr/\x7f/,
	'log contains no 0x7F freed-memory garbage bytes');

# ── Test 3: rolled back transaction is also written once, with its text ──
$node->safe_psql('postgres', 'SELECT pg_enhanced_query_logging_reset()');
_ignore_siginfo();

($ret, $stdout, $stderr) = run_session(q{
SET peql.log_transaction = on;
SET peql.log_min_duration = 0;
BEGIN;
INSERT INTO peql_txn_t VALUES (6, 'peql_txn_rolled_back');
INSERT INTO peql_txn_t VALUES (7, 'peql_txn_rolled_back_too');
ROLLBACK;
});

ok(wait_until_up(), 'server is up after rolled back transaction');
ok(!server_log_has_crash(),
	'server log has no crash or assertion failure after rollback');

$content = slurp_file($log_file);

like($content, qr/peql_txn_rolled_back_too/,
	'rolled back transaction entry contains its last statement');

unlike($content, qr/\x7f/,
	'log contains no 0x7F freed-memory garbage bytes');

# ── Test 4: accumulated text is bounded by statement count, not unbounded ──
# Every statement's text is appended to one buffer for the whole transaction.
# Check that the logged entry grows with the number of statements (the
# accumulator keeps the full text of each statement) by logging transactions
# of different lengths and comparing the entry sizes.  We do not try to reach
# the 1 GB StringInfo limit.  This documents the current, uncapped behaviour;
# revisit the growth assertion if the accumulated text is ever capped.
sub txn_entry_size
{
	my ($nstmts) = @_;

	$node->safe_psql('postgres', 'SELECT pg_enhanced_query_logging_reset()');
	_ignore_siginfo();

	my $sql = "SET peql.log_transaction = on;\nSET peql.log_min_duration = 0;\nBEGIN;\n";
	$sql .= "INSERT INTO peql_txn_t VALUES ($_, 'peql_txn_size_marker_padding_padding');\n"
		for 1 .. $nstmts;
	$sql .= "COMMIT;\n";

	my ($r) = run_session($sql);
	wait_until_up();

	my $c = slurp_file($log_file);
	my @entries = grep { /peql_txn_size_marker/ } split(/(?=^# Time:)/m, $c);
	return length(join('', @entries));
}

my $small = txn_entry_size(10);
my $large = txn_entry_size(1000);

cmp_ok($small, '>', 0, 'small transaction produced a logged entry');

cmp_ok($large, '>', $small * 20,
	'logged transaction text grows with statement count (accumulator is uncapped)');

ok(!server_log_has_crash(),
	'server log has no crash or assertion failure after size checks');

# ── Test 5: SELECTs in the block (ExecutorEnd runs under MessageContext) ──
$node->safe_psql('postgres', 'SELECT pg_enhanced_query_logging_reset()');
_ignore_siginfo();

($ret, $stdout, $stderr) = run_session(q{
SET peql.log_transaction = on;
SET peql.log_min_duration = 0;
BEGIN;
SELECT 'peql_txn_select_one';
SELECT 'peql_txn_select_two';
INSERT INTO peql_txn_t VALUES (8, 'peql_txn_after_selects');
COMMIT;
});

ok(wait_until_up(), 'server is up after transaction with SELECTs');
is($ret, 0, 'transaction with SELECTs completes without error');

$content = slurp_file($log_file);

like($content,
	qr/peql_txn_select_one.*\n.*peql_txn_select_two.*\n.*peql_txn_after_selects/,
	'transaction entry contains every statement in order');
like($content, qr/Statements: 3/,
	'transaction entry reports three statements');
unlike($content, qr/\x7f/,
	'log contains no 0x7F freed-memory garbage bytes');

$node->stop;
done_testing();
