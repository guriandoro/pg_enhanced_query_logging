use strict;
use warnings;
use File::Basename;
use lib dirname(__FILE__);
use PeqlNode;
use Test::More;

my $node = setup_peql_node();

# Use psql's \bind + \g to send queries through the extended query protocol
# so that queryDesc->params is populated and the extension can log them.
# Plain EXECUTE inlines parameter values via the simple protocol.

# ── Test 1: parameter values logged with log_parameter_values = on ──
my $content = reset_and_get_log($node, query_sql => q{
SET peql.log_parameter_values = on;
SELECT $1::int, $2::text \bind 42 'hello world' \g
});

like($content, qr/^# explain: Parameters: /m,
	"log_parameter_values=on: '# explain: Parameters:' line present");
unlike($content, qr/^# Parameters:/m,
	"log_parameter_values=on: no '# Parameters:' line");
like($content, qr/42/,
	"log_parameter_values=on: integer parameter value appears");
like($content, qr/hello world/,
	"log_parameter_values=on: text parameter value appears");

# The parameters line is part of the entry's header: it comes after the
# Query_time line and before "SET timestamp=" and the statement, so that
# nothing follows the statement terminator.  It starts with "# explain: ",
# so slow-log parsers skip it instead of reading its words as metrics.
like($content,
	qr/^# Query_time: .*\n(?:# .*\n)*# explain: Parameters: \$1 = '42', \$2 = 'hello world'\nSET timestamp=\d+;\nSELECT \$1::int, \$2::text\s*;\n/m,
	"log_parameter_values=on: parameters line sits in the header, before SET timestamp");
unlike($content, qr/;\n# (?:explain: )?Parameters:/,
	"log_parameter_values=on: no parameters line after a statement terminator");

# ── Test 2: multiple parameter types ──
$content = reset_and_get_log($node, query_sql => q{
SET peql.log_parameter_values = on;
SELECT $1::int, $2::text, $3::bool \bind 7 test true \g
});

like($content, qr/Parameters:.*7/,
	"multiple params: integer value appears");
like($content, qr/Parameters:.*test/,
	"multiple params: text value appears");

# ── Test 2b: values are escaped so they stay on one line and can't
# contain "#"; spaces and ':' are written as they are ──
$content = reset_and_get_log($node, query_sql => q{
SET peql.log_parameter_values = on;
SELECT $1::text, $2::text, $3::text \bind 'it''s a\tb' 'x # Time: y Rows_sent: 9 10:00:00' 'l1\nl2\\\\z' \g
});

like($content,
	qr/^# explain: Parameters: \$1 = 'it''s a\\tb', \$2 = 'x \\x23 Time: y Rows_sent: 9 10:00:00', \$3 = 'l1\\nl2\\\\z'$/m,
	"escaped params: quotes doubled, tab, newline, backslash and '#' escaped, spaces and ':' kept");

# ── Test 2c: readable values (timestamp, JSON) are written raw ──
$content = reset_and_get_log($node, query_sql => q{
SET peql.log_parameter_values = on;
SET timezone = 'UTC';
SELECT $1::timestamptz, $2::jsonb \bind '2026-01-01 00:00:00+00' '{"a": 1, "b": "x y"}' \g
});

like($content,
	qr/^# explain: Parameters: \$1 = '2026-01-01 00:00:00\+00', \$2 = '\{"a": 1, "b": "x y"\}'\nSET timestamp=/m,
	"readable params: timestamp and JSON values are written unchanged on one line");

# ── Test 3: parameters NOT logged when log_parameter_values = off ──
$content = reset_and_get_log($node, query_sql => q{
SET peql.log_parameter_values = off;
SELECT $1::int \bind 99 \g
});

unlike($content, qr/Parameters:/,
	"log_parameter_values=off: no parameters line");

$node->stop;
done_testing();
