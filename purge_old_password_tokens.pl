#!/usr/local/bin/perl -w
#
# $Id: purge_old_password_tokens.pl,v 1.1 2010-09-17 14:31:02 dan Exp $
#
# Copyright (c) 2001-2026 Dan Langille
#

use strict;

use FreshPorts::database; 
use DBI;

require Sys::Syslog;
require FreshPorts::config;
use FreshPorts::system_status;

#
# see if the system is online.
# If not, exit.
#
my $SystemStatus = FreshPorts::SystemStatus->new();
if (!$SystemStatus->Online()) {
	exit 0;
}


my $dbh = FreshPorts::Database::GetDBHandle();

my $sql;
my $sth;
my $row;
my $rowcount;

#
# Password-reset tokens more than 2 days old: user_password_reset_purge()
#

$sql = "SELECT user_password_reset_purge() as rowcount";
$sth = $dbh->prepare($sql);
$sth->execute ||
        die "Could not execute SQL $sql ... maybe invalid?";

$row=$sth->fetchrow_hashref();

$rowcount = $row->{rowcount};

$sth->finish();

#
# Login cookies unused for 120 days: user_cookie_purge().  The website
# already refuses them (user_fetch_by_cookie()); without this they would
# stay in user_cookie for ever.  Each login adds a row, and only logging
# out, a password change or reset, or a first second factor removes one.
#

$sql = "SELECT user_cookie_purge() as rowcount";
$sth = $dbh->prepare($sql);
$sth->execute ||
        die "Could not execute SQL $sql ... maybe invalid?";

$row=$sth->fetchrow_hashref();

my $cookies = $row->{rowcount};

$sth->finish();

#
# Accounts more than 90 days old which were never confirmed, and so could
# never be used: user_unconfirmed_purge().
# See https://github.com/FreshPorts/freshports/issues/380
#

$sql = "SELECT user_unconfirmed_purge() as rowcount";
$sth = $dbh->prepare($sql);
$sth->execute ||
        die "Could not execute SQL $sql ... maybe invalid?";

$row=$sth->fetchrow_hashref();

my $accounts = $row->{rowcount};

$sth->finish();

$dbh->commit();

$dbh->disconnect();

FreshPorts::Utilities::InitSyslog();
Sys::Syslog::syslog('notice', "number of expired password tokens purged: " . $rowcount);
Sys::Syslog::syslog('notice', "number of login cookies unused for 120 days purged: " . $cookies);
Sys::Syslog::syslog('notice', "number of accounts unconfirmed for 90 days purged: " . $accounts);
