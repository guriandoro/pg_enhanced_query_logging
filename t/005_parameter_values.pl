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

like($content, qr/Parameters:/,
	"log_parameter_values=on: Parameters line present");
like($content, qr/42/,
	"log_parameter_values=on: integer parameter value appears");
like($content, qr/hello world/,
	"log_parameter_values=on: text parameter value appears");

# The Parameters line is part of the entry's header: it comes after the
# Query_time line and before "SET timestamp=" and the statement, so that
# nothing follows the statement terminator.
like($content,
	qr/^# Query_time: .*\n(?:# .*\n)*# Parameters: \$1 = '42', \$2 = 'hello world'\nSET timestamp=\d+;\nSELECT \$1::int, \$2::text\s*;\n/m,
	"log_parameter_values=on: Parameters line sits in the header, before SET timestamp");
unlike($content, qr/;\n# Parameters:/,
	"log_parameter_values=on: no Parameters line after a statement terminator");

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
# contain header fields ("# Word:" or "Word: value") ──
$content = reset_and_get_log($node, query_sql => q{
SET peql.log_parameter_values = on;
SELECT $1::text, $2::text \bind 'it''s a\tb' 'x # Time: y Rows_sent: 9 10:00:00' \g
});

like($content,
	qr/^# Parameters: \$1 = 'it''s a\\tb', \$2 = 'x \\x23 Time:\\x20y Rows_sent:\\x209 10:00:00'$/m,
	"escaped params: quotes doubled, tab, '#' and ': ' escaped, other colons kept");

# ── Test 3: parameters NOT logged when log_parameter_values = off ──
$content = reset_and_get_log($node, query_sql => q{
SET peql.log_parameter_values = off;
SELECT $1::int \bind 99 \g
});

unlike($content, qr/Parameters:/,
	"log_parameter_values=off: no Parameters line");

$node->stop;
done_testing();
