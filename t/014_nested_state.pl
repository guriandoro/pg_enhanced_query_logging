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

-- A nested statement fails and is caught, then the sleep.
CREATE FUNCTION nest_error_then_sleep() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
	BEGIN
		SELECT 1 / (id - id) INTO n FROM nest_t LIMIT 1;
	EXCEPTION WHEN division_by_zero THEN
		n := 0;
	END;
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

like($entry, qr/^# Query_id: -?\d+$/m,
	"log_nested=off: outer entry has Query_id");
like($entry, qr/^# Plan_time: [\d.]+$/m,
	"log_nested=off: outer entry has Plan_time");
like($entry, qr/^# Wait_events:.*Timeout:PgSleep=\d+/m,
	"log_nested=off: outer entry has wait samples taken after the nested statement");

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

like($entry, qr/^# Wait_events:.*Timeout:PgSleep=\d+/m,
	"log_nested=on: outer entry keeps wait samples taken before the nested statement");

# The nested statement is logged as its own entry, with its own Query_id.
my $nested = entry_for($content, 'FROM nest_t');
my ($outer_id) = $entry =~ /^# Query_id: (-?\d+)$/m;
my ($nested_id) = $nested =~ /^# Query_id: (-?\d+)$/m;
ok(defined $outer_id && defined $nested_id && $outer_id ne $nested_id,
	"log_nested=on: nested entry has its own Query_id");

# ── Test 4: a nested statement fails inside an EXCEPTION block ──
# Its state must be dropped without touching the outer query's state.
foreach my $nested_on ('off', 'on')
{
	$content = reset_and_get_log($node, query_sql => qq{
SET peql.log_nested = $nested_on;
SELECT /* nest_err_marker */ nest_error_then_sleep();
});
	$entry = entry_for($content, 'nest_err_marker');
	ok($entry ne '', "nested error, log_nested=$nested_on: outer query entry found");
	like($entry, qr/^# Query_id: -?\d+$/m,
		"nested error, log_nested=$nested_on: outer entry has Query_id");
	like($entry, qr/^# Plan_time: [\d.]+$/m,
		"nested error, log_nested=$nested_on: outer entry has Plan_time");
	like($entry, qr/^# Wait_events:.*Timeout:PgSleep=\d+/m,
		"nested error, log_nested=$nested_on: outer entry has wait samples after the error");
}

is($node->safe_psql('postgres', 'SELECT 1'), '1', "server still up");

$node->stop;
done_testing();
