#!/usr/local/bin/perl -w
#
# $Id: job-waiting.pl,v 1.3 2007-01-29 00:17:35 dan Exp $
#
# Copyright (c) 1999-2026 Dan Langille
#
# This script is invoked by the freshports.sh script
# usually located in /usr/local/libexec/freshports-service/
#

use strict;

use DBI;
use FreshPorts::database;
use FreshPorts::commit_log_ports_ignore;
use FreshPorts::system_status;
use FreshPorts::utilities;

# added in for testing
require Sys::Syslog;

FreshPorts::Utilities::InitSyslog();

#die('we are done here - stopped');

Sys::Syslog::syslog('warning', "running job-waiting.pl");

my $SystemStatus = FreshPorts::SystemStatus->new();
if (!$SystemStatus->Online()) {
	Sys::Syslog::syslog('warning', "$0 stopping now: system is offline");
	exit 0;
}



my %Jobs_ingress = (
	$FreshPorts::Config::CheckGit                 => 'check_git.sh',
	);

#
# test-master-port.sh runs make on the jail's ports tree, which commit
# processing changes with git checkout; run from here, it never overlaps one.
#
my %Jobs_freshports = (
	$FreshPorts::Config::MovedFileFlag            => 'process_moved.sh',
	$FreshPorts::Config::NewReposReadyForImport   => 'import_packagesite.py',
	$FreshPorts::Config::UpdatingFileFlag         => 'process_updating.sh',
	$FreshPorts::Config::RefreshFromIndexFlag     => 'refresh-from-index.sh',
	$FreshPorts::Config::VuXMLFileFlag            => 'process_vuxml.sh',
	$FreshPorts::Config::CheckPortsCategoriesFlag => 'missing-port-categories.sh',
	$FreshPorts::Config::TestMasterPortFlag       => 'test-master-port.sh',
	);

#
# Idle jobs: long work done a slice at a time, in the gaps between commits.
#
# They are run after the jobs above, at most once each per run of this
# script, and only when no commit is waiting to be loaded.  A run leaves
# its own flag up when there is more to do, and raises JobWaiting too, so
# freshports.sh runs this script again on its next pass -- after it has
# loaded any commits which arrived in the meantime.  The commits always go
# first; the idle job gets the time left over.
#
# Run in the loop above, an idle job which leaves its flag up would be run
# again straight away, five times, and then reported as looping.
#
#
# refresh-generated-pkg-messages.sh does not refresh anything itself: it
# lists ports for refresh-stale-depends.sh and raises its flag.  It is an
# idle job because it checks the jail's ports tree out at head and runs make
# on it, which must not overlap a commit.
#
# recheck-arch-depends.sh is one for the same reason, and because going through
# every port takes about an hour.
#
# portscout_upstream_load.sh does not use the ports tree.  It is one because it
# compares portscout's results with our versions and clears cached pages, both
# of which conflict with a commit being loaded.
#
my %JobsIdle_freshports = (
	$FreshPorts::Config::PortscoutUpstreamFlag           => 'portscout_upstream_load.sh',
	$FreshPorts::Config::RecheckArchDependsFlag          => 'recheck-arch-depends.sh',
	$FreshPorts::Config::RefreshStaleDependsFlag         => 'refresh-stale-depends.sh',
	$FreshPorts::Config::RefreshGeneratedPkgMessagesFlag => 'refresh-generated-pkg-messages.sh',
	);

#
# Where commits wait to be loaded.  git-delta.sh, run by the ingress user,
# writes the XML for each new commit here; freshports.sh loads them one at a
# time, running this script after each.  Anything here is a commit waiting.
# Same directory as ${INGRESS_MSGDIR}/incoming in config_defaults.sh.
#
my $IncomingDir = $FreshPorts::Config::BaseDirIngress . '/message-queues/incoming';

#
# True if a commit is waiting to be loaded.
#
# A directory which cannot be read counts as empty, with a warning: the idle
# job then runs as it did when it ran once a night, which holds commits up
# for one batch, rather than never running at all.
#
sub CommitsWaiting {
	my $DIR;

	if (!opendir($DIR, $IncomingDir)) {
		FreshPorts::Utilities::Report('warning', "cannot read $IncomingDir to see if commits are waiting: $!");
		return 0;
	}

	my $waiting = grep { $_ ne '.' && $_ ne '..' } readdir($DIR);
	closedir($DIR);

	return $waiting;
}

#
# Run one job's script, and log how it went.
#
sub RunJob {
	my ($flag, $script) = @_;

	FreshPorts::Utilities::Report('notice', "$flag exists.  About to run $script via system()");
	# this must be >> so that each run is appended to the log, which is rotated at midnight.
	# 2>&1 sends the script's error output to that log as well; without it, stderr
	# went wherever this daemon's stderr goes, which is nowhere anyone reads.
	FreshPorts::Utilities::Report('notice', "details are: $FreshPorts::Config::ScriptDir/$script >> $FreshPorts::Config::LogJobsWaiting 2>&1");
	system("$FreshPorts::Config::ScriptDir/$script >> $FreshPorts::Config::LogJobsWaiting 2>&1");

	# $? holds the raw wait status: decode it into an exit code or a signal.
	# A failure is logged at err, so it stands out from the notice-level chatter.
	my $status = $?;
	if ($status == -1) {
		FreshPorts::Utilities::ReportError('err', "$script could not be run: $!");
	} elsif ($status & 127) {
		my $signal = $status & 127;
		FreshPorts::Utilities::ReportError('err', "$script died from signal $signal; output is in $FreshPorts::Config::LogJobsWaiting");
	} elsif ($status >> 8) {
		my $exit = $status >> 8;
		FreshPorts::Utilities::ReportError('err', "$script failed with exit code $exit; output is in $FreshPorts::Config::LogJobsWaiting");
	} else {
		FreshPorts::Utilities::Report('notice', "$script finished with exit code 0");
	}
	FreshPorts::Utilities::Report('notice', "Finished running $script");
}

FreshPorts::Utilities::Report('notice', "starting $0");

#	
# This script is invoked by either the freshports or the ingress user
# they have separate lists of jobs to look for. Rather than maintain two
# scripts, there is one.
#
my $username = getpwuid($<);
my %Jobs;
my %JobsIdle;

FreshPorts::Utilities::Report('notice', "running $0 as user = '$username'");

if ($username eq 'freshports') {
   %Jobs     = %Jobs_freshports;
   %JobsIdle = %JobsIdle_freshports;
} elsif ($username eq 'ingress') {
   %Jobs = %Jobs_ingress;
} else {
  FreshPorts::Utilities::Report('notice', "WHO IS THAT USER? I don't know them. Stopping.");
  die($0 . ' must be run only as the ingress or freshports users');
  exit;
}

	
FreshPorts::Utilities::Report('notice', "checking jobs for $username");

#
# we should put a max loop in here. Loop 100 times, then stop
#
my $JobFound;
my $NumLoops = 0;


do {
	$JobFound = 0;
	# one job might create another, so we keeping looping until they are all cleared.
	while (my ($flag, $script) = each %Jobs) {
		if (-f $flag) {
			$JobFound =1;
			RunJob($flag, $script);
		} else {
			FreshPorts::Utilities::Report('notice', "flag '$flag' not set.  no work for $script");
		}
	}

	$NumLoops++;

	# If we're going throught there more than N times, a script has forgotten to remove a flag
	# or is erroring out.

} until (!$JobFound || $NumLoops > 5);

if ($JobFound) {
	FreshPorts::Utilities::Report('err', "job-waiting.pl seems to be looping. Whatever flag is not being removed, that script may be silenting failing. Best check the logs.");
}

#
# The idle jobs, now that the others are done.  See %JobsIdle_freshports.
#
while (my ($flag, $script) = each %JobsIdle) {
	if (! -f $flag) {
		FreshPorts::Utilities::Report('notice', "flag '$flag' not set.  no work for $script");
		next;
	}

	if (CommitsWaiting()) {
		FreshPorts::Utilities::Report('notice', "$flag exists, but commits are waiting in $IncomingDir: $script runs once they are loaded");

		#
		# freshports.sh removed JobWaiting before it ran this script.  Without
		# it raised again, this flag would wait for something else to raise
		# it, which could be tomorrow night.
		#
		if (open(my $FLAG, '>>', $FreshPorts::Config::JobWaiting)) {
			close($FLAG);
		} else {
			FreshPorts::Utilities::ReportError('err', "could not raise $FreshPorts::Config::JobWaiting: $!; $script waits until something else raises it");
		}
		next;
	}

	RunJob($flag, $script);
}
