use strict;
use warnings;
use File::Basename;
use lib dirname(__FILE__);
use PeqlNode;
use Test::More;

# Statements run inside a function must not disturb the per-query state
# (Query_id, Plan_time, wait event samples) of the top-level query that
# called the function.

my $node = setup_peql_node(extra_conf => q{
compute_query_id = on
peql.track_planning = on
peql.track_wait_events = on
});

$node->safe_psql('postgres', q{
CREATE TABLE nest_t AS SELECT g AS id FROM generate_series(1, 100) g;
ANALYZE nest_t;

-- Real SQL statement first, then the sleep.  PL/pgSQL simple expressions
-- such as PERFORM pg_sleep() bypass the executor, but SELECT ... INTO
-- does not, so it runs through ExecutorStart/ExecutorEnd.
CREATE FUNCTION nest_sleep_after() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
	SELECT count(*) INTO n FROM nest_t;
	PERFORM pg_sleep(0.05);
	RETURN n;
END $$;

-- Sleep first, then a real SQL statement.
CREATE FUNCTION nest_sleep_before() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
	PERFORM pg_sleep(0.05);
	SELECT count(*) INTO n FROM nest_t;
	RETURN n;
END $$;
});

sub entry_for
{
	my ($content, $marker) = @_;
	foreach my $entry (split /(?=^# Time: )/m, $content)
	{
		return $entry if $entry =~ /\Q$marker\E/ && $entry !~ /CREATE FUNCTION/;
	}
	return '';
}

# ── Test 0: control, a plain top-level query gets all three values ──
my $content = reset_and_get_log($node, query_sql => q{
SELECT /* nest_plain_marker */ count(*) FROM nest_t, pg_sleep(0.05);
});
my $entry = entry_for($content, 'nest_plain_marker');
like($entry, qr/^# Query_id: -?\d+$/m, "control: plain query has Query_id");
like($entry, qr/^# Plan_time: [\d.]+$/m, "control: plain query has Plan_time");
like($entry, qr/^# Wait_events:.*Timeout:PgSleep=\d+/m,
	"control: plain query has wait samples");

# ── Test 1: log_nested off, nested statement runs before the sleep ──
$content = reset_and_get_log($node, query_sql => q{
SET peql.log_nested = off;
SELECT /* nest_after_marker */ nest_sleep_after();
});
$entry = entry_for($content, 'nest_after_marker');

ok($entry ne '', "log_nested=off: outer query entry found");
unlike($entry, qr/nest_t/, "log_nested=off: nested statement not logged");

{
	local $TODO = 'a nested statement ending clears the outer query\'s '
		. 'Query_id, Plan_time and wait sampling';
	like($entry, qr/^# Query_id: -?\d+$/m,
		"log_nested=off: outer entry has Query_id");
	like($entry, qr/^# Plan_time: [\d.]+$/m,
		"log_nested=off: outer entry has Plan_time");
	like($entry, qr/^# Wait_events:.*Timeout:PgSleep=\d+/m,
		"log_nested=off: outer entry has wait samples taken after the nested statement");
}

# ── Test 2: control, sleep happens before the nested statement ──
# Samples collected before the nested statement ends are kept.
$content = reset_and_get_log($node, query_sql => q{
SET peql.log_nested = off;
SELECT /* nest_before_marker */ nest_sleep_before();
});
$entry = entry_for($content, 'nest_before_marker');
ok($entry ne '', "sleep before nested: outer query entry found");
like($entry, qr/^# Wait_events:.*Timeout:PgSleep=\d+/m,
	"sleep before nested: wait samples taken before the nested statement are kept");

# ── Test 3: log_nested on, nested statement runs after the sleep ──
# The nested ExecutorStart restarts wait sampling and wipes the outer samples.
$content = reset_and_get_log($node, query_sql => q{
SET peql.log_nested = on;
SELECT /* nest_on_marker */ nest_sleep_before();
});
$entry = entry_for($content, 'nest_on_marker');
ok($entry ne '', "log_nested=on: outer query entry found");

{
	local $TODO = 'with log_nested on, a nested statement starting resets '
		. 'the outer query\'s wait samples';
	like($entry, qr/^# Wait_events:.*Timeout:PgSleep=\d+/m,
		"log_nested=on: outer entry keeps wait samples taken before the nested statement");
}

is($node->safe_psql('postgres', 'SELECT 1'), '1', "server still up");

$node->stop;
done_testing();
