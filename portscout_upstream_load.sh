#!/bin/sh
#
# Copyright (c) 2026-2027 Dan Langille
#
# Load what portscout_upstream.sh fetched into port_upstream, with
# portscout_upstream.pl, for the port page (#626).
#
# job-waiting.pl runs this, with no arguments, when PORTSCOUTUPSTREAMFLAG
# exists.  portscout_upstream.sh raises that flag each day.  It is one of
# job-waiting.pl's idle jobs: run only when no commit is waiting to be loaded,
# and told to stop, between batches, as soon as one arrives (the --yield-to
# below).  When it stops early it raises its own flag again, and
# JOBWAITINGFLAG, so freshports.sh runs it again after loading whatever
# commits came in.
#
# Nothing has to remember where it stopped.  portscout_upstream.pl starts by
# comparing the file with port_upstream, so what was done is not done again.
#
# config.sh is sourced by absolute path because job-waiting.pl runs this with
# whatever working directory it happens to have.

. /usr/local/etc/freshports/config.sh

# The flag goes first, so one raised while this runs is not removed unread.
rm -f ${PORTSCOUTUPSTREAMFLAG}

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

CURRENT="${SPOOLINGDIR}/portscout.json"
NEW="${SPOOLINGDIR}/.portscout.json.new"

# The queue of commits waiting to be loaded, which this gives way to.
INCOMING="${INGRESS_MSGDIR}/incoming"

if [ -s "$NEW" ]
then
	FILE="$NEW"
elif [ -s "$CURRENT" ]
then
	FILE="$CURRENT"
else
	fatal 'no copy of the portscout data to load'
fi

output=$(mktemp ${SPOOLINGDIR}/portscout-upstream-output.XXXXXX) || exit 1

trap "rm -f $output" EXIT

# ^C or a kill: leave, and fail.  Removing the file is the EXIT trap's job.
trap 'exit 1' HUP INT TERM

/usr/local/bin/perl ${SCRIPTDIR}/portscout_upstream.pl --filename="$FILE" --yield-to=$INCOMING > $output 2>&1
RESULT=$?

# job-waiting.pl sends this to its log
cat $output

#
# The flag is not raised again after a failure: the next run would fail too, a
# few seconds from now.  Tomorrow's run tries again, with the last copy which
# loaded if there is no newer one.
#
if [ $RESULT -ne 0 ]
then
	if [ "$FILE" = "$NEW" ]
	then
		rm -f "$NEW"
	fi
	fatal "portscout_upstream.pl exited $RESULT; any batches already saved are kept, and tomorrow's run tries again"
fi

if grep -q '^portscout_upstream\.pl yielding: ' $output
then
	# $NEW stays where it is: it may not have been checked yet
	touch ${PORTSCOUTUPSTREAMFLAG} ${JOBWAITINGFLAG} || fatal "could not raise ${PORTSCOUTUPSTREAMFLAG} and ${JOBWAITINGFLAG}: the rest waits for tomorrow's run"
	say notice 'gave way; the rest is done once any commits are loaded'
	exit 0
fi

if [ "$FILE" = "$NEW" ]
then
	mv -f "$NEW" "$CURRENT" || fatal "could not move $NEW to $CURRENT"
fi

#
# Tell watchgoose the load finished.  On success only, as in
# compare-index-daily.sh.  Commits wait while this runs, so it gives up sooner
# than that does: 3 tries, 10 seconds each.  A failed ping is logged but does
# not fail the run.
#
if [ "${WATCHGOOSE_PORTSCOUT_UPSTREAM}x" != 'x' ]
then
	ping_ok=no
	for attempt in 1 2 3
	do
		if $FETCH -T 10 -o /dev/null -q "$WATCHGOOSE_PORTSCOUT_UPSTREAM"
		then
			ping_ok=yes
			break
		fi
	done
	[ $ping_ok = yes ] || say warning 'watchgoose ping failed'
fi

say notice 'has completed'

exit 0
