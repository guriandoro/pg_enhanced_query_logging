use strict;
use warnings;
use File::Basename;
use lib dirname(__FILE__);
use PeqlNode;
use Test::More;

my $node = setup_peql_node();

$node->safe_psql('postgres', q{
CREATE TABLE plan_test AS SELECT generate_series(1, 1000) AS id;
ANALYZE plan_test;
});

# ── Test 1: text-format plan with log_query_plan = on ──
my $content = reset_and_get_log($node, query_sql => q{
SET peql.log_query_plan = on;
SET peql.log_query_plan_format = 'text';
SELECT count(*) FROM plan_test WHERE id > 500;
});

like($content, qr/Plan:/,
	"log_query_plan=on (text): Plan line present");
like($content, qr/Seq Scan|Index Scan|Bitmap/i,
	"log_query_plan=on (text): EXPLAIN node type present");

# The plan is part of the entry's header: "# Plan:" followed by one
# "# explain: " line per plan line, all before "SET timestamp=" and the
# statement, so that nothing follows the statement terminator.
like($content,
	qr/^# Plan:\n(?:# explain: .*\n)+SET timestamp=\d+;\nSELECT count\(\*\) FROM plan_test WHERE id > 500;\n(?:# Time: |\z)/m,
	"log_query_plan=on (text): plan sits in the header, before SET timestamp");
like($content, qr/^# explain: (?:Aggregate|Finalize Aggregate)/m,
	"log_query_plan=on (text): plan lines carry the '# explain: ' prefix");
unlike($content, qr/;\n# (?:Plan:|explain:)/,
	"log_query_plan=on (text): no plan line after a statement terminator");

# ── Test 2: JSON-format plan ──
$content = reset_and_get_log($node, query_sql => q{
SET peql.log_query_plan = on;
SET peql.log_query_plan_format = 'json';
SELECT count(*) FROM plan_test WHERE id > 500;
});

like($content, qr/Plan:/,
	"log_query_plan=on (json): Plan line present");
like($content, qr/"Node Type"/,
	"log_query_plan=on (json): JSON plan contains Node Type key");
{
	my ($plan) = $content =~ /^# Plan:\n((?:# .*\n)+?)SET timestamp=/m;
	ok(defined $plan && $plan !~ /^(?!# explain: )/m,
		"log_query_plan=on (json): every plan line has the '# explain: ' prefix");
}

# ── Test 3: plan NOT logged when log_query_plan = off ──
$content = reset_and_get_log($node, query_sql => q{
SET peql.log_query_plan = off;
SELECT count(*) FROM plan_test WHERE id > 500;
});

unlike($content, qr/Plan:/,
	"log_query_plan=off: no Plan line");

$node->safe_psql('postgres', 'DROP TABLE plan_test');
$node->stop;
done_testing();
