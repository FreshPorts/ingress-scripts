#!/usr/local/bin/perl -w
#
# Copyright (c) 2026 Dan Langille
#

# Compare port_dependencies_arch with the ports tree, port by port, and
# correct it: the default dependencies of each port which differ from amd64
# on another architecture.
#
# https://github.com/FreshPorts/freshports/issues/752
#
# A refresh does this for one port.  But most of the differences come from
# Mk/, so a port can gain or lose one without a commit to that port, and
# nothing refreshes it.  This goes through every port, which is also how the
# table is filled the first time.
#
# recheck-arch-depends.sh runs this, some ports at a time, between commits.
#
# usage: set-arch-depends.pl [--dryrun] [--from ORIGIN] [--limit N] [--yield-to DIR]
#
#   --dryrun       say what differs, write nothing
#   --from ORIGIN  start at this origin (e.g. lang/perl5.40), skipping those
#                  before it
#   --limit N      stop after N ports
#   --yield-to DIR before each port, look in DIR, and stop if anything is
#                  there, or if the system goes offline.  As in
#                  refresh-listed-ports.pl.
#
# If it stops with ports left, the last line of output but one is
#
#   set-arch-depends.pl next: ORIGIN
#
# and --from ORIGIN carries on from there.  Without that line, it reached the
# end.
#
# A port is written only where what make says differs from what is stored,
# so a second run over the same tree writes nothing.  Each port is committed
# on its own.
#
# When GIVE_UP ports in a row have no answer from make, the fault is not in
# the ports: the jail is stopped, say.  Then this stops, with next: set to
# the first of them, and exits 1.
#
# HEAD only.  make runs in the freshports jail, by the same jail script a
# refresh uses, and reads the tree as it is at that moment, so the tree must
# be on head and stay there.  recheck-arch-depends.sh sees to that.  Run by
# hand, stop the freshports daemon first, and check the tree.
#
# CACHE CLEARING: LEAVE THE TRIGGERS ON.  Each row added queues the pages of
# both ports, and those pages do change.

use strict;
use FreshPorts::branches;
use DBI;
use FreshPorts::config;
use FreshPorts::constants;
use FreshPorts::database;
use FreshPorts::port;
use FreshPorts::port_dependencies_arch;
use FreshPorts::utilities;
use FreshPorts::system_status;
use File::Basename;
use Getopt::Long;

use constant GIVE_UP => 20;

# Report() appends the script directory, so the basename is enough to say
# which script in that directory did the talking.
my $ME = basename($0);

my $dryrun = 0;
my $from   = '';
my $limit  = 0;
my $yieldto;

if (!GetOptions('dryrun' => \$dryrun, 'from=s' => \$from, 'limit=i' => \$limit, 'yield-to=s' => \$yieldto) || $limit < 0) {
	exit 1;
}

#
# --yield-to: why this run should stop now, or undef to carry on.
#
sub ReasonToYield {
	return undef if (!defined($yieldto));

	return "$FreshPorts::Config::Offline exists" if (-e $FreshPorts::Config::Offline);

	# not being able to look is a mistake in how this was run
	opendir(my $DIR, $yieldto) || die "$ME: --yield-to: cannot read $yieldto: $!\n";
	my $waiting = grep { $_ ne '.' && $_ ne '..' } readdir($DIR);
	closedir($DIR);

	return $waiting ? "$waiting waiting in $yieldto" : undef;
}

FreshPorts::Utilities::InitSyslog();

print("$ME starts\n");

if (!@{$FreshPorts::Config::DependencyArches}) {
	print("DependencyArches is empty; nothing to do\n");
	exit 0;
}

my $script = "$FreshPorts::Config::JailBaseDir$FreshPorts::Config::JailArchDependsScript";
if (!-x $script) {
	print("$script is not there; install it first\n");
	exit 1;
}

my $SystemStatus = FreshPorts::SystemStatus->new();
if (!$SystemStatus->Online()) {
	# nothing was done, so the caller must not take this for the end
	print("$ME next: $from\n") if ($from ne '');
	print("the system is offline\n");
	exit 1;
}

my $dbh = FreshPorts::Database::GetDBHandle();

my $currentBranch = $FreshPorts::Constants::HEAD;
FreshPorts::Branches::SetBranchInDB($dbh, $currentBranch);

my $sql = "
  SELECT P.id        AS port_id,
         EP.pathname AS pathname
    FROM ports P,
         element E,
         element_pathname EP
   WHERE EP.element_id = P.element_id
     AND E.id          = P.element_id
     AND E.status      = 'A'
     AND EP.pathname LIKE '" . $FreshPorts::Constants::Ports_HEAD_commit . "%'";

if ($from ne '') {
	$sql .= "\n     AND EP.pathname >= " . $dbh->quote($FreshPorts::Constants::Ports_HEAD_commit . $from);
}

$sql .= "\nORDER BY EP.pathname";

# one more, to know where the next run starts
$sql .= "\n   LIMIT " . ($limit + 1) if ($limit);

my $sth = $dbh->prepare($sql);
$sth->execute ||
	FreshPorts::Utilities::ReportError('warning', "Could not execute SQL $sql ... maybe invalid?", 1);

my $asked     = 0;
my $changed   = 0;
my $unchanged = 0;
my $skipped   = 0;
my @unanswered;             # the ports without an answer since the last one with
my $next;
my $result    = 0;

while (my $row = $sth->fetchrow_hashref()) {
	# Ports_HEAD_commit carries a trailing slash
	my $origin = $row->{pathname};
	$origin =~ s|^\Q$FreshPorts::Constants::Ports_HEAD_commit\E||;

	if ($limit && $asked >= $limit) {
		$next = $origin;
		last;
	}

	my $why = ReasonToYield();
	if (defined($why)) {
		print("$ME yielding: $why\n");
		$next = $origin;
		last;
	}

	$asked++;

	my ($category, $name) = split(m|/|, $origin, 2);

	# We shall assume 'git' because the code needs a value.
	my $port = FreshPorts::Port->new($dbh, 'git');
	$port->{id}       = $row->{port_id};
	$port->{category} = $category;
	$port->{name}     = $name;

	# it logs why, when there is no answer
	$port->{arch_depends} = $port->GetArchDepends($FreshPorts::Config::PortsDir);

	if (!defined($port->{arch_depends})) {
		print "$ME $origin: no answer; left alone\n";
		$skipped++;
		push @unanswered, $origin;

		if (@unanswered >= GIVE_UP) {
			FreshPorts::Utilities::ReportError('err', "$ME stops: no answer for " . GIVE_UP . " ports in a row, from $unanswered[0]: is the $FreshPorts::Config::JailName jail running?", 0);
			$next   = $unanswered[0];
			$result = 1;
			last;
		}
		next;
	}

	@unanswered = ();

	if ($dryrun) {
		my ($wanted, $evaluated) = FreshPorts::PortDependenciesArch::Parse($port->{arch_depends});

		print "$ME $origin: $_\n" foreach (sort keys %{$wanted});
		next;
	}

	my ($added, $deleted) = $port->update_arch_depends();
	$dbh->commit();

	print "$ME $origin: $added added, $deleted deleted\n";

	if ($added || $deleted) {
		$changed++;
	} else {
		$unchanged++;
	}
}

$sth->finish();

my $tally = $dryrun
	? "$ME ends: $asked ports read, $skipped without an answer (dry run, nothing written)"
	: "$ME ends: $changed changed, $unchanged unchanged, $skipped without an answer";

print "$ME next: $next\n" if (defined($next));
print $tally . "\n";
FreshPorts::Utilities::Report('info', $tally);

$dbh->commit();
$dbh->disconnect();

exit $result;
