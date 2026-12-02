#!/usr/local/bin/perl
#
# Copyright (c) 2026 Dan Langille
#
# Check every set of database credentials this ingress host keeps, by
# logging in with each one the same way the code which uses it does.
# Run it after the database passwords have been changed, before the
# periodic jobs find a stale one for you.
#
# https://github.com/FreshPorts/freshports/issues/504
#
# What it checks, and where each comes from:
#
#   config.pm + config_secrets.pm   user, user_readonly
#                                   (Perl, through GetDBHandle)
#   config.sh + ~/.pgpass           DBUSER, DBUSER_REPORTING, DBUSER_ABI
#                                   (psql, as the shell scripts run it)
#   config.ini                      PACKAGER_DBUSER
#                                   (Python psycopg2, as packages-import)
#
# For each one it connects, runs SELECT current_user, and says OK or FAIL.
# Passwords are never printed.  The exit status is 0 only if every check
# passed.
#
# Run it as the user the jobs run as, so it reads the same files:
#
#   sudo -u freshports /usr/local/libexec/freshports/check-credentials.pl
#
# A failed Perl login is also logged to syslog by GetDBHandle, as it
# would be for any script; that is the line the periodic jobs would write.
#
# The website's credentials (database.php, fp-listen.ini) live on the
# web host; see scripts/check-credentials.sh in the freshports repo.
#

use strict;
use warnings;
no warnings 'once';    # config and constants variables are each used once here
use FindBin;

my $ConfigIni = '/usr/local/etc/freshports/config.ini';
my $Python    = '/usr/local/bin/python3';

my $Failures = 0;
my $Checks   = 0;

# config.sh, ~/.pgpass and the modules all depend on who runs this; say so
my $Me   = getpwuid($<) // $<;
my $Home = (getpwuid($<))[7];
print "running as $Me\n\n";

check_perl();
check_psql();
check_python();

print "\n", ($Checks - $Failures), " of $Checks passed\n";
exit($Failures ? 1 : 0);

#
# Print one result line.  $who is the role the check expected to log in as;
# $got is what SELECT current_user returned, or undef if it never got that
# far, with $error saying why.
#
sub report {
    my ($source, $name, $who, $where, $got, $error) = @_;
    $Checks++;

    my $ok = defined $got && defined $who && $got eq $who;
    if (defined $got && !$ok) {
        $error = "logged in as '$got', not '" . ($who // '') . "'";
    }
    $Failures++ unless $ok;

    $error //= 'unknown error';
    $error =~ s/\s+/ /g;
    $error =~ s/^ | $//g;

    printf "%-4s  %-10s %-16s %s%s\n",
        $ok ? 'OK' : 'FAIL',
        $source,
        $name,
        ($who // '(not set)') . ($where ? " $where" : ''),
        $ok ? '' : " -- $error";
}

#
# config.pm and config_secrets.pm, through GetDBHandle: the two
# connection types the Perl scripts and modules use.
#
# Not the Listener type (user_listening): nothing on an ingress host
# connects with it.  fp-listen is Python, runs on the web host, and logs in
# with fp-listen.ini, which the web host's check-credentials.sh tests.
#
sub check_perl {
    my @types = (
        [ 'Commits',  'user',           'DB_ConnectionType_Commits'  ],
        [ 'ReadOnly', 'user_readonly',  'DB_ConnectionType_ReadOnly' ],
    );

    # loaded here, not with use, so an unreadable config.pm is one FAIL
    # line instead of a compile error which stops the other checks
    my $loaded = eval {
        require FreshPorts::utilities;
        require FreshPorts::constants;
        require FreshPorts::database;
        1;
    };
    if (!$loaded) {
        # the first line, without "at <file> line <n>." and the require chain
        (my $why = $@) =~ s{ at \S+ line \d+\b.*}{}s;
        report('config.pm', $_->[0], undef, '', undef, "could not load the FreshPorts modules: $why") for @types;
        return;
    }

    FreshPorts::Utilities::InitSyslog();

    no strict 'refs';
    my $where = "$FreshPorts::Config::dbname on " . ($FreshPorts::Config::host || '(local socket)');

    for my $t (@types) {
        my ($name, $uservar, $typevar) = @$t;
        my $who = ${"FreshPorts::Config::$uservar"};
        if (!defined $who || $who eq '') {
            report('config.pm', $name, undef, '', undef, "\$FreshPorts::Config::$uservar is not set");
            next;
        }

        # On failure GetDBHandle logs the reason to syslog and also prints
        # it, and DBI warns with it too; report() prints it once instead.
        open(my $stdout, '>&', \*STDOUT) or die "could not dup STDOUT: $!\n";
        open(STDOUT, '>', '/dev/null')    or die "could not open /dev/null: $!\n";
        my $dbh = eval {
            local $SIG{__WARN__} = sub { };
            FreshPorts::Database::GetDBHandle(
                $FreshPorts::Constants::DB_ConnectionType => ${"FreshPorts::Constants::$typevar"});
        };
        my $died = $@;
        open(STDOUT, '>&', $stdout) or die "could not restore STDOUT: $!\n";
        $@ = $died;
        if (!$dbh) {
            report('config.pm', $name, $who, $where, undef, $@ || $DBI::errstr || 'GetDBHandle failed');
            next;
        }

        my ($got) = eval { $dbh->selectrow_array('SELECT current_user') };
        report('config.pm', $name, $who, $where, $got, $@ || $dbh->errstr);
        $dbh->rollback;    # GetDBHandle turns AutoCommit off
        $dbh->disconnect;
    }
}

#
# config.sh, with the passwords in ~/.pgpass: psql as the shell scripts run
# it, including PGSSLMODE and PGSSLROOTCERT from config_defaults.sh.
#
sub check_psql {
    my $config = "$FindBin::RealBin/config.sh";

    # Source config.sh in a clean sh, as cron would, then run psql for the
    # variable named in $1.  -w: never prompt for a password; a missing
    # ~/.pgpass entry is a failure, not a hang.  -X: ignore ~/.psqlrc.
    my $script = <<'SH';
cd "$(dirname "$1")" || exit 1
. "$1" || exit 1
eval "_user=\${$2}"
if [ -z "$_user" ]; then
	echo "NOTSET"
	exit 0
fi
echo "USER ${_user}"
echo "WHERE ${DB} on ${HOST}"
${PSQL:-psql} -X -w -A -t -q -v ON_ERROR_STOP=1 \
	"sslcertmode=disable host=${HOST} dbname=${DB} user=${_user}" \
	-c 'SELECT current_user' 2>&1
SH

    for my $var (qw(DBUSER DBUSER_REPORTING DBUSER_ABI)) {
        if (!-r $config) {
            report('config.sh', $var, undef, '', undef, "cannot read $config");
            next;
        }

        # HOME decides which ~/.pgpass libpq reads; sudo may leave it as the
        # caller's.  Use this user's own, as cron does.
        open(my $fh, '-|', 'env', '-i', 'PATH=/bin:/usr/bin:/usr/local/bin',
             "HOME=$Home", "USER=$Me", '/bin/sh', '-c', $script, 'sh', $config, $var)
            or do { report('config.sh', $var, undef, '', undef, "could not run sh: $!"); next };
        my @lines = <$fh>;
        close $fh;
        chomp @lines;

        if (@lines && $lines[0] eq 'NOTSET') {
            report('config.sh', $var, undef, '', undef, "$var is not set in config.sh");
            next;
        }

        my ($who, $where) = take_header(\@lines);
        my $out = join(' ', @lines);

        if ($? == 0 && @lines == 1) {
            report('config.sh', $var, $who, $where, $lines[0], undef);
        } else {
            report('config.sh', $var, $who, $where, undef, $out || 'psql exit status ' . ($? >> 8));
        }
    }
}

#
# config.ini: psycopg2 with the DSN built the way import_packagesite.py and
# check_repos_for_new_stuff.py build it.
#
sub check_python {
    if (!-r $ConfigIni) {
        report('config.ini', 'PACKAGER_DBUSER', undef, '', undef, "cannot read $ConfigIni");
        return;
    }

    my $script = <<'PY';
import configparser, re, sys
config = configparser.ConfigParser()
config.read(sys.argv[1])
db = config['database']

# config.ini may write values the libpq way, in quotes: 'packager'.  They
# go into the DSN as written, where libpq removes the quotes; remove them
# here too, for the name current_user is compared with and for the report.
def unquoted(value):
    if len(value) >= 2 and value[0] == "'" and value[-1] == "'":
        value = value[1:-1].replace("\\'", "'").replace("\\\\", "\\")
    return value

print('USER ' + unquoted(db.get('PACKAGER_DBUSER', '')))
print('WHERE ' + unquoted(db.get('DBNAME', '')) + ' on ' + unquoted(db.get('HOST', '')))
try:
    import psycopg2
    DSN = 'host=' + db['HOST'] + ' dbname=' + db['DBNAME'] + ' user=' + db['PACKAGER_DBUSER'] + ' password=' + re.escape(db['PACKAGER_PASSWORD']) + ' sslcertmode=disable'
    dbh = psycopg2.connect(DSN)
    curs = dbh.cursor()
    curs.execute('SELECT current_user')
    print(curs.fetchone()[0])
    dbh.close()
except Exception as e:
    print('ERROR ' + type(e).__name__ + ': ' + str(e))
    sys.exit(1)
PY

    # -I: ignore PYTHON* variables and the current directory
    open(my $fh, '-|', 'env', '-i', 'PATH=/bin:/usr/bin:/usr/local/bin', "HOME=$Home",
         $Python, '-I', '-c', $script, $ConfigIni)
        or do { report('config.ini', 'PACKAGER_DBUSER', undef, '', undef, "could not run $Python: $!"); return };
    my @lines = <$fh>;
    close $fh;
    chomp @lines;

    my ($who, $where) = take_header(\@lines);

    if ($? == 0 && @lines == 1) {
        report('config.ini', 'PACKAGER_DBUSER', $who, $where, $lines[0], undef);
    } else {
        my $err = join(' ', @lines);
        $err =~ s/^ERROR //;
        report('config.ini', 'PACKAGER_DBUSER', $who, $where, undef, $err || "$Python exit status " . ($? >> 8));
    }
}

#
# The child scripts print "USER <role>" and "WHERE <db> on <host>" before
# anything else; remove those from @$lines and return the two values.
#
sub take_header {
    my $lines = shift;
    my ($who, $where);
    if (@$lines && $lines->[0] =~ /^USER (.*)/) {
        $who = $1 eq '' ? undef : $1;
        shift @$lines;
    }
    if (@$lines && $lines->[0] =~ /^WHERE (.*)/) {
        $where = $1;
        shift @$lines;
    }
    return ($who, $where);
}
