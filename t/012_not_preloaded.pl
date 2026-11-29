use strict;
use warnings;
use File::Basename;
use lib dirname(__FILE__);
use PeqlNode;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# The library loaded WITHOUT shared_preload_libraries (CREATE EXTENSION,
# LOAD, session_preload_libraries or a direct function call) never gets its
# shared memory segment.  In that mode the module only defines its GUCs and
# installs no hooks: queries run normally and nothing is logged, and the SQL
# functions fail with a clear error instead of crashing the server.
#
# Each step below runs in a fresh session and checks that the server is still
# up and that no backend was killed by a signal.  The test cluster runs with
# restart_after_crash = off, so a crash would take the server down; the test
# starts it again before the next step so later steps still run.

my $node = PostgreSQL::Test::Cluster->new('notpreloaded');
$node->init;
$node->append_conf('postgresql.conf', q{
logging_collector = on
log_directory = 'log'
peql.enabled = on
peql.log_min_duration = 0
peql.log_filename = 'peql-slow.log'
});
$node->start;

my $peql_log = peql_log_path($node);

# Number of "killed by signal" / assertion messages in the server log.
sub crash_count
{
	my $srv_log = slurp_file($node->logfile);
	for my $f (glob($node->data_dir . '/log/*.log'))
	{
		next if $f =~ /peql-slow/;
		$srv_log .= slurp_file($f);
	}
	my @m = ($srv_log =~ /terminated by signal|TRAP:/g);
	return scalar @m;
}

# Run one step.  Returns (survived, exit code, stdout, stderr).  Starts the
# server again if it went down.
sub run_step
{
	my ($sql) = @_;
	my $before = crash_count();

	my ($ret, $stdout, $stderr) = $node->psql('postgres', $sql);
	_ignore_siginfo();

	my $up = $node->psql('postgres', 'SELECT 1');
	_ignore_siginfo();
	my $alive = (defined $up && $up == 0);
	if (!$alive)
	{
		# Clear the harness's idea that the node is running, then restart.
		$node->stop('immediate', fail_ok => 1);
		$node->start;
	}
	_ignore_siginfo();

	return ($alive && crash_count() == $before, $ret, $stdout, $stderr);
}

my $not_loaded_re =
  qr/ERROR:  pg_enhanced_query_logging must be loaded via "shared_preload_libraries"/;

my ($ok, $ret, $out, $err);

($ok, $ret, $out, $err) = run_step('CREATE EXTENSION pg_enhanced_query_logging');
ok($ok, 'server survives CREATE EXTENSION without preload');
is($ret, 0, 'CREATE EXTENSION succeeds without preload');

($ok, $ret, $out, $err) =
  run_step('SELECT * FROM pg_enhanced_query_logging_stats()');
ok($ok, 'server survives stats() without preload');
isnt($ret, 0, 'stats() fails without preload');
like($err, $not_loaded_re, 'stats() reports it must be preloaded');

($ok, $ret, $out, $err) = run_step('SELECT pg_enhanced_query_logging_reset()');
ok($ok, 'server survives reset() without preload');
isnt($ret, 0, 'reset() fails without preload');
like($err, $not_loaded_re, 'reset() reports it must be preloaded');

($ok, $ret, $out, $err) = run_step(q{
LOAD 'pg_enhanced_query_logging';
SET peql.log_min_duration = 0;
SELECT 'peql_not_preloaded_marker';
});
ok($ok, 'server survives LOAD and a query without preload');
is($ret, 0, 'LOAD and a query run normally without preload');
like($out, qr/peql_not_preloaded_marker/, 'query after LOAD returns its row');

$node->safe_psql('postgres',
	q{ALTER DATABASE postgres SET session_preload_libraries = 'pg_enhanced_query_logging'});
_ignore_siginfo();
($ok, $ret, $out, $err) = run_step(q{
SET peql.log_min_duration = 0;
SELECT 'peql_not_preloaded_marker_2';
});
ok($ok, 'server survives a query with session_preload_libraries');
is($ret, 0, 'query with session_preload_libraries runs normally');
like($out, qr/peql_not_preloaded_marker_2/,
	'query with session_preload_libraries returns its row');

# Nothing may have been logged by any of the steps above.
my $logged = -e $peql_log ? slurp_file($peql_log) : '';
unlike($logged, qr/peql_not_preloaded_marker/,
	'nothing is logged when the library is not preloaded');

$node->stop('immediate', fail_ok => 1);
done_testing();
