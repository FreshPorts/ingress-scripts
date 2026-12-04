#!/bin/sh
#
# Compare the package versions in the ports INDEX with the ones FreshPorts
# holds, and write out the list of ports which need refreshing.
#
# A port's version can change without a commit to its own directory: a master
# port moves, or an included Makefile does.  Nothing tells the ingress to
# refresh those ports, so they sit in the database at an old version.  This
# finds them by comparing every port against the INDEX.
#
# usage: compare-index.sh [-b] [-c COMMIT] [-i INDEX] [-o OUTDIR] [-F]
#
#   -b         build the INDEX first, in the index jail.  Without this the
#              INDEX already sitting in that jail is used, however old.
#   -F         compare even if the INDEX has not changed since the last run.
#              For testing: the comparison is the part worth repeating.
#   -c COMMIT  check the index jail's ports tree out at this commit before
#              building.  Only meaningful with -b.
#   -i INDEX   compare against this INDEX instead of the index jail's own
#   -o OUTDIR  where to write the lists (default: $SPOOLINGDIR)
#
# The INDEX is checksummed, and the checksum kept in SPOOLINGDIR.  An INDEX
# which has not changed since the last run is not processed again.  Note this
# gates on one of the two inputs: the database moves independently, so after
# commit processing catches up the answer can differ while the INDEX has not.
# Pass -F to compare anyway, or remove the checksum:
#
#   rm ${SPOOLINGDIR}/compare-index.md5
#
# Writes five files to OUTDIR, one port per line:
#
#   refresh.txt             the version goes up: FreshPorts trails the INDEX,
#                           so refresh these
#   index-behind.txt        the version goes down: the INDEX trails the ports
#                           tree, so refreshing would change nothing
#   not-in-index.txt        in FreshPorts, absent from the INDEX
#   not-in-freshports.txt   in the INDEX, absent from FreshPorts
#   stale-depends.txt       FreshPorts says the port depends on something the
#                           INDEX says it no longer needs.  Refreshed apart:
#                           see STALE DEPENDENCIES below.
#
# and stale-depends-detail.txt beside it: each of those ports, a tab, and the
# dependencies the INDEX no longer has, space separated.
#
# Which way a version moved is decided by pkg version -t, which knows ports
# version ordering; the query can only compare for equality.  See
# https://man.freebsd.org/cgi/man.cgi?pkg-version
#
# Runs as the freshports user.  Building needs sudo: to fetch into and check
# out the index jail's ports tree, and to run make in that jail.  See SUDOERS
# below.
# Neither is needed without -b.
#
# Only the version is compared: ports.pkgversion, which is make's own
# PKGVERSION and so includes PORTREVISION and PORTEPOCH.  The
# package name is not: a port's PKGNAMEPREFIX follows DEFAULT_VERSIONS, so
# py311-foo and py312-foo are the same port at the same version.  An
# OSVERSION spliced into a version is ignored too, since it says more about
# the machine than the port.
#
# STALE DEPENDENCIES
#
# A port's dependencies are worked out when FreshPorts refreshes it, and like
# the version they can change without a commit to the port: a change to
# DEFAULT_VERSIONS in Mk/bsd.default-versions.mk moves every port using perl
# from lang/perl5.40 to lang/perl5.42 at once (FreshPorts/freshports#47).
# The version usually stays put, so the comparison above does not see it.
#
# So the dependencies are compared too.  FreshPorts' side is
# port_dependencies, everything but test dependencies, which the INDEX does
# not carry.  The INDEX side is the dependency fields of the INDEX, which
# make index has already expanded: they hold everything a port needs,
# directly or through another port.  A port is listed when FreshPorts has it
# depending on a port which appears nowhere in that expanded list.  That
# catches a dependency dropped or replaced -- the perl5.40 above -- but not
# one newly added; when a default version moves the old one is always
# dropped, so the port is still caught.
#
# The list is kept out of refresh.txt.  refresh-stale-depends.sh works through
# it, a limited number of ports a night.  Some ports are listed
# however often they are refreshed, because the refresh and make index do
# not agree on them: in November 2026 that was 83 ports flagged only for
# lang/gcc14, devel/llvm19 or devel/binutils (java/openjdk*,
# lang/spidermonkey*, the GNUstep ports).  Those alone would put refresh.txt
# over REFRESH_FROM_INDEX_MAX every night.  To refresh the list by hand:
#
#   refresh-listed-ports.pl ${SPOOLINGDIR}/stale-depends.txt
#
# The INDEX is built in the index jail rather than in the freshports one:
# make index needs perl, and the freshports jail has no packages installed.
# The index jail carries its own ports tree, synchronised with the freshports
# one.
#
# Pass -c with the commit FreshPorts has finished processing.  The tree is
# checked out there first, so the INDEX describes the same tree state the
# database was built from.  Without it the INDEX describes whatever state
# that tree happens to be in, and anything which moved in between is reported
# as a difference when it is really just the two sides being read at
# different moments.
#
# SUDOERS
#
# These are matched literally, so they must agree with GIT, MAKE and the
# paths below, which are built from INDEX_JAIL_NAME, INDEX_JAIL_BASE_DIR and
# PORTSDIR in config.sh.
#
# freshports     ALL=(ALL) NOPASSWD:/usr/local/bin/git -C /jails/index/usr/ports fetch
# freshports     ALL=(ALL) NOPASSWD:/usr/local/bin/git -C /jails/index/usr/ports checkout *
# freshports     ALL=(ALL) NOPASSWD:/usr/sbin/jexec index /usr/bin/make -C /usr/ports index
#
# Only -b needs them, and only -c needs the first two.  Reading INDEXDIR and
# INDEXFILE writes nothing and runs as the invoking user, so a run against an
# INDEX built elsewhere -- or pointed at with -i -- needs no sudo at all.
#
# The checkout entry ends in a wildcard because the commit is supplied by the
# caller.  The script checks it is a hex hash of at least seven characters
# before passing it on, so an option cannot be smuggled through in its place.

if [ ! -f config.sh ]
then
	echo "config.sh not found by $0"
	exit 1
fi

. config.sh

# Every failure has to reach both syslog, for the scheduled runs, and stderr,
# for the person who just typed the command.  Logging only to syslog is how a
# failure looks like success at the terminal.
fatal() {
	$LOGGER -t $0[$$] "FATAL: $*"
	echo "$0: $*" >&2
	exit 1
}

info() {
	$LOGGER -t $0[$$] "$*"
	echo "$0: $*"
}

$LOGGER -t $0[$$] starts

if [ $OFFLINE = 1 ]
then
	$LOGGER -t $0[$$] exits because system is offline
	exit 0
fi

BUILD=0
FORCE=0
COMMIT=''
INDEX=''
OUTDIR="${SPOOLINGDIR}"

while getopts 'bFc:i:o:' option
do
	case $option in
	b)	BUILD=1        ;;
	F)	FORCE=1        ;;
	c)	COMMIT=$OPTARG ;;
	i)	INDEX=$OPTARG  ;;
	o)	OUTDIR=$OPTARG ;;
	*)	echo "usage: $0 [-b] [-c COMMIT] [-i INDEX] [-o OUTDIR] [-F]"; exit 1 ;;
	esac
done

# the ports tree of the index jail, as seen from the host
JAILPORTS="${INDEX_JAIL_BASE_DIR}${PORTSDIR}"

# The ports table holds a row per port per branch, so head has to be picked
# out or we would compare it against the quarterly branches as well.  The
# pathnames look like /ports/head/category/port -- that prefix is
# DB_Root_Prefix_PORTS in the perl config, not PORTSDIR.
#
# The query reads the base tables, not ports_active, so this is the only
# thing picking head out.  It also gives the origin: the pathname with this
# prefix taken off.
ELEMENT_HEAD_PREFIX="/ports/head"

# Spelled out in full because sudoers matches the command line literally, and
# these have to be the same strings there.
MAKE="/usr/bin/make"

# Reading INDEXDIR and INDEXFILE happens on the host, against the index
# jail's tree.  Both parts are needed: -C is where make runs; PORTSDIR is
# where it looks for the Mk files AND, through INDEXDIR, where the INDEX
# lands.  PORTSDIR defaults to /usr/ports whatever -C says, so without this
# the host's own ports tree is read instead of the jail's.
MAKEPORTS="-C ${JAILPORTS} PORTSDIR=${JAILPORTS}"

MD5="/sbin/md5"

# pkg version -t orders two port versions.  Nothing in SQL can.
PKG="/usr/local/sbin/pkg"

# Where the last INDEX checksum is kept.  SPOOLINGDIR, not OUTDIR: this has to
# survive a run which wrote its lists somewhere else.
MD5FILE="${SPOOLINGDIR}/compare-index.md5"

#
# config.sh is deployed separately from this script, so a new variable can be
# missing from it.  Unset expands to nothing, which silently builds a command
# with a hole in it -- jexec with no jail name, a path starting at the wrong
# root -- so check, and name the one which is missing.
#
required='INDEX_JAIL_BASE_DIR'

if [ $BUILD = 1 ]
then
	required="$required SUDO GIT INDEX_JAIL_NAME"
fi

for variable in $required
do
	eval value=\$$variable

	if [ "${value}x" = 'x' ]
	then
		fatal "$variable is not set in config.sh"
	fi
done

#
# save these values for use by psql via environment variables. The password is stored in ~/.pgpass
#
export PGDATABASE=$DB
export PGHOST=$HOST
export PGUSER=$DBUSER

# see also PGSSLMODE and PGSSLROOTCERT in config.sh

tsv=$(mktemp    ${SPOOLINGDIR}/compare-index-tsv.XXXXXX)    || exit 1
out=$(mktemp    ${SPOOLINGDIR}/compare-index-out.XXXXXX)    || exit 1
loaded=$(mktemp ${SPOOLINGDIR}/compare-index-loaded.XXXXXX) || exit 1
reasons=$(mktemp ${SPOOLINGDIR}/compare-index-reasons.XXXXXX) || exit 1

# the INDEX's dependencies going in, and the ports found stale coming out
depends=$(mktemp       ${SPOOLINGDIR}/compare-index-depends.XXXXXX)       || exit 1
depends_loaded=$(mktemp ${SPOOLINGDIR}/compare-index-depends-loaded.XXXXXX) || exit 1
stale=$(mktemp         ${SPOOLINGDIR}/compare-index-stale.XXXXXX)         || exit 1

trap "rm -f $tsv $out $loaded $reasons $depends $depends_loaded $stale" EXIT

# ^C or a kill: leave, and fail.  Removing the files is the EXIT trap's job.
# A trap which only removed them would let sh carry on to the next command
# with the files gone, and exit 0 at the end.
trap 'exit 1' HUP INT TERM

if [ "${COMMIT}x" != 'x' -a $BUILD = 0 ]
then
	fatal "-c is only meaningful with -b"
fi

if [ $BUILD = 1 ]
then
	if [ "${COMMIT}x" != 'x' ]
	then
		#
		# The commit reaches sudo, and the sudoers entry has to end in a
		# wildcard because it varies.  Check it is a hash and nothing else,
		# so no option can be smuggled through in its place.
		#
		case "$COMMIT" in
		*[!0-9a-f]*)
			fatal "commit '$COMMIT' is not a hex hash"
			;;
		esac

		if [ ${#COMMIT} -lt 7 ]
		then
			fatal "commit '$COMMIT' is too short to be a hash"
		fi

		#
		# Fetch first.  The commit FreshPorts has just processed is often
		# newer than anything this tree has seen, and checkout cannot find
		# a commit which was never fetched.
		#
		info "fetching into $JAILPORTS"
		if ! $SUDO $GIT -C $JAILPORTS fetch
		then
			fatal "could not fetch into $JAILPORTS"
		fi

		info "checking $JAILPORTS out at $COMMIT"
		if ! $SUDO $GIT -C $JAILPORTS checkout $COMMIT
		then
			fatal "could not check $JAILPORTS out at $COMMIT"
		fi
	else
		info "building the INDEX from $JAILPORTS as it stands, no commit given"
	fi

	#
	# make index runs inside the jail, where perl is.  PORTSDIR needs no
	# override there: /usr/ports is the tree.
	#
	info "building the INDEX in jail $INDEX_JAIL_NAME"
	if ! $SUDO /usr/sbin/jexec $INDEX_JAIL_NAME $MAKE -C $PORTSDIR index
	then
		fatal "could not build the INDEX in jail $INDEX_JAIL_NAME"
	fi
fi

if [ "${INDEX}x" = 'x' ]
then
	# Ask make where fetchindex puts the file rather than working it out.
	# INDEXDIR is where it lands, INDEXFILE is what it is called -- INDEX-15
	# on 15.x, INDEX-14 on 14.x -- so this keeps working across a major bump,
	# and says so out loud if either ever moves.
	#
	# No sudo: reading a variable writes nothing.
	indexdir=$($MAKE $MAKEPORTS -V INDEXDIR)
	indexfile=$($MAKE $MAKEPORTS -V INDEXFILE)

	if [ "${indexdir}x" = 'x' -o "${indexfile}x" = 'x' ]
	then
		fatal "could not determine INDEXDIR or INDEXFILE from $JAILPORTS"
	fi

	INDEX="${indexdir}/${indexfile}"
fi

if [ ! -f $INDEX ]
then
	fatal "no INDEX at $INDEX"
fi

if [ ! -s $INDEX ]
then
	fatal "the INDEX at $INDEX is empty"
fi

md5=$($MD5 -q $INDEX)

if [ "${md5}x" = 'x' ]
then
	fatal "could not checksum $INDEX"
fi

if [ -f $MD5FILE ]
then
	previous=$(cat $MD5FILE)
else
	previous=''
fi

info "INDEX $INDEX md5 $md5, previously ${previous:-none}"

if [ "$md5" = "$previous" ]
then
	if [ $FORCE = 0 ]
	then
		info "INDEX unchanged, not processing"
		exit 0
	fi

	info "INDEX unchanged, processing anyway: -F"
else
	info "INDEX changed, processing"
fi

if ! ${SCRIPTDIR}/index_pkgversions.py -i $INDEX -o $tsv -d $depends
then
	fatal "could not parse $INDEX"
fi

if [ ! -s $tsv ]
then
	fatal "no packages parsed out of $INDEX"
fi

info "$(wc -l < $tsv | tr -d ' ') packages read from the INDEX"

# Not fatal when empty: an INDEX in which nothing depends on anything is
# unlikely, but it is not malformed.
info "$(wc -l < $depends | tr -d ' ') dependencies read from the INDEX"

#
# The whole comparison runs in one psql session, so index_ports can be a TEMP
# table and nothing is left behind in the database.  The SELECT goes into a
# TEMP VIEW first because a psql \copy has to fit on one line.
#
# Timed as a whole: the load, the index and the comparison together.
#
started=$(/bin/date +%s)

# ON_ERROR_STOP is what makes a failed statement a failed run.  Without it
# psql complains on stderr and still exits 0, so a broken query, a missing
# table or a refused connection all look like a clean run with no differences.
# sslcertmode=disable to avoid: could not open certificate file
# "/root/.postgresql/postgresql.crt": Permission denied.  The server asks for
# a client certificate, libpq looks for one under $HOME, and $HOME is not
# ours when this is run through su.  We authenticate by password from
# ~/.pgpass, so there is no certificate to find.  Same reason, same string,
# as most-active-users.sh.
#
if ! $PSQL --quiet --no-psqlrc -v ON_ERROR_STOP=1 "sslcertmode=disable" <<EOF
--
-- pkgversion is the version the comparison actually uses, worked out once
-- as the rows land rather than once per comparison.  Same three rules as
-- the FreshPorts side below: take what follows the last hyphen, strip an
-- OSVERSION, and write (empty) for what is left of a version which was
-- nothing but an OSVERSION.
--
-- (empty), never ''.  The shell reads these rows splitting on tabs, and a
-- tab is whitespace to read: two in a row are one separator, so an empty
-- field vanishes and the rest shift left.  In the version list, an empty
-- entry would vanish the same way when the list is split on spaces.
--
-- Both sides are written this way, so the column holds exactly what is
-- compared and exactly what is shown, and the two cannot drift apart.
--
-- Generated rather than filled in afterwards: \copy computes it as it
-- loads, so there is no second pass over the rows and none of them are
-- rewritten.  regexp_replace, NULLIF and COALESCE are all immutable, which
-- a generated column requires.  Needs PostgreSQL 12 or newer.
--
CREATE TEMP TABLE index_ports (
    origin       text NOT NULL,
    pkgname      text NOT NULL,
    package_name text NOT NULL,
    pkgversion   text NOT NULL GENERATED ALWAYS AS (
                     COALESCE(NULLIF(regexp_replace(regexp_replace(
                       regexp_replace(pkgname, '^.*-', ''),
                       '\.1[3-9][0-9]{5}(\$|[_,])', '\1'),
                       '^1[3-9][0-9]{5}(\$|[_,])', '\1'), ''), '(empty)')) STORED
);

\copy index_ports (origin, pkgname, package_name) FROM '$tsv'

\copy (SELECT count(*) FROM index_ports) TO '$loaded'

-- (origin, pkgversion) serves the NOT EXISTS below as a plain index probe,
-- and origin alone serves the version list beside it
CREATE INDEX ON index_ports (origin, pkgversion);

--
-- VACUUM as well as ANALYZE.  A COPY leaves the visibility map unset, which
-- makes an index only scan visit the heap for every probe anyway.  VACUUM
-- sets the map, so the probes stay in the index where they belong.
--
VACUUM ANALYZE index_ports;

--
-- strip_osversion(): an OSVERSION says more about the machine which ran make
-- than about the port, so take it out of the version before comparing.  Both
-- sides carry one now, and not necessarily the same one: the INDEX's comes
-- from the index jail, pkgversion's from wherever that port was refreshed.
-- It appears in two shapes:
--
--   spliced in    13.1.0.1501502,2  ->  13.1.0,2
--   on its own    1501503           ->  (nothing left)
--
-- 1[3-9][0-9]{5} is any OSVERSION from 13.0 to 19.x: seven digits, the
-- first two the major release.  It was 1[45] until November 2026, which
-- would have stopped working the day a host or the index jail ran 16.
-- Not any seven digits: a port's own version can end in a seven digit
-- number, and the narrower the pattern, the less of that it can eat.
-- Both the index_ports column above and the fp side below use it.
--
CREATE TEMP VIEW comparison AS
--
-- The FreshPorts side is ports.pkgversion: what make -V PKGVERSION said when
-- the port was last refreshed, so the same value the INDEX was built from,
-- rather than one put back together from PORTVERSION, PORTREVISION and
-- PORTEPOCH.  ports_active does not carry that column, so this reads the base
-- tables, and does by hand what the view does: element status 'A', or
-- deleted ports come along too.
--
-- A NULL pkgversion stays NULL -- \N to the shell, logged as none -- rather
-- than becoming (empty): a port never refreshed since the column was added is
-- not the same thing as a version stripped down to nothing.
--
WITH fp AS (
    SELECT substr(EP.pathname, length('${ELEMENT_HEAD_PREFIX}/') + 1) AS origin,
           -- (empty) rather than '', for the reason given at index_ports above
           CASE WHEN P.pkgversion IS NULL THEN NULL
                ELSE COALESCE(NULLIF(regexp_replace(regexp_replace(
                       P.pkgversion,
                       '\.1[3-9][0-9]{5}(\$|[_,])', '\1'),
                       '^1[3-9][0-9]{5}(\$|[_,])', '\1'), ''), '(empty)')
           END AS pkgversion
      FROM ports P
      JOIN element          E  ON E.id          = P.element_id
      JOIN element_pathname EP ON EP.element_id = P.element_id
     WHERE E.status = 'A'
       AND EP.pathname LIKE '${ELEMENT_HEAD_PREFIX}/%'
),
idx_origins AS (
    SELECT DISTINCT origin FROM index_ports
)
SELECT COALESCE(fp.origin, o.origin) AS origin,
       CASE WHEN fp.origin IS NULL THEN 'not-in-freshports'
            WHEN o.origin  IS NULL THEN 'not-in-index'
            ELSE 'refresh'
       END AS bucket,
       -- the two sides of the comparison, already normalised on both sides,
       -- so a refresh can say why it is one.  An origin can appear in the
       -- INDEX more than once, one row per flavor, hence the list.
       fp.pkgversion AS freshports_version,
       (SELECT string_agg(DISTINCT i.pkgversion, ' ' ORDER BY i.pkgversion)
          FROM index_ports i
         WHERE i.origin = o.origin) AS index_versions
  FROM fp
  FULL OUTER JOIN idx_origins o ON o.origin = fp.origin
 WHERE fp.origin IS NULL
    OR o.origin  IS NULL
    OR NOT EXISTS (SELECT 1 FROM index_ports i
                    WHERE i.origin     = fp.origin
                      AND i.pkgversion = fp.pkgversion)
 ORDER BY bucket, origin;

\copy (SELECT * FROM comparison) TO '$out'

--
-- The dependencies, for STALE DEPENDENCIES at the top of this script.
-- origin, depends_origin: archivers/R-cran-zip needs lang/gcc14.
--
CREATE TEMP TABLE index_depends (
    origin         text NOT NULL,
    depends_origin text NOT NULL
);

\copy index_depends (origin, depends_origin) FROM '$depends'

\copy (SELECT count(*) FROM index_depends) TO '$depends_loaded'

-- the pair is all the NOT EXISTS below asks for, so it is answered from
-- the index alone; VACUUM for the same reason as index_ports above
CREATE INDEX ON index_depends (origin, depends_origin);

VACUUM ANALYZE index_depends;

--
-- One row per stale port: the port, then the ports FreshPorts has it
-- depending on which the INDEX does not, space separated.
--
-- Only ports in the INDEX: one absent from it is in not-in-index already,
-- and there is nothing to compare its dependencies with.  Both ends of a
-- dependency are picked out on head, as the comparison above does.  The
-- port itself is skipped as a dependency: the INDEX never lists a port
-- among its own dependencies, so it would always look stale.
--
-- A dependency on a deleted port is kept.  It is exactly the sort which
-- goes stale: lang/perl5.32 is long gone.
--
CREATE TEMP VIEW stale_depends AS
WITH fp_depends AS (
    SELECT DISTINCT
           substr(EP.pathname,  length('${ELEMENT_HEAD_PREFIX}/') + 1) AS origin,
           substr(EPD.pathname, length('${ELEMENT_HEAD_PREFIX}/') + 1) AS depends_origin
      FROM port_dependencies D
      JOIN ports            P   ON P.id           = D.port_id
      JOIN element          E   ON E.id           = P.element_id
      JOIN element_pathname EP  ON EP.element_id  = P.element_id
      JOIN ports            PD  ON PD.id          = D.port_id_dependent_upon
      JOIN element_pathname EPD ON EPD.element_id = PD.element_id
     WHERE E.status = 'A'
       AND D.dependency_type <> 'T'
       AND EP.pathname  LIKE '${ELEMENT_HEAD_PREFIX}/%'
       AND EPD.pathname LIKE '${ELEMENT_HEAD_PREFIX}/%'
)
SELECT f.origin,
       string_agg(f.depends_origin, ' ' ORDER BY f.depends_origin) AS stale
  FROM fp_depends f
 WHERE f.depends_origin <> f.origin
   AND EXISTS (SELECT 1 FROM index_ports i WHERE i.origin = f.origin)
   AND NOT EXISTS (SELECT 1 FROM index_depends d
                    WHERE d.origin         = f.origin
                      AND d.depends_origin = f.depends_origin)
 GROUP BY f.origin
 ORDER BY f.origin;

\copy (SELECT * FROM stale_depends) TO '$stale'
EOF
then
	fatal "the comparison failed after $(( $(/bin/date +%s) - started ))s -- see the psql errors above"
fi

info "the comparison took $(( $(/bin/date +%s) - started ))s"

#
# Confirm we compared against what we just parsed.  Loading a stale file, or
# loading nothing at all, otherwise reports a clean run.
#
expected=$(wc -l < $tsv | tr -d ' ')
actual=$(cat $loaded)

if [ "${actual}x" = 'x' ]
then
	fatal "psql returned no row count -- did it connect?"
fi

if [ "$actual" != "$expected" ]
then
	fatal "loaded $actual rows but the INDEX gave $expected"
fi

info "$actual rows loaded and compared"

expected=$(wc -l < $depends | tr -d ' ')
actual=$(cat $depends_loaded)

if [ "$actual" != "$expected" ]
then
	fatal "loaded $actual dependencies but the INDEX gave $expected"
fi

info "$actual dependencies loaded and compared"

# start from empty, so a bucket which found nothing this time says so
for bucket in refresh index-behind not-in-index not-in-freshports stale-depends
do
	: > ${OUTDIR}/${bucket}.txt || fatal "could not write ${OUTDIR}/${bucket}.txt"
done

# \N is how \copy writes a NULL: a port FreshPorts holds with no version at
# all, or a side which has no version because the origin is missing from it.
# (empty) is how the query writes a version stripped down to nothing.
show() {
	case "$1" in
	'\N')		echo 'none'  ;;
	'(empty)')	echo 'empty' ;;
	*)		echo "$1"    ;;
	esac
}

#
# The lists stay one port per line; the reason for each goes to $reasons, to
# be logged.
#
# A differing version is split by which way it moved.  'pkg version -t a b'
# prints '<' when a is the older, so '<' here is FreshPorts trailing the
# INDEX: the version goes up and the port wants refreshing.  '>' is the INDEX
# trailing the ports tree, which refreshing would not change.
#
# An origin can hold more than one INDEX version, one per flavor, so every
# one of them has to agree before we believe the direction.
#
while IFS='	' read -r origin bucket fpversion indexversions
do
	if [ "$bucket" != 'refresh' ]
	then
		echo "$origin" >> ${OUTDIR}/${bucket}.txt
		continue
	fi

	up=0
	down=0

	case "$fpversion" in
	'\N'|'(empty)')
		# nothing to order against; refreshing is the harmless choice
		;;
	*)
		for indexversion in $indexversions
		do
			# nothing to order against, so the flavors cannot be said to
			# agree; count it as up, since refreshing is the harmless choice
			if [ "$indexversion" = '(empty)' ]
			then
				up=$((up + 1))
				continue
			fi

			case $($PKG version -t "$fpversion" "$indexversion" 2>/dev/null) in
			'<')	up=$((up + 1))     ;;
			'>')	down=$((down + 1)) ;;
			esac
		done
		;;
	esac

	if [ $down -gt 0 -a $up = 0 ]
	then
		echo "$origin" >> ${OUTDIR}/index-behind.txt
		echo "index behind: $origin: FreshPorts has $(show "$fpversion"), INDEX has $(show "$indexversions")" >> $reasons
	else
		echo "$origin" >> ${OUTDIR}/refresh.txt
		echo "refresh: $origin: FreshPorts has $(show "$fpversion"), INDEX has $(show "$indexversions")" >> $reasons
	fi
done < $out

#
# Not part of refresh.txt: see STALE DEPENDENCIES at the top.
#
# The ports go to stale-depends.txt, one per line, so refresh-listed-ports.pl
# can take it as it is.  Why each one is there -- what FreshPorts has it
# depending on which the INDEX does not -- goes to stale-depends-detail.txt
# rather than to syslog with the other reasons: after a default version
# moves this is thousands of ports, and stays that way until someone
# refreshes them all.  The count still reaches syslog below.
#
cut -f 1 $stale > ${OUTDIR}/stale-depends.txt || fatal "could not write ${OUTDIR}/stale-depends.txt"
# cat, not cp: cp would carry over the 0600 mktemp gave $stale
cat $stale > ${OUTDIR}/stale-depends-detail.txt || fatal "could not write ${OUTDIR}/stale-depends-detail.txt"

if [ -s $reasons ]
then
	$LOGGER -t $0[$$] < $reasons
fi

for bucket in refresh index-behind not-in-index not-in-freshports stale-depends
do
	count=$(wc -l < ${OUTDIR}/${bucket}.txt | tr -d ' ')
	msg="${count}	${OUTDIR}/${bucket}.txt"
	$LOGGER -t $0[$$] "$msg"
	echo "$msg"
done

#
# Only now, with the lists written, is this INDEX one we have finished with.
# Recording it earlier would mean a failed run was never retried.
#
echo $md5 > $MD5FILE

$LOGGER -t $0[$$] ends

exit 0
