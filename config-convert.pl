#!/usr/local/bin/perl
#
# Copyright (c) 2026 Dan Langille
#
# config-convert.pl: write a host's new-style configuration files (#28)
# from its old, full ones.
#
# Before #28, each host's config.pm and config.sh were full copies of
# their samples.  Now config_defaults.pm and config_defaults.sh hold every
# default, config.pm and config.sh hold only what the host changes, and
# the database passwords go in config_secrets.pm.  This script works out
# which settings a host really changes and writes:
#
#   OUTDIR/config.pm          only the settings which differ from
#                             config_defaults.pm, ending with its require
#   OUTDIR/config_secrets.pm  the database passwords from the old config.pm
#   OUTDIR/config.sh          only the variables which differ from
#                             config_defaults.sh, plus SCRIPTDIR and the
#                             line which sources config_defaults.sh
#
# It does not parse the old files.  It loads each one in a fresh perl or sh
# and compares the values it actually ends up with against the defaults.
# Then it loads the files it wrote, the same way, and stops with an error
# unless they give exactly the same values as the old ones.  So a value
# built from another (QueueBaseDir from BaseDir, the flag files from
# BASEDIR...) is written out only if the host had set it differently.
#
# Nothing is installed or changed: review the files in OUTDIR, then copy
# them into place yourself.  OUTDIR holds passwords, so it is created
# mode 700 and the files in it mode 600.
#
# Run it as a user who can read the old files, for example:
#
#   sudo ./config-convert.pl --out ~/config-new
#
# By default it reads FreshPorts/config.pm found through @INC, and the
# config.sh in this script's directory.  --pm and --sh name other files;
# --skip-pm and --skip-sh leave one side alone.  It works on a config.pm
# or config.sh already converted, too: the result is the same file, tidied.
#
# Old settings which config_defaults does not know are kept, marked as
# possibly obsolete; delete them once you know nothing uses them.
#

use strict;
use warnings;
use Getopt::Long;
use FindBin;
use Cwd ();
use File::Spec;
use POSIX qw(strftime);

# password_listening is no longer a setting, but an old config.pm may still
# have one: keep it a secret, so the converter never copies it into config.pm.
my %Secret = map { $_ => 1 } qw(password password_listening password_readonly);

# shell variables which are not configuration
my %ShellInternal = map { $_ => 1 }
    qw(_n PATH PWD OLDPWD PPID OPTIND IFS PS1 PS2 PS4 LINENO HOME SHELL USER OFFLINE);

my ($OutDir, $OldPm, $OldSh, $SkipPm, $SkipSh, $Force, $Help);
GetOptions(
    'out=s'   => \$OutDir,
    'pm=s'    => \$OldPm,
    'sh=s'    => \$OldSh,
    'skip-pm' => \$SkipPm,
    'skip-sh' => \$SkipSh,
    'force'   => \$Force,
    'help'    => \$Help,
) or usage(2);
usage(0) if $Help;
usage(2) unless defined $OutDir;
die "nothing to do: both --skip-pm and --skip-sh\n" if $SkipPm && $SkipSh;

if (!-d $OutDir) {
    mkdir $OutDir, 0700 or die "could not create $OutDir: $!\n";
}
chmod 0700, $OutDir;
$OutDir = Cwd::abs_path($OutDir);

my $Now = strftime('%Y-%m-%d %H:%M:%S %Z', localtime);

convert_pm() unless $SkipPm;
convert_sh() unless $SkipSh;

print "\nNothing has been installed.  Review the files in $OutDir, then copy\n",
      "them over the real files (keep the old ones until you have checked).\n";
exit 0;

sub usage {
    my $status = shift;
    print STDERR "usage: $0 --out DIR [--pm OLD_CONFIG_PM] [--sh OLD_CONFIG_SH]\n",
                 "       [--skip-pm] [--skip-sh] [--force]\n",
                 "See the comments at the top of this script.\n";
    exit $status;
}

#
# config.pm
#

sub convert_pm {
    $OldPm //= find_in_inc('FreshPorts/config.pm');
    $OldPm = Cwd::abs_path($OldPm) or die "config.pm not found\n";
    -r $OldPm or die "cannot read $OldPm (run this as a user who can)\n";
    my $Defaults = find_in_inc('FreshPorts/config_defaults.pm');

    print "config.pm: reading $OldPm\n";
    print "           defaults from $Defaults\n";

    my %old = pm_values($OldPm);
    my %def = pm_values('-defaults');
    my @order = order_in_file($OldPm, qr/\$FreshPorts::Config::(\w+)\s*(?:\/\/)?=/);

    my %override = map { $_ => 1 }
        grep { !$Secret{$_} && (!exists $def{$_} || $def{$_} ne $old{$_}) } keys %old;

    my $target = "$OutDir/config.pm";
    check_not_there($target, "$OutDir/config_secrets.pm");

    # Each pass writes the overrides found so far and loads the result.  A
    # value which still differs (one built from another, which the host had
    # set separately) becomes an override itself.  Overrides are written as
    # literal values, so this settles within a pass or two.
    my %new;
    for my $pass (1 .. 10) {
        write_file($target, pm_text(\%old, \%def, \%override, \@order));
        %new = pm_values($target);
        my @differ = grep { !$Secret{$_} && (!defined $new{$_} || $new{$_} ne $old{$_}) } keys %old;
        last unless @differ;
        die "config.pm: settings still differ after 10 passes: @differ\n" if $pass == 10;
        $override{$_} = 1 for @differ;
    }

    my @secrets = grep { exists $old{$_} } sort keys %Secret;
    if (@secrets) {
        write_file("$OutDir/config_secrets.pm", secrets_text(\%old, \@secrets));
        my %s = pm_values("$OutDir/config_secrets.pm");
        for (@secrets) {
            die "config_secrets.pm: $_ did not come out the same\n" unless ($s{$_} // "\0undef") eq $old{$_};
        }
    }

    my @unknown = sort grep { !exists $def{$_} } keys %override;
    my @gained  = sort grep { !exists $old{$_} && !$Secret{$_} } keys %new;

    print "           wrote $target: ", scalar(keys %override), " of ", scalar(keys %old) - @secrets,
          " settings differ from the defaults\n";
    print "           all settings come out the same as before\n";
    print "           not in config_defaults.pm, kept and marked: @unknown\n" if @unknown;
    print "           new settings this host now gets from the defaults: @gained\n" if @gained;
    if (@secrets) {
        print "           wrote $OutDir/config_secrets.pm: @secrets\n";
    } else {
        print "           no passwords in $OldPm: keep the existing config_secrets.pm\n";
    }
    print "           install: config.pm mode 644, config_secrets.pm mode 640, both root:freshports\n";
}

# The FreshPorts::Config scalars which loading $file sets, in a fresh perl.
# '-defaults' loads config_defaults.pm on its own.
sub pm_values {
    my $file = shift;
    my $code = <<'PERL';
my $file = shift;
binmode STDOUT, ':encoding(UTF-8)';
if ($file eq '-defaults') {
    require FreshPorts::config_defaults;
} else {
    # %INC entry, so a config.pm which requires FreshPorts::config does not
    # load the installed one on top of this file
    $INC{'FreshPorts/config.pm'} = $file;
    my $r = do $file;
    die "could not load $file: $@" if $@;
    die "could not read $file: $!\n" unless defined $r;
}
no strict 'refs';
for my $k (sort keys %FreshPorts::Config::) {
    next if $k =~ /::$/;
    my $v = ${"FreshPorts::Config::$k"};
    next if !defined $v || ref $v;
    print "$k\0$v\0";
}
PERL
    # -- so perl does not read '-defaults' as switches (-d is the debugger)
    return run_and_read([$^X, '-e', $code, '--', $file], ':encoding(UTF-8)');
}

sub pm_text {
    my ($old, $def, $override, $order) = @_;
    my @keys = ordered([keys %$override], $order);
    my @known   = grep {  exists $def->{$_} } @keys;
    my @unknown = grep { !exists $def->{$_} } @keys;
    my $width = max_len(map { "\$FreshPorts::Config::$_" } @keys);

    my $text = <<"HEAD";
#
# Settings for this host.  Written by config-convert.pl on $Now
# from $OldPm.
#
# Only the settings which differ from config_defaults.pm are here; every
# other setting comes from there.  See config.pm.sample.  Database
# passwords are in config_secrets.pm, not here.
#
# Keep the require at the bottom: the defaults must load after these values.
#

package FreshPorts::Config;

# use utf8 applies only to the file it is in: it tells Perl this file's
# own text is UTF-8.  config_defaults.pm has its own copy, which does not
# cover this file.  Keep it, so any non-ASCII value set here (a name in an
# email address, for example) is read as characters, not raw bytes.
# See https://github.com/FreshPorts/freshports/issues/455
use utf8;

HEAD
    $text .= pm_line($_, $old->{$_}, $width) for @known;
    if (@unknown) {
        $text .= "\n# Not in config_defaults.pm: possibly no longer used.  Delete once\n"
               . "# nothing needs them.\n";
        $text .= pm_line($_, $old->{$_}, $width) for @unknown;
    }
    $text .= "\nrequire FreshPorts::config_defaults;\n\n1;\n";
    return $text;
}

sub secrets_text {
    my ($old, $secrets) = @_;
    my $width = max_len(map { "\$FreshPorts::Config::$_" } @$secrets);
    my $text = <<"HEAD";
#
# Database passwords for this host.  Written by config-convert.pl on
# $Now from $OldPm.
#
# Only FreshPorts::Database::GetDBHandle reads this file.  Install it
# beside config.pm, root:freshports, mode 640.  See config_secrets.pm.sample.
#

package FreshPorts::Config;

HEAD
    $text .= pm_line($_, $old->{$_}, $width) for @$secrets;
    return $text . "\n1;\n";
}

sub pm_line {
    my ($name, $value, $width) = @_;
    my $lhs = "\$FreshPorts::Config::$name";
    my $literal;
    if ($value =~ /^-?(?:0|[1-9][0-9]{0,14})$/) {
        $literal = $value;
    } else {
        (my $q = $value) =~ s/([\\'])/\\$1/g;
        $literal = "'$q'";
    }
    return sprintf("%-*s = %s;\n", $width, $lhs, $literal);
}

#
# config.sh
#

sub convert_sh {
    $OldSh //= "$FindBin::RealBin/config.sh";
    $OldSh = Cwd::abs_path($OldSh) or die "config.sh not found\n";
    -r $OldSh or die "cannot read $OldSh (run this as a user who can)\n";

    my %old = sh_values($OldSh);

    # where config_defaults.sh is: the old SCRIPTDIR if it is there,
    # otherwise this script's directory
    my $scriptdir = $old{SCRIPTDIR};
    $scriptdir = $FindBin::RealBin unless defined $scriptdir && -r "$scriptdir/config_defaults.sh";
    my $Defaults = "$scriptdir/config_defaults.sh";
    -r $Defaults or die "$Defaults not found\n";

    print "\nconfig.sh: reading $OldSh\n";
    print "           defaults from $Defaults\n";

    my %def = sh_values($Defaults);
    my @order = order_in_file($OldSh, qr/^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=/m);

    my %override = map { $_ => 1 }
        grep { !/^EXPORTED / && (!exists $def{$_} || $def{$_} ne $old{$_}) } keys %old;
    delete $override{SCRIPTDIR};    # always written, separately

    my $target = "$OutDir/config.sh";
    check_not_there($target);

    my %new;
    for my $pass (1 .. 10) {
        write_file($target, sh_text(\%old, \%def, \%override, \@order, $scriptdir));
        %new = sh_values($target);
        my @differ = grep { !/^EXPORTED / && $_ ne 'SCRIPTDIR' && (!defined $new{$_} || $new{$_} ne $old{$_}) } keys %old;
        last unless @differ;
        die "config.sh: variables still differ after 10 passes: @differ\n" if $pass == 10;
        $override{$_} = 1 for @differ;
    }

    my @lost_export = sort grep { /^EXPORTED / && !exists $new{$_} } keys %old;
    die "config.sh: no longer exported: @lost_export\n" if @lost_export;

    my @unknown = sort grep { !exists $def{$_} && !/^(DB|HOST|DBUSER|DBUSER_REPORTING|DBUSER_ABI)$/ } keys %override;
    my @gained  = sort grep { !/^EXPORTED / && !exists $old{$_} } keys %new;
    my $count   = grep { !/^EXPORTED / } keys %old;

    print "           wrote $target: ", scalar(keys %override), " of $count variables differ from the defaults\n";
    print "           all variables and exports come out the same as before\n";
    print "           not in config_defaults.sh, kept and marked: @unknown\n" if @unknown;
    print "           new variables this host now gets from the defaults: @gained\n" if @gained;
    print "           SCRIPTDIR changes from $old{SCRIPTDIR} to $scriptdir: $old{SCRIPTDIR}\n",
          "           has no config_defaults.sh\n"
        if defined $old{SCRIPTDIR} && $old{SCRIPTDIR} ne $scriptdir;
    print "           install: mode 644, root:freshports\n";
}

# The variables which sourcing $file sets, in a fresh sh with an empty
# environment, plus 'EXPORTED name' for each exported one.
sub sh_values {
    my $file = shift;
    my $script = <<'SH';
. "$1" || exit 1
for _n in $(set | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p'); do
	eval "printf '%s\\0%s\\0' \"\$_n\" \"\${$_n}\""
done
for _n in $(export -p | sed -n 's/^export \([A-Za-z_][A-Za-z0-9_]*\).*/\1/p'); do
	printf 'EXPORTED %s\0\0' "$_n"
done
SH
    my %v = run_and_read(['env', '-i', 'PATH=/bin:/usr/bin', '/bin/sh', '-c', $script, 'sh', $file], ':raw');
    delete $v{$_} for keys %ShellInternal;
    delete $v{"EXPORTED $_"} for keys %ShellInternal;
    return %v;
}

sub sh_text {
    my ($old, $def, $override, $order, $scriptdir) = @_;
    my @keys    = ordered([keys %$override], $order);
    my @known   = grep {  exists $def->{$_} || /^(DB|HOST|DBUSER|DBUSER_REPORTING|DBUSER_ABI)$/ } @keys;
    my @unknown = grep { !exists $def->{$_} && !/^(DB|HOST|DBUSER|DBUSER_REPORTING|DBUSER_ABI)$/ } @keys;

    my $text = <<"HEAD";
#!/bin/sh
#
# Settings for this host.  Written by config-convert.pl on $Now
# from $OldSh.
#
# Only the variables which differ from config_defaults.sh are here; every
# other one comes from there.  See config.sh.sample.
#
# Keep the . at the bottom: the defaults must load after these values.
# SCRIPTDIR says where to find them.
#

HEAD
    # an override is written with export when the old file exported it and
    # the defaults do not
    my $export = sub { exists $old->{"EXPORTED $_[0]"} && !exists $def->{"EXPORTED $_[0]"} };
    $text .= sh_line($_, $old->{$_}, $export->($_)) for @known;
    if (@unknown) {
        $text .= "\n# Not in config_defaults.sh: possibly no longer used.  Delete once\n"
               . "# nothing needs them.\n";
        $text .= sh_line($_, $old->{$_}, $export->($_)) for @unknown;
    }
    # variables the old file exported, which are not written above and
    # which the defaults do not export
    my @export = sort grep { !$override->{$_} && $export->($_) }
                 map { /^EXPORTED (.+)/ ? $1 : () } keys %$old;
    $text .= "\nexport @export\n" if @export;

    $text .= "\n# where the scripts, and config_defaults.sh, are installed\n";
    $text .= sh_line('SCRIPTDIR', $scriptdir, 0);
    $text .= "\n. \"\${SCRIPTDIR}/config_defaults.sh\"\n";
    return $text;
}

sub sh_line {
    my ($name, $value, $export) = @_;
    (my $q = $value) =~ s/'/'\\''/g;
    return ($export ? 'export ' : '') . "$name='$q'\n";
}

#
# helpers
#

# Run a command which prints name\0value\0 pairs; return them as a hash.
sub run_and_read {
    my ($cmd, $layer) = @_;
    open(my $fh, '-|', @$cmd) or die "could not run $cmd->[0]: $!\n";
    binmode $fh, $layer;
    local $/;
    my $out = <$fh> // '';
    close $fh or die "$cmd->[-1]: could not be loaded (exit status " . ($? >> 8) . ")\n";
    my @f = split /\0/, $out, -1;
    pop @f if @f % 2;    # the empty field after the last \0
    my %h;
    while (my ($k, $v) = splice(@f, 0, 2)) {
        $h{$k} = $v;
    }
    return %h;
}

sub find_in_inc {
    my $rel = shift;
    for my $dir (grep { !ref } @INC) {
        my $f = File::Spec->catfile($dir, $rel);
        return $f if -e $f;
    }
    die "$rel not found in \@INC\n";
}

# Names in the order they are first assigned in $file; the rest sorted.
sub order_in_file {
    my ($file, $re) = @_;
    open(my $fh, '<', $file) or return ();
    local $/;
    my $text = <$fh>;
    my (%seen, @order);
    while ($text =~ /$re/g) {
        push @order, $1 unless $seen{$1}++;
    }
    return @order;
}

sub ordered {
    my ($keys, $order) = @_;
    my %want = map { $_ => 1 } @$keys;
    my %pos;
    @pos{@$order} = (0 .. $#$order);
    return sort { ($pos{$a} // 1e9) <=> ($pos{$b} // 1e9) || $a cmp $b } grep { $want{$_} } @$keys;
}

sub max_len {
    my $m = 0;
    for (@_) { $m = length if length > $m }
    return $m;
}

sub check_not_there {
    return if $Force;
    for (@_) {
        die "$_ already exists; move it away or use --force\n" if -e $_;
    }
}

sub write_file {
    my ($file, $text) = @_;
    my $old = umask 077;
    open(my $fh, '>:encoding(UTF-8)', $file) or die "could not write $file: $!\n";
    print $fh $text;
    close $fh or die "could not write $file: $!\n";
    umask $old;
    chmod 0600, $file;
}
