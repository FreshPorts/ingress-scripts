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
# config.pm files written before TestMasterPortFlag existed do not set it,
# hence the default.
#
# no warnings 'once': -w would otherwise warn "used only once" where config.pm
# does not set it.
#
my $TestMasterPortFlag = do { no warnings 'once'; $FreshPorts::Config::TestMasterPortFlag }
                      // $FreshPorts::Config::BaseDir . '/signals/test_master_port';

# The same, for refresh-stale-depends.sh: it is in no config.pm yet.  The path
# matches REFRESHSTALEDEPENDSFLAG in config_defaults.sh.
my $RefreshStaleDependsFlag = do { no warnings 'once'; $FreshPorts::Config::RefreshStaleDependsFlag }
                           // $FreshPorts::Config::BaseDir . '/signals/refresh_stale_depends';

my %Jobs_freshports = (
	$FreshPorts::Config::MovedFileFlag            => 'process_moved.sh',
	$FreshPorts::Config::NewReposReadyForImport   => 'import_packagesite.py',
	$FreshPorts::Config::UpdatingFileFlag         => 'process_updating.sh',
	$FreshPorts::Config::RefreshFromIndexFlag     => 'refresh-from-index.sh',
	$FreshPorts::Config::VuXMLFileFlag            => 'process_vuxml.sh',
	$FreshPorts::Config::CheckPortsCategoriesFlag => 'missing-port-categories.sh',
	$TestMasterPortFlag                           => 'test-master-port.sh',
	$RefreshStaleDependsFlag                      => 'refresh-stale-depends.sh',
	);

FreshPorts::Utilities::Report('notice', "starting $0");

#	
# This script is invoked by either the freshports or the ingress user
# they have separate lists of jobs to look for. Rather than maintain two
# scripts, there is one.
#
my $username = getpwuid($<);
my %Jobs;

FreshPorts::Utilities::Report('notice', "running $0 as user = '$username'");

if ($username eq 'freshports') {
   %Jobs = %Jobs_freshports;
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
