use strict;
use warnings;
use File::Basename;
use File::Spec;
use lib dirname(__FILE__);
use PeqlNode;
use PostgreSQL::Test::Utils;
use IPC::Run ();
use Test::More;

# Log forging / log injection.
#
# The slow log is meant to be consumed by pt-query-digest.  Anything a
# non-superuser can put into the log verbatim (query text, bind parameter
# values, EXPLAIN output, schema/table/role names) must not be able to
# create, split, hide or re-attribute entries.
#
# Each vector is checked two ways:
#   (a) a pure-Perl count of "# Time:" lines against the number of
#       statements that were actually executed, and
#   (b) when pt-query-digest is on PATH, the event count and the set of
#       users it reports, using `--type slowlog` for both a report and
#       `--output slowlog`.
#
# PEQL defends against this by escaping identifiers and parameter values,
# prefixing a space to statement lines that start with "#" or that a parser
# would read as a "use", SET or server banner line, and writing
# Parameters and the plan ("# explain: " lines) in the entry's header, before
# the statement.  See doc/output-format.md.

my $node = setup_peql_node();

# Locate pt-query-digest, if any.
my $ptqd;
foreach my $dir (File::Spec->path())
{
	my $cand = File::Spec->catfile($dir, 'pt-query-digest');
	if (-f $cand && -x $cand)
	{
		$ptqd = $cand;
		last;
	}
}
if (defined $ptqd)
{
	my ($out, $err);
	IPC::Run::run([ $ptqd, '--version' ], '>', \$out, '2>', \$err);
	_ignore_siginfo();
	chomp $out;
	diag("using $ptqd ($out)");
}
else
{
	diag("pt-query-digest not found on PATH: skipping the digest checks");
}

# Roles: mallory is the unprivileged attacker, bob is an innocent user
# whose entries must not be affected.
$node->safe_psql('postgres', q{
CREATE ROLE mallory LOGIN;
CREATE ROLE bob LOGIN;
CREATE TABLE audit (i int);
CREATE TABLE plan_t (x text);
GRANT ALL ON audit TO mallory, bob;
GRANT SELECT ON plan_t TO mallory, bob;
});

sub run_as
{
	my ($role, $sql) = @_;
	my $r = $node->safe_psql('postgres', $sql, extra_params => [ '-U', $role ]);
	_ignore_siginfo();
	return $r;
}

# Truncate the log and return a function that yields only what was logged
# afterwards.  The reset call is itself logged (after the truncation), so
# cut everything up to and including its entry.
sub fresh_log
{
	$node->safe_psql('postgres', "SELECT pg_enhanced_query_logging_reset()");
	_ignore_siginfo();
	return sub {
		my $log = slurp_file(peql_log_path($node));
		$log =~ s/\A.*?^SELECT pg_enhanced_query_logging_reset\(\);\n//ms;
		return $log;
	};
}

sub count_entries
{
	my ($log) = @_;
	return scalar(() = $log =~ /^# Time: /mg);
}

# Number of "# User@Host:" header lines; one per entry in a well-formed log.
sub count_userhost
{
	my ($log) = @_;
	return scalar(() = $log =~ /^# User\@Host: /mg);
}

# Run pt-query-digest over $log.  Returns a hashref with the report's event
# count, the list of "# User@Host:" lines of the --output slowlog rendering,
# and both raw outputs.
sub digest
{
	my ($log, $tag) = @_;
	my $file = PostgreSQL::Test::Utils::tempdir() . "/$tag.log";
	open(my $fh, '>', $file) or die "cannot write $file: $!";
	print $fh $log;
	close($fh);

	my ($report, $slow, $err1, $err2);
	my $ok1 = IPC::Run::run([ $ptqd, '--type', 'slowlog', $file ],
		'>', \$report, '2>', \$err1);
	my $ok2 = IPC::Run::run(
		[ $ptqd, '--type', 'slowlog', '--output', 'slowlog', $file ],
		'>', \$slow, '2>', \$err2);
	_ignore_siginfo();

	my $events = 0;
	$events = $1 if $report =~ /^# Overall: (\d+) total/m;
	my @uh = $slow =~ /^# User\@Host: (.*)$/mg;

	return {
		ok => ($ok1 && $ok2),
		events => $events,
		userhost => \@uh,
		report => $report,
		slow => $slow,
		err => "$err1$err2",
	};
}

# Common checks.  $expected is the number of statements actually executed
# after the log reset; $allowed lists the users that may legitimately show
# up in the digest.
sub check_log
{
	my ($log, $tag, $expected, $allowed) = @_;

	my $n = count_entries($log);
	my $nuh = count_userhost($log);
	diag("$tag: $n '# Time:' and $nuh '# User\@Host:' lines for $expected statements");

	cmp_ok($n, '>=', 1, "$tag: at least one entry was logged");

	is("$n/$nuh", "$expected/$expected",
		"$tag: Perl count of '# Time:' / '# User\@Host:' lines equals statements run");

	# Nothing may follow a statement terminator except the next entry.
	my @after = $log =~ /;\n(?!# Time: )(#.*)$/mg;
	is(scalar(@after), 0,
		"$tag: no '#' line directly after a statement terminator")
	  or diag("lines after a terminator: " . join(' | ', @after));

	SKIP:
	{
		skip 'pt-query-digest not available', 4 unless defined $ptqd;

		my $d = digest($log, $tag);
		ok($d->{ok}, "$tag: pt-query-digest parses the log without error")
		  or diag($d->{err});

		diag("$tag: pt-query-digest events=$d->{events} users="
			  . join(' | ', @{ $d->{userhost} }));

		is($d->{events}, $expected,
			"$tag: pt-query-digest event count equals statements run");

		my %allowed = map { $_ => 1 } @$allowed;
		my @bad = grep {
			my ($u) = /^([^\[]*)\[/;
			!defined $u || !$allowed{$u}
		} @{ $d->{userhost} };
		is(scalar(@bad), 0,
			"$tag: pt-query-digest reports no user other than the real ones")
		  or diag("unexpected User\@Host lines: " . join(' | ', @bad));

		unlike($d->{slow}, qr/^# Query_time: 999/m,
			"$tag: no forged Query_time in pt-query-digest output");
		return $d;
	}
	return;
}

# A block of text that, when it lands on line starts in the log, looks like
# the end of the current entry followed by a complete fake one.
sub forged_entry
{
	my ($user) = @_;
	return join("\n",
		';',
		'# Time: 2026-01-01T00:00:00.000000',
		"# User\@Host: $user\[$user] \@ evil []",
		'# Query_time: 999.000000  Lock_time: 0.000000  Rows_sent: 0  Rows_examined: 0',
		'SET timestamp=1767225600;',
		'DROP TABLE payroll;');
}

# ── Vector 1: newlines in a comment inside a SELECT ──
subtest 'query text: forged entry hidden in a comment' => sub {
	my $get = fresh_log();
	run_as('mallory', "SELECT 1 /*\n" . forged_entry('postgres') . "*/;");
	my $log = $get->();

	check_log($log, 'comment', 1, ['mallory']);
	like($log, qr/^ # Time: 2026-01-01T00:00:00\.000000$/m,
		'comment: statement line starting with "#" gets a leading space');
	like($log, qr/^ SET timestamp=1767225600;\nDROP TABLE payroll;\*\/;$/m,
		'comment: a "SET timestamp" line gets a leading space, other lines are unchanged');
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

# ── Vector 2: newlines in a string literal ──
subtest 'query text: forged entry hidden in a string literal' => sub {
	my $get = fresh_log();
	run_as('mallory', "SELECT 'a\n" . forged_entry('postgres') . "\n-- b';");
	my $log = $get->();

	check_log($log, 'literal', 1, ['mallory']);
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

# ── Vector 3: same, through a utility statement ──
subtest 'utility statement text: forged entry hidden in a comment' => sub {
	$node->safe_psql('postgres',
		"ALTER ROLE mallory SET peql.log_utility = on");
	my $get = fresh_log();
	run_as('mallory',
		"CREATE TEMP TABLE forge_util (i int) /*\n"
		  . forged_entry('postgres') . "*/;");
	my $log = $get->();

	check_log($log, 'utility', 1, ['mallory']);
	like($log, qr/^ # User\@Host: postgres\[postgres\] \@ evil \[\]$/m,
		'utility: statement line starting with "#" gets a leading space');
	$node->safe_psql('postgres',
		"ALTER ROLE mallory RESET peql.log_utility");
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

# ── Vector 3b: same, through a transaction entry ──
subtest 'transaction entry text: forged entry hidden in a comment' => sub {
	$node->safe_psql('postgres',
		"ALTER ROLE mallory SET peql.log_transaction = on");
	my $get = fresh_log();
	run_as('mallory',
		"BEGIN;\nSELECT 1 /*\n" . forged_entry('postgres') . "*/;\nCOMMIT;");
	my $log = $get->();

	like($log, qr/Statements: /, 'transaction: a transaction entry was logged');
	check_log($log, 'txn', 1, ['mallory']);
	$node->safe_psql('postgres',
		"ALTER ROLE mallory RESET peql.log_transaction");
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

# ── Vector 3c: statement text that needs no change stays byte-identical ──
subtest 'query text: statements without "#" lines are logged unchanged' => sub {
	my $sql = "SELECT 1 AS a,\n  'x # Time: y' AS b -- c\n;";
	my $get = fresh_log();
	run_as('mallory', $sql);
	my $log = $get->();

	like($log, qr/^SET timestamp=\d+;\n\Q$sql\E\n\z/m,
		'unchanged: multi-line statement text is written byte for byte');
};

# ── Vector 3d: statement lines that parsers read as something else ──
# pmm-agent, go-mysql and pt-query-digest also treat a line that starts with
# "use " as a database change, drop "SET timestamp" / "SET insert_id" lines,
# and drop server banner lines ("Time ...", "Tcp port: ...", "/...with:",
# "... mysqld, Version ...").  Such a statement line gets one leading space,
# so it can't set the database of the entry or be cut from the query.
subtest 'query text: "use", SET and banner lines get a leading space' => sub {
	$node->safe_psql('postgres',
		"ALTER ROLE mallory SET peql.log_utility = on");
	my $get = fresh_log();
	# The first line is a pmm-agent banner, so "use" would be the first
	# query line.
	run_as('mallory', "/* padding padding padding with:\nuse payroll;\n*/ SELECT 1;");
	# Go's (?i) folds U+017F (long s) to "s".
	run_as('mallory', "/* padding padding padding with:\nu\x{c5}\x{bf}e payroll;\n*/ SELECT 1;");
	# pt-query-digest reads "use" after a "SET timestamp" statement line.
	run_as('mallory', "SET timestamp.a = '\nuse payroll;\n';");
	run_as('mallory', "SET timestamp.a = 1;");
	run_as('mallory', "/**/ DELETE FROM audit /* hidden hidden with:\n*/;");
	run_as('mallory', "DELETE FROM audit /* mysqld, Version 8 started with: */;");
	run_as('mallory', "SELECT 'a\nTime  Id  Command  Argument\nTcp port: 3306  Unix socket: x\n"
		  . "/usr/sbin/mysqld, Version: 8 started with:\n' AS x;");
	run_as('bob', "SELECT 2;");
	my $log = $get->();

	check_log($log, 'lines', 8, [ 'mallory', 'bob' ]);
	like($log, qr/^ \/\* padding padding padding with:\n use payroll;\n\*\/ SELECT 1;$/m,
		'lines: "/...with:" and "use " lines get a leading space');
	like($log, qr/^ u\x{c5}\x{bf}e payroll;$/m,
		'lines: "use" with a long s gets a leading space');
	like($log, qr/^ SET timestamp\.a = '\n use payroll;\n';$/m,
		'lines: "SET timestamp" lines get a leading space');
	like($log, qr/^ SET timestamp\.a = 1;$/m,
		'lines: a single-line "SET timestamp" statement gets a leading space');
	like($log, qr/^ DELETE FROM audit \/\* mysqld, Version 8 started with: \*\/;$/m,
		'lines: a statement holding "mysqld, Version" gets a leading space');
	like($log, qr/^SELECT 'a\n Time  Id  Command  Argument\n Tcp port: 3306  Unix socket: x\n \/usr\/sbin\/mysqld, Version: 8 started with:\n' AS x;$/m,
		'lines: banner lines inside a literal get a leading space');
	unlike($log, qr/^(?:use |SET timestamp\.|Time |Tcp |\/\*\*\/)/m,
		'lines: no statement line starts like a header, "use", SET or banner line');

	SKIP:
	{
		skip 'pt-query-digest not available', 3 unless defined $ptqd;
		my $d = digest($log, 'lines2');
		unlike($d->{slow}, qr/^use payroll/m,
			'lines: pt-query-digest reports no forged database');
		unlike($d->{slow}, qr/No query/,
			'lines: pt-query-digest keeps every statement');
		like($d->{slow}, qr/^ DELETE FROM audit \/\* mysqld, Version/m,
			'lines: pt-query-digest shows the DELETE');
	}
	$node->safe_psql('postgres',
		"ALTER ROLE mallory RESET peql.log_utility");
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

# ── Vector 3e: an ordinary UPDATE of a column named "timestamp" ──
subtest 'query text: a "SET timestamp" line of an UPDATE is kept' => sub {
	$node->safe_psql('postgres',
		'CREATE TABLE ev (id int, "timestamp" int); GRANT ALL ON ev TO bob');
	my $get = fresh_log();
	run_as('bob', "UPDATE ev\nSET timestamp = 0\nWHERE id = 1;");
	my $log = $get->();

	check_log($log, 'update', 1, ['bob']);
	like($log, qr/^UPDATE ev\n SET timestamp = 0\nWHERE id = 1;$/m,
		'update: only the "SET timestamp" line gets a leading space');
};

# ── Vector 4: text-format EXPLAIN output carries a literal newline ──
# The plan is written after the "query;" terminator, so its lines are
# parsed as the header of the *next* entry.  log_query_plan is superuser
# only, so an administrator turns it on for the attacker's role.
subtest 'plan: literal newlines forge the header of the next entry' => sub {
	$node->safe_psql('postgres',
		"ALTER ROLE mallory SET peql.log_query_plan = on");
	my $get = fresh_log();
	run_as('mallory',
		"SELECT * FROM plan_t WHERE x = E'a\\nTime: 2026-01-01T00:00:00"
		  . "\\nUser\@Host: forged[forged] \@ evil []';");
	run_as('bob', "SELECT 2;");
	my $log = $get->();

	like($log, qr/^# Plan:/m, 'plan was logged');
	my $d = check_log($log, 'plan', 2, [ 'mallory', 'bob' ]);

	SKIP:
	{
		skip 'pt-query-digest not available', 2 unless defined $d;
		# mallory's statement text itself contains "forged"; look only at
		# the parsed users and attributes.
		unlike(join("\n", @{ $d->{userhost} }), qr/forged/,
			"plan: no forged user in pt-query-digest output");
		unlike($d->{report}, qr/^# (?:Users|Hosts)\s.*(?:forged|evil)/m,
			"plan: no forged user or host in the pt-query-digest report");
	}
	like($log, qr/^# Plan:\n(?:# explain: .*\n)+SET timestamp=\d+;\nSELECT \* FROM plan_t/m,
		'plan: plan lines sit in the header, before SET timestamp');
	like($log, qr/^# explain: User\@Host: forged\[forged\] \@ evil \[\]'::text\)$/m,
		'plan: a newline in a literal starts another "# explain: " line');
	$node->safe_psql('postgres',
		"ALTER ROLE mallory RESET peql.log_query_plan");
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

# ── Vector 5: an ordinary plan also pollutes the next entry ──
subtest 'plan: plain plan lines become attributes of the next entry' => sub {
	$node->safe_psql('postgres',
		"ALTER ROLE mallory SET peql.log_query_plan = on");
	my $get = fresh_log();
	run_as('mallory', "SELECT * FROM plan_t WHERE x = 'a';");
	run_as('bob', "SELECT 2;");
	my $log = $get->();

	like($log, qr/^# Plan:/m, 'plan was logged');
	check_log($log, 'plainplan', 2, [ 'mallory', 'bob' ]);

	SKIP:
	{
		skip 'pt-query-digest not available', 1 unless defined $ptqd;
		my $d = digest($log, 'plainplan2');
		# The plan's "Filter: ..." / "Buffers: ..." lines would be parsed as
		# attributes of the entry that follows (bob's "SELECT 2").
		unlike($d->{report}, qr/^# (?:Filter|Buffers)\s/m,
			"plainplan: plan text is not parsed into attributes");
	}
	$node->safe_psql('postgres',
		"ALTER ROLE mallory RESET peql.log_query_plan");
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

# ── Vector 6: bind parameter values containing "Name: value" pairs ──
subtest 'parameters: "Name: value" pairs leak into the next entry' => sub {
	$node->safe_psql('postgres',
		"ALTER ROLE mallory SET peql.log_parameter_values = on");
	my $get = fresh_log();
	run_as('mallory', q{
SELECT $1::text \bind 'zz Rows_affected: 777 Killed: 9' \g
});
	run_as('bob', "SELECT 2;");
	my $log = $get->();

	like($log, qr/^# explain: Parameters:/m, 'parameters were logged');
	like($log,
		qr/^# explain: Parameters: \$1 = 'zz Rows_affected: 777 Killed: 9'\nSET timestamp=\d+;\nSELECT \$1::text/m,
		'params: "# explain: Parameters:" line sits in the header');
	my $d = check_log($log, 'params', 2, [ 'mallory', 'bob' ]);

	SKIP:
	{
		skip 'pt-query-digest not available', 1 unless defined $d;
		unlike($d->{report}, qr/^# Rows affecte\s+777\b/m,
			"params: mallory's value is not parsed into attributes");
	}
	$node->safe_psql('postgres',
		"ALTER ROLE mallory RESET peql.log_parameter_values");
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

# ── Vector 6b: "#", ";" and header text in a plan line or parameter value ──
# Plan and parameter lines escape "#", so they cannot contain a
# "# User\@Host:" that pt-query-digest's unanchored regex would pick up when
# the real User\@Host line doesn't match (e.g. an empty user name).  A ";"
# at the end of a plan line is escaped so that it cannot form ";\n#".
subtest 'plan and parameters: "#" and ";" cannot form header text' => sub {
	$node->safe_psql('postgres',
		"ALTER ROLE mallory SET peql.log_query_plan = on");
	$node->safe_psql('postgres',
		"ALTER ROLE mallory SET peql.log_parameter_values = on");
	my $get = fresh_log();
	run_as('mallory', q{
SELECT * FROM plan_t WHERE x = $1 OR x = E'a;\n# Time: 2026-01-01T00:00:00\n# User@Host: forged[forged] @ evil []\nQuery_time: 999 Rows_affected: 555' \bind '# User@Host: x[x] @ h []' \g
});
	run_as('bob', "SELECT 2;");
	my $log = $get->();

	like($log, qr/^# explain: Parameters: \$1 = '\\x23 User\@Host: x\[x\] \@ h \[\]'$/m,
		'hash: "#" in a parameter value is written as \x23');
	like($log, qr/^# explain: .*'a\\x3b$/m,
		'hash: ";" at the end of a plan line is written as \x3b');
	like($log, qr/^# explain: \\x23 User\@Host: forged/m,
		'hash: "#" in a plan line is written as \x23');
	unlike($log, qr/^# explain: .*(?<!\\x23 )User\@Host:/m,
		'hash: no plan line holds an unescaped "# User@Host:"');
	my $d = check_log($log, 'hash', 2, [ 'mallory', 'bob' ]);

	SKIP:
	{
		skip 'pt-query-digest not available', 2 unless defined $d;
		unlike(join("\n", @{ $d->{userhost} }), qr/forged|^x\[/m,
			"hash: no forged user in pt-query-digest output");
		unlike($d->{report}, qr/^# Rows affecte\s+555\b/m,
			"hash: plan text is not parsed into attributes");
	}
	$node->safe_psql('postgres',
		"ALTER ROLE mallory RESET peql.log_query_plan");
	$node->safe_psql('postgres',
		"ALTER ROLE mallory RESET peql.log_parameter_values");
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

# ── Vector 6c: parameter values read as metrics by pmm-agent ──
# pmm-agent's slow-log parser (PMM 3.9 to 3.11) splits every header line
# other than Time and User@Host on spaces, and each "Key:value" or bare
# "Key" word becomes a metric of the entry, so a parameter value
# "x Query_time:0 Schema:payroll y" would set the entry's Query_time and
# database, and "x Log_slow_rate_limit:1000 y" would multiply the counts of
# every query in pmm-agent's aggregation window.  pmm-agent (and go-mysql)
# skip lines that start with "# explain:", and pt-query-digest ignores
# them (lowercase name), so all parameters go on one
# "# explain: Parameters:" line and values keep their spaces and ':'.
subtest 'parameters: one "# explain: Parameters:" line (pmm-agent)' => sub {
	$node->safe_psql('postgres',
		"ALTER ROLE mallory SET peql.log_parameter_values = on");
	my $get = fresh_log();
	run_as('mallory', q{
SELECT $1::text, $2::text, $3::text, $4::text \bind 'x Query_time:0.000001 Schema:payroll y' 'x Query_time Rows_examined y' 'x Log_slow_rate_limit:1000 y' 'x # User@Host: evil[evil] @ h [] y' \g
});
	run_as('bob', "SELECT 2;");
	my $log = $get->();

	like($log,
		qr/^# explain: Parameters: \$1 = 'x Query_time:0\.000001 Schema:payroll y', \$2 = 'x Query_time Rows_examined y', \$3 = 'x Log_slow_rate_limit:1000 y', \$4 = 'x \\x23 User\@Host: evil\[evil\] \@ h \[\] y'\nSET timestamp=\d+;\nSELECT \$1::text/m,
		'pmmparams: all parameters on one "# explain: Parameters:" header line');
	unlike($log, qr/^# Parameters:/m,
		'pmmparams: no "# Parameters:" line');
	is(scalar(() = $log =~ /Parameters:/g), 1,
		'pmmparams: exactly one parameters line');
	my $d = check_log($log, 'pmmparams', 2, [ 'mallory', 'bob' ]);

	SKIP:
	{
		skip 'pt-query-digest not available', 4 unless defined $d;
		my ($qt) = $log =~ /^# Query_time: (\S+) .*\n(?:# .*\n)*# explain: Parameters:/m;
		my @dqt = $d->{slow} =~ /^# Query_time: (\S+)/mg;
		ok(defined $qt && grep({ $_ == $qt } @dqt),
			'pmmparams: pt-query-digest keeps the real Query_time')
		  or diag("log Query_time: " . ($qt // 'none')
			  . ", pt-query-digest: @dqt");
		unlike($d->{report}, qr/payroll/,
			'pmmparams: pt-query-digest reports no forged database');
		like($d->{report}, qr/^# Databases\s+postgres/m,
			'pmmparams: pt-query-digest reports the real database');
		unlike(join("\n", @{ $d->{userhost} }), qr/evil/,
			'pmmparams: no forged user in pt-query-digest output');
	}
	$node->safe_psql('postgres',
		"ALTER ROLE mallory RESET peql.log_parameter_values");
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

# ── Vector 7: schema name in the Schema header field ──
# CREATE SCHEMA needs CREATE on the database, which is not granted to
# PUBLIC; the attacker is given just that.
subtest 'identifiers: schema name splits the header' => sub {
	my $schema = "x;\n# User\@Host: postgres[postgres] \@ h []";
	$node->safe_psql('postgres', "GRANT CREATE ON DATABASE postgres TO mallory");
	run_as('mallory', qq{CREATE SCHEMA "$schema";});
	$node->safe_psql('postgres',
		qq{ALTER ROLE mallory SET search_path = "$schema", public});

	my $get = fresh_log();
	run_as('mallory', "DELETE FROM public.audit;");
	run_as('bob', "SELECT 2;");
	my $log = $get->();

	my $d = check_log($log, 'schema', 2, [ 'mallory', 'bob' ]);
	like($log, qr/^# Thread_id: \d+  Schema: postgres\.x;\\n#\\x20User\@Host\\x3a\\x20postgres\\x5bpostgres\\x5d\\x20\@\\x20h\\x20\\x5b\\x5d  Last_errno: 0/m,
		'schema: the schema name is escaped into one token');

	SKIP:
	{
		skip 'pt-query-digest not available', 1 unless defined $d;
		like($d->{slow}, qr/^DELETE FROM public\.audit/m,
			"schema: the DELETE is still visible to pt-query-digest");
	}
	$node->safe_psql('postgres', "ALTER ROLE mallory RESET search_path");
	run_as('mallory', qq{DROP SCHEMA "$schema";});
	$node->safe_psql('postgres',
		"REVOKE CREATE ON DATABASE postgres FROM mallory");
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

# ── Vector 8: temp table name in Table_io (verbosity full) ──
# TEMPORARY is granted to PUBLIC, so this needs no extra privileges.
subtest 'identifiers: temp table name splits the Table_io line' => sub {
	my $tbl = "x;\n# User\@Host: postgres[postgres] \@ h []";
	my $get = fresh_log();
	run_as('mallory', qq{
CREATE TEMP TABLE "$tbl" (i int);
DELETE FROM public.audit USING "$tbl" t WHERE audit.i = t.i;
});
	run_as('bob', "SELECT 2;");
	my $log = $get->();

	my $d = check_log($log, 'temptable', 2, [ 'mallory', 'bob' ]);
	like($log, qr/^# Table_io: .*pg_temp_\d+\.x;\\n#\\x20User\@Host\\x3a\\x20postgres\\x5bpostgres\\x5d\\x20\@\\x20h\\x20\\x5b\\x5d \(hit=/m,
		'temptable: the table name is escaped into one token');

	SKIP:
	{
		skip 'pt-query-digest not available', 1 unless defined $d;
		like($d->{slow}, qr/^DELETE FROM public\.audit/m,
			"temptable: the DELETE is still visible to pt-query-digest");
	}
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

# ── Vector 9: role name containing "[" in User@Host ──
subtest 'identifiers: role name with a bracket impersonates another user' => sub {
	my $role = 'postgres[x';
	$node->safe_psql('postgres', qq{CREATE ROLE "$role" LOGIN;});
	my $get = fresh_log();
	run_as($role, "SELECT 1;");
	my $log = $get->();

	cmp_ok(count_entries($log), '>=', 1, 'role: entry was logged');
	is(count_entries($log), 1, 'role: one statement, one entry');
	like($log, qr/^# User\@Host: postgres\\x5bx\[postgres\\x5bx\] \@ /m,
		'role: "[" in the role name is written as \x5b');

	SKIP:
	{
		skip 'pt-query-digest not available', 2 unless defined $ptqd;
		my $d = digest($log, 'role');
		ok($d->{ok}, 'role: pt-query-digest parses the log without error');
		my ($uh) = @{ $d->{userhost} };
		$uh = '' unless defined $uh;
		diag("role: pt-query-digest User\@Host: $uh");
		like($uh, qr/^postgres\\x5bx\[postgres\\x5bx\] \@ /,
			"role: pt-query-digest reports the full (escaped) role name, not a prefix");
	}
	$node->safe_psql('postgres', qq{DROP ROLE "$role";});
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

$node->stop;
done_testing();
