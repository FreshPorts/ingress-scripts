#!/bin/sh

# Compare port_dependencies_arch with the ports tree, some ports at a time:
# the dependencies which differ from amd64 on another architecture
# (FreshPorts/freshports#752).
#
# A port's own refresh keeps its rows up to date.  This is for what a refresh
# misses: most of the differences come from Mk/, and a commit there changes
# ports without touching them.  It is also how the table is filled on a host
# which has just got it.
#
# A pass goes through every port on head, in order, RECHECK_ARCH_DEPENDS_MAX
# ports per run.  A pass takes about an hour of running time (December
# 2026, one arch), and a new one starts RECHECK_ARCH_DEPENDS_DAYS after the
# last one started.
#
# job-waiting.pl runs this, with no arguments, when RECHECKARCHDEPENDSFLAG
# exists.  compare-index-daily.sh raises that flag each night, whether or not
# a pass is due; this decides.  It is one of job-waiting.pl's idle jobs: run
# only when no commit is waiting to be loaded, and told to stop, between
# ports, as soon as one arrives.  With ports left, it raises its own flag
# again, and JOBWAITINGFLAG, so freshports.sh runs it again after loading
# whatever commits came in.  See refresh-stale-depends.sh, which works the
# same way.
#
# ${SPOOLINGDIR}/arch-depends-pass.txt remembers the pass: when it started
# (seconds since the epoch), a tab, and the port to carry on from.  No port:
# that pass is finished.  To start again from the top, remove the file.
#
# config.sh is sourced by absolute path because job-waiting.pl runs this with
# whatever working directory it happens to have.

. /usr/local/etc/freshports/config.sh

# The flag goes first, so one raised while this runs is not removed unread.
rm -f ${RECHECKARCHDEPENDSFLAG}

say() {
	$LOGGER -p local3.$1 -t FreshPorts "$0 $2"
}

fatal() {
	say err "FATAL: $1"
	exit 1
}

say notice 'has started.'

if [ $OFFLINE = 1 ]
then
	say notice 'exits because system is offline'
	exit 0
fi

for variable in RECHECK_ARCH_DEPENDS_MAX RECHECK_ARCH_DEPENDS_DAYS
do
	eval value=\$$variable

	case "$value" in
	''|*[!0-9]*)	fatal "$variable '$value' is not a number" ;;
	esac
done

if [ $RECHECK_ARCH_DEPENDS_MAX = 0 ]
then
	say notice 'has nothing to do: RECHECK_ARCH_DEPENDS_MAX is 0'
	exit 0
fi

# not until the table exists, which comes first: see GetArchDepends in port.pm
if [ ! -x ${FRESHPORTS_JAIL_BASE_DIR}/make-arch-depends.sh ]
then
	say notice "has nothing to do: ${FRESHPORTS_JAIL_BASE_DIR}/make-arch-depends.sh is not there"
	exit 0
fi

PASS="${SPOOLINGDIR}/arch-depends-pass.txt"
INCOMING="${INGRESS_MSGDIR}/incoming"

now=$(/bin/date +%s)
started=
from=

if [ -s $PASS ]
then
	started=$(cut -f 1 $PASS)
	from=$(cut -f 2 $PASS)
	case "$started" in
	''|*[!0-9]*)	fatal "$PASS does not start with a number; remove it to start a new pass" ;;
	esac
fi

if [ -z "$from" ]
then
	# Half a day early counts, or a flag raised a minute sooner than last
	# time would put the pass off until the next night.
	if [ -n "$started" ] && [ $(( now - started )) -lt $(( RECHECK_ARCH_DEPENDS_DAYS * 86400 - 43200 )) ]
	then
		say notice "has nothing to do: the last pass started less than $RECHECK_ARCH_DEPENDS_DAYS days ago"
		exit 0
	fi

	say notice 'starts a new pass'
	started=$now
fi

output=$(mktemp ${SPOOLINGDIR}/recheck-arch-depends-output.XXXXXX) || exit 1

trap "rm -f $output" EXIT

# ^C or a kill: leave, and fail.  Removing the file is the EXIT trap's job.
trap 'exit 1' HUP INT TERM

# the tree is wherever the last commit left it, perhaps on a quarterly branch
. ${SCRIPTDIR}/checkout-loaded-head.sh || exit 1
checkout_loaded_head || exit 1

${SCRIPTDIR}/set-arch-depends.pl --limit $RECHECK_ARCH_DEPENDS_MAX --yield-to $INCOMING ${from:+--from "$from"} > $output 2>&1
RESULT=$?

# job-waiting.pl sends this to its log
cat $output

next=$(sed -n 's/^set-arch-depends\.pl next: //p' $output)

#
# On a failure, carry on from where it stopped, if it said, but not until the
# nightly run raises the flag: raised here, the next run would fail too, a few
# seconds from now.
#
if [ $RESULT != 0 ]
then
	if [ -n "$next" ]
	then
		printf '%s\t%s\n' $started "$next" > $PASS || say err "could not write $PASS"
	fi
	fatal "set-arch-depends.pl exited $RESULT; the nightly run tries again"
fi

printf '%s\t%s\n' $started "$next" > $PASS || fatal "could not write $PASS"

if [ -n "$next" ]
then
	touch ${RECHECKARCHDEPENDSFLAG} ${JOBWAITINGFLAG} || fatal "could not raise ${RECHECKARCHDEPENDSFLAG} and ${JOBWAITINGFLAG}"
	say notice "stopped before $next, to carry on once any commits are loaded"
else
	say notice 'finished the pass: every port has been compared'
fi

exit 0
