#!/usr/local/bin/perl -w
#
# Copyright (c) 2026 Dan Langille
#
# Fill port_impact: how many ports need each port, at every level
# (https://github.com/FreshPorts/freshports/issues/581).
# Run daily from periodic daily/239.fp_port_impact.  By hand, as freshports:
#
#   cd /usr/local/libexec/freshports && perl port_impact_update.pl [--dry-run]
#
# For each active port on head:
#
#   direct       ports which have it as a dependency of their own
#   to_run       ports whose package needs it installed: library and runtime
#                dependencies are followed, however many steps away
#   to_build     ports which need it to be built from source: every type of
#                dependency except test is followed.  Includes to_run.
#   watch_lists  watch lists which contain it
#
# Dependencies are those of the default options.  Ports on branches are left
# out: FreshPorts has a port on a branch only if a commit there touched it.
#
# Following the dependencies is done here, not in SQL: one port took
# PostgreSQL up to 5 seconds, and there are 16,000 of them.  Here, all the
# dependencies are read once and kept in memory.
#
# Only rows which differ are written.  Port pages show these numbers and are
# cached; the cache is not cleared for them, so a page shows the numbers from
# when it was built.
#
# --dry-run prints the 20 ports most needed to run, and what would change.
# It writes nothing to the database or syslog.
#

use strict;

use Getopt::Long;
use Time::HiRes qw(time);

# How many ports can be reached from each port in $Edges, not counting the
# port itself.  $Edges->[n] is a list of the ports which need port n.  A loop
# does no harm: each port is visited once.
sub CountReachable {
	my ($Edges, $Ports) = @_;

	my @Seen  = (-1) x $Ports;
	my @Count = (0)  x $Ports;

	for my $start (0 .. $Ports - 1) {
		next if !$Edges->[$start];

		$Seen[$start] = $start;
		my @Found = ($start);
		# @Found grows as this loop runs
		for (my $i = 0; $i < @Found; $i++) {
			my $Next = $Edges->[$Found[$i]] or next;
			for my $port (@$Next) {
				next if $Seen[$port] == $start;
				$Seen[$port] = $start;
				push @Found, $port;
			}
		}
		$Count[$start] = @Found - 1;
	}

	return \@Count;
}

# loaded by a test: only the function above is wanted
return 1 if caller();

require FreshPorts::database;
require DBI;
require Sys::Syslog;
require FreshPorts::config;
require FreshPorts::system_status;

my $DryRun = 0;
GetOptions('dry-run' => \$DryRun) or die "usage: $0 [--dry-run]\n";

#
# see if the system is online.
# If not, exit.
#
my $SystemStatus = FreshPorts::SystemStatus->new();
if (!$SystemStatus->Online()) {
	exit 0;
}

my $dbh = FreshPorts::Database::GetDBHandle();
$dbh->{RaiseError} = 1;

my $Start = time();

# All the reads see the same data, even if a commit is processed meanwhile.
# This has to come first in a transaction, so end any which is open.
$dbh->commit();
$dbh->do('SET TRANSACTION ISOLATION LEVEL REPEATABLE READ');

my $Active = $dbh->selectall_arrayref(q{
SELECT P.id, substr(EP.pathname, length('/ports/head/') + 1), coalesce(W.lists, 0)
  FROM ports            P
  JOIN element          E  ON E.id          = P.element_id AND E.status = 'A'
  JOIN element_pathname EP ON EP.element_id = P.element_id AND EP.pathname LIKE '/ports/head/%'
  LEFT JOIN (SELECT element_id, count(*) AS lists
               FROM watch_list_element
              GROUP BY element_id) W ON W.element_id = P.element_id});

# An empty list would empty the table.
die "no active ports found on head: nothing changed\n" if !@$Active;

# Ports are numbered from 0, so that arrays can be used: far quicker than hashes.
my %Number;
$Number{$Active->[$_][0]} = $_ for 0 .. $#$Active;

my (@Needs, @NeedsToRun);
my $Dependencies = 0;

my $sth = $dbh->prepare(q{
SELECT port_id_dependent_upon, port_id, bool_or(dependency_type IN ('A', 'L', 'R'))
  FROM port_dependencies
 WHERE dependency_type <> 'T'
 GROUP BY port_id_dependent_upon, port_id});
$sth->execute();
while (my $row = $sth->fetchrow_arrayref()) {
	my $needed = $Number{$row->[0]};
	my $needs  = $Number{$row->[1]};
	# deleted, or on a branch
	next if !defined($needed) || !defined($needs) || $needed == $needs;

	push @{$Needs[$needed]},      $needs;
	push @{$NeedsToRun[$needed]}, $needs if $row->[2];
	$Dependencies++;
}

my $Ports   = @$Active;
my $ToRun   = CountReachable(\@NeedsToRun, $Ports);
my $ToBuild = CountReachable(\@Needs,      $Ports);

my (@id, @direct, @run, @build, @lists);
for my $n (0 .. $Ports - 1) {
	my $direct = $Needs[$n] ? scalar @{$Needs[$n]} : 0;
	next if !$direct && !$Active->[$n][2];

	push @id,     $Active->[$n][0];
	push @direct, $direct;
	push @run,    $ToRun->[$n];
	push @build,  $ToBuild->[$n];
	push @lists,  $Active->[$n][2];
}

if ($DryRun) {
	printf "%-32s %8s %8s %8s %8s\n", 'port', 'direct', 'to run', 'to build', 'watched';
	my @Top = sort { $ToRun->[$b] <=> $ToRun->[$a] || $Active->[$a][1] cmp $Active->[$b][1] } 0 .. $Ports - 1;
	for my $n (@Top[0 .. ($#Top < 19 ? $#Top : 19)]) {
		printf "%-32s %8d %8d %8d %8d\n", $Active->[$n][1], $Needs[$n] ? scalar @{$Needs[$n]} : 0, $ToRun->[$n], $ToBuild->[$n], $Active->[$n][2];
	}
}

my $Removed = $dbh->do(q{
DELETE FROM port_impact PI
 WHERE NOT EXISTS (SELECT 1 FROM unnest(?::integer[]) AS N(port_id) WHERE N.port_id = PI.port_id)}, undef, \@id);

my $Written = $dbh->do(q{
INSERT INTO port_impact AS PI (port_id, direct, to_run, to_build, watch_lists)
SELECT * FROM unnest(?::integer[], ?::integer[], ?::integer[], ?::integer[], ?::integer[])
    ON CONFLICT (port_id) DO UPDATE
   SET direct      = EXCLUDED.direct,
       to_run      = EXCLUDED.to_run,
       to_build    = EXCLUDED.to_build,
       watch_lists = EXCLUDED.watch_lists
 WHERE (PI.direct, PI.to_run, PI.to_build, PI.watch_lists)
       IS DISTINCT FROM (EXCLUDED.direct, EXCLUDED.to_run, EXCLUDED.to_build, EXCLUDED.watch_lists)},
	undef, \@id, \@direct, \@run, \@build, \@lists);

if ($DryRun) {
	$dbh->rollback();
} else {
	$dbh->commit();
}
$dbh->disconnect();

# do() returns 0E0 for no rows
my $Message = sprintf('port_impact updated: %d ports, %d dependencies, %d rows, %d written, %d removed, %.1f s',
	$Ports, $Dependencies, scalar @id, $Written, $Removed, time() - $Start);

if ($DryRun) {
	print "\ndry run, nothing saved: $Message\n";
} else {
	FreshPorts::Utilities::InitSyslog();
	Sys::Syslog::syslog('notice', $Message);
}
