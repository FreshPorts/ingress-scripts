#!/usr/local/bin/perl -w
#
# Copyright (c) 2026 Dan Langille
#
# List the VuXML entries (vulns) which mark no commit, and the ranges which
# cannot work, so mistakes in vuln.xml and in our matching can be found.
#
# A vuln which marks nothing is usually fine: the port was fixed before the
# first version FreshPorts has recorded for it.  Now and then it is a mistake,
# and nothing else reports those.  This is a report for a person to read.  It
# is not a sanity test, and it exits 0 whatever it finds.
#
# The sections, in the order they are printed:
#
#   MISSED    A recorded version is in the range, but the vuln marks nothing.
#             The mistake is ours: that vuln needs processing again.
#
#   HYPHEN    A version in the range contains a -.  pkg takes everything up
#             to the last - as the package name, so 11.4.3+security-01 is
#             compared as 01.  Listed whether or not the vuln marks anything,
#             because such a range can also match too much.
#
#   EMPTY     No version can be in the range, such as ge 2.0 with lt 1.0.
#             Also listed whether or not the vuln marks anything.
#
#   TOO NEW   Every version the port has had is older than the range.  Either
#             the port skipped those versions, or the range has a typing
#             mistake: postgresql-jdbc was given 47.7.4 for a 42.7.x port.
#
#   NO NAME   No port has, or is recorded as having had, any of the package
#             names.  Often a misspelling: openss40 for openssl40.  Names are
#             recorded with each commit only since 2018-09, so an old vuln
#             for a port since renamed is listed here too.
#
#   BETWEEN   The port has older versions and newer ones, but none in the
#             range.
#
#   TOO OLD   Every version recorded for the port is newer than the range.
#             This is the usual, harmless case, so only the number is given
#             unless --all is used.
#
# A vuln in HYPHEN or EMPTY which marks nothing is not listed again in the
# sections below those two.
#
# Vulns only for the base system (FreeBSD, FreeBSD-kernel, or <system>) have
# no port to match.  They are counted, not listed.
#
# The names and versions are looked up, and compared, by the same code which
# marks the commits: FreshPorts::vuxml_mark_commits.  The exception is
# versions which are only numbers and dots: see PlainOrder() below.
#
# It changes nothing: the transaction is READ ONLY, and is closed before the
# comparisons start.  A comparison which needs pkg takes about 9 ms on dvl.
#
# See https://github.com/FreshPorts/freshports/issues/87
#
# Run it as the freshports user, which can read the database password:
#
#   sudo -u freshports /usr/local/libexec/freshports/vuxml-unmatched.pl
#
# usage: vuxml-unmatched.pl [--since YYYY-MM-DD] [--all]
#
#   --since YYYY-MM-DD   only vulns with an entry date on or after this
#   --all                list the TOO OLD vulns as well
#

use strict;
use Getopt::Long;

use FreshPorts::database;
use FreshPorts::vuxml_mark_commits;

my $Since = '';
my $All   = 0;

sub usage {
	print STDERR "usage: $0 [--since YYYY-MM-DD] [--all]\n";
	exit 1;
}

GetOptions('since=s' => \$Since, 'all' => \$All) || usage();
usage() if @ARGV;
usage() if $Since ne '' && $Since !~ /^\d{4}-\d{2}-\d{2}$/;

binmode(STDOUT, ':encoding(UTF-8)');

my $dbh = FreshPorts::Database::GetDBHandle() || die "$0: could not connect to the database\n";
$dbh->{RaiseError} = 1;
$dbh->do('SET TRANSACTION READ ONLY');

my $Marker = FreshPorts::vuxml_mark_commits->new(DBHandle => $dbh);

# vuxml_mark_commits.pm prints as it works.  Send that nowhere.
open(my $Null, '>', '/dev/null') || die "$0: could not open /dev/null: $!\n";

sub Quietly {
	my $code   = shift;
	my $stdout = select($Null);
	my @result = eval { $code->() };
	my $error  = $@;
	select($stdout);
	die $error if $error;

	return @result;
}

#
# Which is newer, when that is plain from the numbers alone?  Returns -1 or 1
# as the first version is older or newer, or undef: ask pkg.
#
# Most versions are only numbers and dots, and starting pkg for each of those
# took most of the run.  The first number which differs decides it, as it does
# for pkg.  Anything else is for pkg: letters, a *, a -, different epochs, or
# versions which differ only in length or in PORTREVISION.
#
sub PlainOrder {
	my ($one, $two) = @_;

	my $plain = qr/^(\d{1,15}(?:\.\d{1,15})*)(?:_\d+)?(?:,(\d+))?$/;

	my ($numbers1, $epoch1) = $one =~ $plain or return undef;
	my ($numbers2, $epoch2) = $two =~ $plain or return undef;
	return undef if ($epoch1 // 0) != ($epoch2 // 0);

	my @one = split(/\./, $numbers1);
	my @two = split(/\./, $numbers2);
	while (@one && @two) {
		my $order = shift(@one) <=> shift(@two);
		return $order if $order;
	}

	return undef;
}

#
# Is $version $op $bound, e.g. is 1.2 lt 1.3?  The same few comparisons come
# up again and again, so each answer from pkg is kept.
#
my %Tested;

sub Test {
	my ($version, $op, $bound) = @_;

	my $order = PlainOrder($version, $bound);
	if (defined($order)) {
		return $order < 0 ? $op =~ /^(?:lt|le)$/ : $op =~ /^(?:gt|ge)$/;
	}

	my $key = join("\0", $version, $op, $bound);
	if (!defined($Tested{$key})) {
		($Tested{$key}) = Quietly(sub { $Marker->TestVersionValues($version, $op, $bound) });
	}

	return $Tested{$key};
}

#
# A range is one or two bounds: [ [ 'ge', '1.0' ], [ 'lt', '1.3' ] ]
#
sub RangeText {
	return join(' ', map { "$_->[0] $_->[1]" } @{ $_[0] });
}

# Where is this version: 'in' the range, 'below' it, or 'above' it?
sub Position {
	my ($version, $range) = @_;

	for my $bound (@$range) {
		my ($op, $v) = @$bound;
		next if Test($version, $op, $v);

		return 'below' if $op eq 'gt' || $op eq 'ge';
		return 'above' if $op eq 'lt' || $op eq 'le';
		return Test($version, 'lt', $v) ? 'below' : 'above';    # eq
	}

	return 'in';
}

#
# Can no version be in this range?  Only the two bounds are compared, so a
# range such as gt 1.0 lt 1.0_1, with nothing between them, is not noticed.
#
sub IsEmpty {
	my $range = shift;

	my ($low)  = grep { $_->[0] =~ /^(?:gt|ge)$/ } @$range;
	my ($high) = grep { $_->[0] =~ /^(?:lt|le)$/ } @$range;
	return 0 unless $low && $high;

	return 0 if Test($low->[1], 'lt', $high->[1]);
	return 0 if $low->[0] eq 'ge' && $high->[0] eq 'le' && Test($low->[1], 'eq', $high->[1]);

	return 1;
}

#
# Read everything needed from the database.
#
# LEFT JOIN, so a vuln with nothing for us to match is still counted.
#
my $sth = $dbh->prepare("
SELECT V.id, V.vid, V.topic, V.date_entry,
       VN.name, VR.operator1, VR.version1, VR.operator2, VR.version2
  FROM vuxml V
  LEFT JOIN vuxml_affected VA ON VA.vuxml_id          = V.id AND VA.type = 'package'
  LEFT JOIN vuxml_names    VN ON VN.vuxml_affected_id = VA.id
  LEFT JOIN vuxml_ranges   VR ON VR.vuxml_affected_id = VA.id
 WHERE coalesce(V.date_entry, '') >= ?
 ORDER BY V.date_entry DESC, V.vid, VN.name, VR.id");
$sth->execute($Since);

my @Vulns;    # newest first
my %ByID;

while (my $row = $sth->fetchrow_hashref()) {
	my $vuln = $ByID{$row->{id}};
	if (!$vuln) {
		$vuln = $ByID{$row->{id}} = {
			vid    => $row->{vid},
			topic  => $row->{topic},
			date   => $row->{date_entry} // 'no date',
			marks  => 0,
			ranges => {},    # package name => [ range, ... ]
		};
		push @Vulns, $vuln;
	}

	next unless defined($row->{name}) && defined($row->{operator1});
	next if $row->{name} =~ /^FreeBSD(?:-kernel)?$/;

	my @range = ([ $row->{operator1}, $row->{version1} ]);
	push @range, [ $row->{operator2}, $row->{version2} ] if defined($row->{operator2}) && $row->{operator2} ne '';
	push @{ $vuln->{ranges}{$row->{name}} }, \@range;
}
$sth->finish();

$sth = $dbh->prepare('SELECT vuxml_id, count(*) AS marks FROM commit_log_ports_vuxml GROUP BY vuxml_id');
$sth->execute();
while (my $row = $sth->fetchrow_hashref()) {
	$ByID{$row->{vuxml_id}}{marks} = $row->{marks} if $ByID{$row->{vuxml_id}};
}
$sth->finish();

# The versions recorded for each package name in a vuln which marks nothing.
my %Versions;
for my $vuln (grep { !$_->{marks} } @Vulns) {
	for my $name (keys %{ $vuln->{ranges} }) {
		next if $Versions{$name};

		my %seen;
		for my $commit (Quietly(sub { $Marker->CommitsForThisPackage($name) })) {
			$seen{ $Marker->PackageVersion(@{$commit}{qw(port_version port_revision port_epoch)}) } = 1;
		}
		$Versions{$name} = [ sort keys %seen ];
	}
}

$dbh->rollback();
$dbh->disconnect();

#
# Put each vuln in its section.
#
my @Sections = (
	[ 'MISSED',  'a recorded version is in the range, but nothing is marked: process these again' ],
	[ 'HYPHEN',  'a version contains a -, so pkg compares only what follows the last one' ],
	[ 'EMPTY',   'no version can be in the range' ],
	[ 'TOO NEW', 'every version the port has had is older than the range' ],
	[ 'NO NAME', 'no port is recorded with any of these package names' ],
	[ 'BETWEEN', 'the port has older and newer versions, but none in the range' ],
	[ 'TOO OLD', 'every version recorded for the port is newer than the range' ],
);
my %Found = map { $_->[0] => [] } @Sections;

my $Marked   = 0;
my $BaseOnly = 0;

for my $vuln (@Vulns) {
	my $ranges = $vuln->{ranges};

	$Marked++ if $vuln->{marks};

	if (!%$ranges) {
		$BaseOnly++ if !$vuln->{marks};
		next;
	}

	#
	# Several package names usually share the same ranges, so each line is
	# keyed on what it says about a range, with the names collected.
	#
	my %lines;    # section => { text => { name => 1 } }

	for my $name (keys %$ranges) {
		for my $range (@{ $ranges->{$name} }) {
			my $text = RangeText($range);

			my @hyphens = grep { /-/ } map { $_->[1] } @$range;
			if (@hyphens) {
				my $read = join(', ', map { my ($end) = /([^-]*)$/; "$_ is read as '$end'" } @hyphens);
				$lines{'HYPHEN'}{"$text ($read)"}{$name} = 1;
			} elsif (IsEmpty($range)) {
				$lines{'EMPTY'}{$text}{$name} = 1;
			}

			next if $vuln->{marks};

			my $versions = $Versions{$name};
			if (!@$versions) {
				$lines{'NO NAME'}{$text}{$name} = 1;
				next;
			}

			my %position;
			for my $version (@$versions) {
				my $position = Position($version, $range);
				push @{ $position{$position} }, $version;
				last if $position eq 'in';
			}

			if ($position{in}) {
				$lines{'MISSED'}{"$text (has $position{in}[0])"}{$name} = 1;
			} elsif ($position{below} && $position{above}) {
				$lines{'BETWEEN'}{$text}{$name} = 1;
			} elsif ($position{below}) {
				$lines{'TOO NEW'}{"$text (newest is " . Newest($position{below}) . ')'}{$name} = 1;
			} else {
				$lines{'TOO OLD'}{$text}{$name} = 1;
			}
		}
	}

	#
	# HYPHEN and EMPTY are about the range, and are always listed.  Of the
	# others, a vuln goes in the first one which fits: with two package
	# names, one unknown and one TOO NEW, it is the TOO NEW which matters.
	#
	my @where = grep { $lines{$_} } ('HYPHEN', 'EMPTY');
	if ($lines{'MISSED'}) {
		unshift @where, 'MISSED';
	} elsif (!@where && !$vuln->{marks}) {
		@where = (grep { $lines{$_} } ('TOO NEW', 'BETWEEN', 'TOO OLD', 'NO NAME'))[0];
	}

	push @{ $Found{$_} }, { vuln => $vuln, lines => $lines{$_} } for @where;
}

sub Newest {
	my ($newest, @rest) = @{ $_[0] };

	for my $version (@rest) {
		$newest = $version if Test($version, 'gt', $newest);
	}

	return $newest;
}

#
# Print it: the numbers first, then the lists.
#
my $Unmarked = @Vulns - $Marked - $BaseOnly;

print scalar(@Vulns) . ' vulns' . ($Since ne '' ? " entered since $Since" : '') . ": $Marked mark at least one commit, "
    . "$BaseOnly have no port to match, $Unmarked mark nothing.\n\n";

printf "%6d  %-7s  %s\n", scalar(@{ $Found{$_->[0]} }), @$_ for @Sections;

for my $section (@Sections) {
	my ($title, $about) = @$section;
	my @found = @{ $Found{$title} };

	next if !@found;
	next if $title eq 'TOO OLD' && !$All;

	print "\n\n$title: $about\n";

	for my $found (@found) {
		my $vuln  = $found->{vuln};
		my $topic = $vuln->{topic} // '';
		$topic =~ s/\s+/ /g;

		print "\n$vuln->{date}  $vuln->{vid}  marks: $vuln->{marks}\n";
		print "    $topic\n";
		for my $text (sort keys %{ $found->{lines} }) {
			print '    ' . join(', ', sort keys %{ $found->{lines}{$text} }) . ": $text\n";
		}
	}
}

exit 0;
