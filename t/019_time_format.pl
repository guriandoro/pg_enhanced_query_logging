use strict;
use warnings;
use File::Basename;
use lib dirname(__FILE__);
use PostgreSQL::Test::Utils;
use Test::More;
use Time::Local qw(timegm);
use PeqlNode;

# The "# Time:" line carries an explicit UTC offset and is written in
# log_timezone, not in the session's TimeZone:
#
#   # Time: 2026-11-30T15:37:52.551053+01:00
#
# PMM's slow-log parser (go-mysql) parses this line as RFC 3339 and gets no
# time at all without the offset. pt-query-digest reads the first 19
# characters.
#
# Every entry writer (query, utility, transaction) is checked, and the time
# on the line must be the same instant as the entry's "SET timestamp=".

my $node = setup_peql_node(extra_conf => q{
peql.log_utility = on
log_timezone = 'Asia/Kolkata'
timezone = 'America/Los_Angeles'
});
my $log_file = peql_log_path($node);

my $time_re = qr/(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)\.(\d{6})(Z|[+-]\d\d:\d\d)/;

# Split the log into entries and return, for each one, the raw "# Time:"
# value, its suffix, the instant it names (epoch seconds, with fraction) and
# the entry's "SET timestamp=" value.
sub parse_entries
{
	my ($content) = @_;
	my @out;
	foreach my $entry (split /(?=^# Time: )/m, $content)
	{
		next unless $entry =~ /^# Time: (.*)$/m;
		my $raw = $1;
		my %e = (raw => $raw, text => $entry);
		if ($raw =~ /^$time_re$/)
		{
			my ($y, $mo, $d, $h, $mi, $s, $us, $zone) =
			  ($1, $2, $3, $4, $5, $6, $7, $8);
			my $offset = 0;
			if ($zone ne 'Z')
			{
				my ($sign, $oh, $om) = $zone =~ /^([+-])(\d\d):(\d\d)$/;
				$offset = ($oh * 3600 + $om * 60) * ($sign eq '-' ? -1 : 1);
			}
			$e{zone} = $zone;
			$e{epoch} = timegm($s, $mi, $h, $d, $mo - 1, $y) - $offset
			  + $us / 1e6;
		}
		$e{stamp} = $1 if $entry =~ /^SET timestamp=(\d+);$/m;
		push @out, \%e;
	}
	return @out;
}

sub server_epoch
{
	return $node->safe_psql('postgres',
		'SELECT extract(epoch FROM clock_timestamp())');
}

# Run statements in one session and return the entries they logged and the
# server clock just before and after.
sub run_and_parse
{
	my ($sql) = @_;
	my $before = server_epoch();
	$node->safe_psql('postgres', 'SELECT pg_enhanced_query_logging_reset()');
	_ignore_siginfo();
	$node->safe_psql('postgres', $sql);
	_ignore_siginfo();
	# Read the log first, so the next query isn't in it.
	my $content = slurp_file($log_file);
	my $after = server_epoch();
	return ($before, $after, parse_entries($content));
}

# Check every entry: offset as expected, and the same instant as the
# server clock and as SET timestamp=.
sub check_entries
{
	my ($tag, $zone, $before, $after, @entries) = @_;
	ok(@entries > 0, "$tag: log has entries");
	foreach my $e (@entries)
	{
		my ($first) = $e->{text} =~ /^(?!#|SET timestamp)(.+)$/m;
		$first //= '?';
		like($e->{raw}, qr/^$time_re$/,
			"$tag: '# Time: $e->{raw}' is ISO 8601 with an offset ($first)");
		next unless defined $e->{epoch};
		is($e->{zone}, $zone, "$tag: offset is $zone ($first)");
		ok($e->{epoch} >= $before - 0.001 && $e->{epoch} <= $after + 0.001,
			"$tag: time $e->{epoch} is between server clock $before and $after ($first)");
		is(int($e->{epoch}), $e->{stamp},
			"$tag: time matches SET timestamp=$e->{stamp} ($first)");
	}
}

# ── Query, utility and transaction entries, in log_timezone ──
my ($before, $after, @entries) = run_and_parse(q{
SELECT 'peql_time_query';
CREATE TABLE peql_time_util (i int);
SET peql.log_transaction = on;
BEGIN;
INSERT INTO peql_time_util VALUES (1);
SELECT 'peql_time_txn';
COMMIT;
});
check_entries('Asia/Kolkata', '+05:30', $before, $after, @entries);
ok((grep { $_->{text} =~ /^SELECT 'peql_time_query';$/m } @entries),
	'query entry was logged');
ok((grep { $_->{text} =~ /^CREATE TABLE peql_time_util/m } @entries),
	'utility entry was logged');
ok((grep { $_->{text} =~ /Statements: 2/ && $_->{text} =~ /peql_time_txn/ } @entries),
	'transaction entry was logged');

# ── The session's TimeZone doesn't change the line ──
($before, $after, @entries) = run_and_parse(q{
SET TimeZone = 'Pacific/Chatham';
SELECT 'peql_time_chatham';
});
check_entries('session TimeZone ignored', '+05:30', $before, $after, @entries);

# ── A negative offset, and UTC ──
foreach my $case (['America/Sao_Paulo', '-03:00'], ['UTC', '+00:00'])
{
	my ($tz, $zone) = @$case;
	$node->safe_psql('postgres', "ALTER SYSTEM SET log_timezone = '$tz'");
	_ignore_siginfo();
	$node->reload;
	_ignore_siginfo();
	($before, $after, @entries) =
	  run_and_parse("SELECT 'peql_time_$zone'");
	check_entries($tz, $zone, $before, $after, @entries);
}

# ── pt-query-digest still reads the time, when it is installed ──
SKIP:
{
	my $ptqd = `which pt-query-digest 2>/dev/null`;
	chomp $ptqd;
	skip 'pt-query-digest not installed', 2 unless $ptqd && -x $ptqd;

	$node->safe_psql('postgres', "ALTER SYSTEM SET log_timezone = 'Asia/Kolkata'");
	_ignore_siginfo();
	$node->reload;
	_ignore_siginfo();
	($before, $after, @entries) = run_and_parse("SELECT 'peql_time_ptqd'");
	my ($prefix) = $entries[0]{raw} =~ /^(\S{19})/;

	my $report = `$ptqd --type slowlog $log_file 2>&1`;
	like($report, qr/^# Overall: \d+ total/m, 'pt-query-digest parses the log');
	like($report, qr/^# Time range: (?:all events occurred at |)\Q$prefix\E/m,
		"pt-query-digest reports the time range from '# Time:' ($prefix)");
}

$node->stop;
done_testing();
