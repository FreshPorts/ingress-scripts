#!/usr/local/bin/perl -w
#
# Copyright (c) 2026 Dan Langille
#

# Fill port_dependencies_options for ports which have not been refreshed
# since that table was added: the dependencies each port has only when one
# of its options is changed from the default.
#
# https://github.com/FreshPorts/freshports/issues/15
#
# A refresh keeps the table up to date from then on, so this is needed once
# on each host.  A full refresh of the tree would do the same, and take a day.
#
# usage: set-option-depends.pl [--dryrun] [--from ORIGIN] [--limit N]
#
#   --dryrun       say what each option adds, write nothing
#   --from ORIGIN  start at this origin (e.g. lang/perl5.40), skipping those
#                  before it.  For resuming a run which was stopped: each
#                  origin is printed as it is done.
#   --limit N      stop after N ports.  For trying it on a few first.
#
# A port is written only where what make says differs from what is stored,
# so a second run over the same tree writes nothing.  Each port is committed
# on its own.
#
# HEAD only.  This takes hours.  make runs in the freshports jail, by the
# same jail script a refresh uses, and reads the tree as it is at that
# moment.  Processing a commit changes that tree, and a commit to a quarterly
# branch puts it on that branch for a while, so stop the freshports daemon
# first, or accept that the few ports read at such a moment may be wrong
# until they are next refreshed.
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
use FreshPorts::utilities;
use FreshPorts::system_status;
use File::Basename;
use Getopt::Long;

# Report() appends the script directory, so the basename is enough to say
# which script in that directory did the talking.
my $ME = basename($0);

my $dryrun = 0;
my $from   = '';
my $limit  = 0;

if (!GetOptions('dryrun' => \$dryrun, 'from=s' => \$from, 'limit=i' => \$limit)) {
	exit 1;
}

FreshPorts::Utilities::InitSyslog();

print("$ME starts\n");

my $script = "$FreshPorts::Config::JailBaseDir$FreshPorts::Config::JailOptionDependsScript";
if (!-x $script) {
	print("$script is not there; install it first\n");
	exit 1;
}

my $SystemStatus = FreshPorts::SystemStatus->new();
if (!$SystemStatus->Online()) {
	print("the system is offline\n");
	exit 0;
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

my $sth = $dbh->prepare($sql);
$sth->execute ||
	FreshPorts::Utilities::ReportError('warning', "Could not execute SQL $sql ... maybe invalid?", 1);

my $asked     = 0;
my $changed   = 0;
my $unchanged = 0;
my $skipped   = 0;

while (my $row = $sth->fetchrow_hashref()) {
	last if ($limit && $asked >= $limit);

	$asked++;

	# Ports_HEAD_commit carries a trailing slash
	my $origin = $row->{pathname};
	$origin =~ s|^\Q$FreshPorts::Constants::Ports_HEAD_commit\E||;

	my ($category, $name) = split(m|/|, $origin, 2);

	# We shall assume 'git' because the code needs a value.
	my $port = FreshPorts::Port->new($dbh, 'git');
	$port->{id}       = $row->{port_id};
	$port->{category} = $category;
	$port->{name}     = $name;

	# it logs why, when there is no answer
	$port->{option_depends} = $port->GetOptionDepends($FreshPorts::Config::PortsDir);

	if (!defined($port->{option_depends})) {
		print "$ME $origin: no answer; left alone\n";
		$skipped++;
		next;
	}

	if ($dryrun) {
		my ($wanted, $failed) = FreshPorts::PortDependenciesOptions::Parse($port->{option_depends});

		print "$ME $origin: $_\n" foreach (sort keys %{$wanted});
		next;
	}

	my ($added, $deleted) = $port->update_option_depends();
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

print $tally . "\n";
FreshPorts::Utilities::Report('info', $tally);

$dbh->commit();
$dbh->disconnect();
