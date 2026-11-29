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
# The assertions that demonstrate a known bug are wrapped in TODO blocks
# so that the suite stays green while the bug exists and reports
# "unexpectedly succeeded" once it is fixed.  Checks that must hold in any
# case (the server survives, the legitimate statements were logged, and
# pt-query-digest runs successfully on the log) are outside TODO.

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
	my ($log, $tag, $expected, $allowed, %opts) = @_;
	# strict: these generic checks are expected to hold (no known bug)
	my $todo = $opts{strict} ? undef : 'log entries can be forged through user-controlled text';
	# Some vectors corrupt the entries without changing the event count, or
	# without introducing a foreign user; keep those checks as plain
	# regression guards.
	my $todo_events = $opts{strict_events} ? undef : $todo;
	my $todo_users = $opts{strict_users} ? undef : $todo;

	my $n = count_entries($log);
	my $nuh = count_userhost($log);
	diag("$tag: $n '# Time:' and $nuh '# User\@Host:' lines for $expected statements");

	cmp_ok($n, '>=', 1, "$tag: at least one entry was logged");

	TODO:
	{
		local $TODO = $todo;
		is("$n/$nuh", "$expected/$expected",
			"$tag: Perl count of '# Time:' / '# User\@Host:' lines equals statements run");
	}

	SKIP:
	{
		skip 'pt-query-digest not available', 3 unless defined $ptqd;

		my $d = digest($log, $tag);
		ok($d->{ok}, "$tag: pt-query-digest parses the log without error")
		  or diag($d->{err});

		diag("$tag: pt-query-digest events=$d->{events} users="
			  . join(' | ', @{ $d->{userhost} }));

		TODO:
		{
			local $TODO = $todo_events;
			is($d->{events}, $expected,
				"$tag: pt-query-digest event count equals statements run");
		}

		TODO:
		{
			local $TODO = $todo_users;
			my %allowed = map { $_ => 1 } @$allowed;
			my @bad = grep {
				my ($u) = /^([^\[]*)\[/;
				!defined $u || !$allowed{$u}
			} @{ $d->{userhost} };
			is(scalar(@bad), 0,
				"$tag: pt-query-digest reports no user other than the real ones")
			  or diag("unexpected User\@Host lines: " . join(' | ', @bad));
		}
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
	$node->safe_psql('postgres',
		"ALTER ROLE mallory RESET peql.log_utility");
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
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
	my $d = check_log($log, 'plan', 2, [ 'mallory', 'bob' ],
		strict_events => 1);

	SKIP:
	{
		skip 'pt-query-digest not available', 1 unless defined $d;
		TODO:
		{
			local $TODO = 'plan lines after the query terminator pollute the next entry';
			unlike($d->{slow}, qr/forged/,
				"plan: no forged user in pt-query-digest output");
		}
	}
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
	check_log($log, 'plainplan', 2, [ 'mallory', 'bob' ], strict => 1);

	SKIP:
	{
		skip 'pt-query-digest not available', 1 unless defined $ptqd;
		my $d = digest($log, 'plainplan2');
		# The plan's "Filter: ..." / "Buffers: ..." lines would be parsed as
		# attributes of the entry that follows (bob's "SELECT 2").
		TODO:
		{
			local $TODO = 'plan lines after the query terminator pollute the next entry';
			unlike($d->{report}, qr/^# (?:Filter|Buffers)\s/m,
				"plainplan: plan text is not parsed into attributes");
		}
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

	like($log, qr/^# Parameters:/m, 'parameters were logged');
	my $d = check_log($log, 'params', 2, [ 'mallory', 'bob' ], strict => 1);

	SKIP:
	{
		skip 'pt-query-digest not available', 1 unless defined $d;
		TODO:
		{
			local $TODO = 'parameter values after the query terminator pollute the next entry';
			unlike($d->{report}, qr/^# Rows affecte\s+777\b/m,
				"params: mallory's value is not parsed into attributes");
		}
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

	my $d = check_log($log, 'schema', 2, [ 'mallory', 'bob' ],
		strict_users => 1);

	SKIP:
	{
		skip 'pt-query-digest not available', 1 unless defined $d;
		TODO:
		{
			local $TODO = 'identifiers are written unescaped into header lines';
			like($d->{slow}, qr/^DELETE FROM public\.audit/m,
				"schema: the DELETE is still visible to pt-query-digest");
		}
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

	my $d = check_log($log, 'temptable', 2, [ 'mallory', 'bob' ],
		strict_events => 1, strict_users => 1);

	SKIP:
	{
		skip 'pt-query-digest not available', 1 unless defined $d;
		TODO:
		{
			local $TODO = 'identifiers are written unescaped into header lines';
			like($d->{slow}, qr/^DELETE FROM public\.audit/m,
				"temptable: the DELETE is still visible to pt-query-digest");
		}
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

	SKIP:
	{
		skip 'pt-query-digest not available', 2 unless defined $ptqd;
		my $d = digest($log, 'role');
		ok($d->{ok}, 'role: pt-query-digest parses the log without error');
		my ($uh) = @{ $d->{userhost} };
		$uh = '' unless defined $uh;
		diag("role: pt-query-digest User\@Host: $uh");
		TODO:
		{
			local $TODO = 'identifiers are written unescaped into header lines';
			like($uh, qr/^\Q$role\E\[/,
				"role: pt-query-digest reports the full role name, not a prefix");
		}
	}
	$node->safe_psql('postgres', qq{DROP ROLE "$role";});
	ok($node->safe_psql('postgres', 'SELECT 1') eq '1', 'server still up');
};

$node->stop;
done_testing();
