use strict;
use warnings;
use File::Basename;
use lib dirname(__FILE__);
use PeqlNode;
use Test::More;

# Rows_examined should mirror MySQL semantics: every row a scan node read,
# including rows the scan then rejected with a filter, not only the rows the
# node passed upwards.

my $node = setup_peql_node();

$node->safe_psql('postgres', q{
CREATE TABLE rx_seq AS SELECT g AS id, g AS v FROM generate_series(1, 1000) g;
ANALYZE rx_seq;

CREATE TABLE rx_idx AS
	SELECT g AS id, g % 10 AS a, g AS b FROM generate_series(1, 1000) g;
CREATE INDEX rx_idx_a ON rx_idx (a);
ANALYZE rx_idx;
});

sub rows_fields
{
	my ($content, $marker) = @_;
	foreach my $entry (split /(?=^# Time: )/m, $content)
	{
		next unless $entry =~ /\Q$marker\E/;
		if ($entry =~ /Rows_sent: (\d+)\s+Rows_examined: (\d+)/)
		{
			return ($1, $2, $entry);
		}
	}
	return (undef, undef, '');
}

# ── Test 1: sequential scan, filter keeps 1 row out of 1000 ──
my $content = reset_and_get_log($node, query_sql => q{
SET peql.log_verbosity = 'full';
SET enable_indexscan = off;
SET enable_bitmapscan = off;
SELECT /* rx_seq_marker */ * FROM rx_seq WHERE v = 500;
});

my ($sent, $examined, $entry) = rows_fields($content, 'rx_seq_marker');
ok(defined $sent, "seq scan: log entry found");
is($sent, 1, "seq scan: Rows_sent is 1");
like($entry, qr/Full_scan: Yes/, "seq scan: Full_scan is Yes");

{
	local $TODO = 'Rows_examined only counts rows returned by a scan node, '
		. 'not rows removed by its filter';
	cmp_ok($examined // -1, '>=', 1000,
		"seq scan with 1-row filter: Rows_examined covers all 1000 rows read");
}

# ── Test 2: index scan on a non-selective index plus an extra filter ──
# The index on (a) returns 100 rows (a = 3); the filter on b keeps one.
$content = reset_and_get_log($node, query_sql => q{
SET peql.log_verbosity = 'full';
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SELECT /* rx_idx_marker */ * FROM rx_idx WHERE a = 3 AND b = 503;
});

($sent, $examined, $entry) = rows_fields($content, 'rx_idx_marker');
ok(defined $sent, "index scan: log entry found");
is($sent, 1, "index scan: Rows_sent is 1");

{
	local $TODO = 'Rows_examined only counts rows returned by a scan node, '
		. 'not rows removed by its filter';
	cmp_ok($examined // -1, '>=', 100,
		"index scan with extra filter: Rows_examined covers the 100 rows the index returned");
}

# ── Test 3: sanity, server still up and no filter means no difference ──
$content = reset_and_get_log($node, query_sql => q{
SET peql.log_verbosity = 'full';
SELECT /* rx_all_marker */ count(*) FROM rx_seq;
});
($sent, $examined) = rows_fields($content, 'rx_all_marker');
cmp_ok($examined // -1, '>=', 1000,
	"unfiltered scan: Rows_examined covers all rows");

is($node->safe_psql('postgres', 'SELECT 1'), '1', "server still up");

$node->stop;
done_testing();
