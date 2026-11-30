use strict;
use warnings;
use File::Basename;
use lib dirname(__FILE__);
use PeqlNode;
use Test::More;

# The extension requests per-node instrumentation for every query, so it
# asks only for what the log entry reads: nothing per-node at minimal and
# standard verbosity, row and buffer counts at full verbosity, and per-node
# timing only when peql.log_query_plan is on.  These tests check that each
# field fed by per-node instrumentation is still populated at each level.

my $node = setup_peql_node();

$node->safe_psql('postgres', q{
CREATE TABLE instr_test AS SELECT generate_series(1, 1000) AS id;
ANALYZE instr_test;
});

my $query = 'SELECT count(*) FROM instr_test WHERE id > 0';

# Return the entry for $query from a log, so the reset entry is ignored.
sub entry_for {
	my ($content) = @_;
	my @entries = split /(?=^# Time:)/m, $content;
	my @match = grep { /FROM instr_test WHERE id > 0/ } @entries;
	return @match ? $match[-1] : '';
}

# ── Test 1: standard verbosity, no plan: Rows_examined falls back ──
my $entry = entry_for(reset_and_get_log($node, query_sql => qq{
SET peql.log_verbosity = 'standard';
SET peql.log_query_plan = off;
$query;
}));

like($entry, qr/^# Query_time: [\d.]+\s+Lock_time: [\d.]+\s+Rows_sent: 1\s+Rows_examined: 1$/m,
	"standard: Rows_examined equals Rows_sent without the plan walker");
unlike($entry, qr/^# Plan:/m, "standard: no plan");
unlike($entry, qr/^# Table_io:/m, "standard: no Table_io");

# ── Test 2: full verbosity, no plan: per-node rows and buffers ──
$entry = entry_for(reset_and_get_log($node, query_sql => qq{
SET peql.log_verbosity = 'full';
SET peql.log_query_plan = off;
$query;
}));

like($entry, qr/Rows_sent: 1\s+Rows_examined: 1000$/m,
	"full: Rows_examined counts the rows the scan read");
like($entry, qr/^# Full_scan: Yes\b/m, "full: Full_scan detected");
like($entry, qr/^# Table_io: public\.instr_test \(hit=[1-9]\d* read=\d+\)/m,
	"full: Table_io attributes buffer hits to the table");
unlike($entry, qr/^# Plan:/m, "full: no plan");

# ── Test 3: standard verbosity with plan: per-node timing is measured ──
$entry = entry_for(reset_and_get_log($node, query_sql => qq{
SET peql.log_verbosity = 'standard';
SET peql.log_query_plan = on;
SET peql.log_query_plan_format = 'text';
$query;
}));

my ($t_total) = $entry =~ /Seq Scan on instr_test[^\n]*actual time=[\d.]+\.\.([\d.]+)/;
ok(defined $t_total && $t_total > 0,
	"standard + plan: Seq Scan has a non-zero actual time")
  or diag($entry);

# ── Test 4: full verbosity with plan: timing and buffers in the plan ──
$entry = entry_for(reset_and_get_log($node, query_sql => qq{
SET peql.log_verbosity = 'full';
SET peql.log_query_plan = on;
SET peql.log_query_plan_format = 'text';
$query;
}));

($t_total) = $entry =~ /Seq Scan on instr_test[^\n]*actual time=[\d.]+\.\.([\d.]+)/;
ok(defined $t_total && $t_total > 0,
	"full + plan: Seq Scan has a non-zero actual time")
  or diag($entry);
like($entry, qr/^# explain:\s+Buffers: shared hit=\d+/m,
	"full + plan: plan shows buffer usage");
like($entry, qr/Rows_sent: 1\s+Rows_examined: 1000$/m,
	"full + plan: Rows_examined counts the rows the scan read");

$node->safe_psql('postgres', 'DROP TABLE instr_test');
$node->stop;
done_testing();
