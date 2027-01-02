#!/bin/sh
#
# Copyright (c) 2026 Dan Langille
#
# Fetch portscout's list of ports and the newer versions it has found
# upstream, for the port page (#626), and schedule loading it.
#
# This only fetches.  The load is portscout_upstream_load.sh, which
# job-waiting.pl runs when this raises PORTSCOUTUPSTREAMFLAG.  It writes to
# the database and clears caches, so it must not overlap commit processing:
# run straight from periodic, it deadlocked with a commit on 2026-12-31, and
# that commit's ports were not refreshed.  The fetch stays here because it can
# take many tries, and commits would have to wait for it.
#
# Run daily, as freshports, from /usr/local/etc/cron.d/freshports-portscout:
#
#   CRON_TZ=UTC
#   17 3 * * * freshports /usr/local/libexec/freshports/portscout_upstream.sh
#
# Not from periodic, which runs its scripts one at a time: those after this
# one would have to wait for the fetch.  By hand:
#
#   cd /usr/local/libexec/freshports && ./portscout_upstream.sh
#
# The URL is PORTSCOUT_URL in config.sh, not here.  Empty means do nothing,
# which keeps this quiet on a host where it has not been set up.
#
# The last copy which loaded is kept as ${SPOOLINGDIR}/portscout.json.
# fetch -i asks for the file only if it has changed since that copy was
# made; fetch gives the copy the server's Last-Modified time, which is what
# -i sends back.  A new copy, once it is complete, is left beside it as
# .portscout.json.new.  portscout_upstream_load.sh moves that into place once
# it has been accepted.
#
# The load is scheduled even when nothing new was fetched: our own versions
# change between runs, and a port updated since yesterday has to drop out.
#

. /usr/local/etc/freshports/config.sh

if [ $OFFLINE = 1 ]
then
	exit 0
fi

LOGGERTAG="portscout_upstream.sh"

if [ "${PORTSCOUT_URL}x" = 'x' ]
then
	${LOGGER} -t ${LOGGERTAG} "PORTSCOUT_URL is not set in config.sh: nothing to do"
	exit 0
fi

CURRENT="${SPOOLINGDIR}/portscout.json"
NEW="${SPOOLINGDIR}/.portscout.json.new"

# Fetched to here, so that NEW is only ever a whole file.
PARTIAL="${SPOOLINGDIR}/.portscout.json.partial"

#
# The server often closes the connection part way through: in November
# 2026, after about 200 KB of 9 MB, most of the time.  fetch says the file
# "appears to be truncated", exits non-zero, and leaves what it got.  -r
# carries on from there, so keep asking until it has the lot, up to
# PORTSCOUT_FETCH_TRIES times in all; 26 tries were needed in testing.
#
# fetch checks what it got against Content-Length, so a zero exit means
# the whole file.  Should the file change between tries, the pieces will
# not make valid JSON and portscout_upstream.pl will refuse it.
#
PORTSCOUT_FETCH_TRIES=${PORTSCOUT_FETCH_TRIES:-60}

rm -f "$PARTIAL"

if [ -s "$CURRENT" ]
then
	$FETCH -q -i "$CURRENT" -o "$PARTIAL" "$PORTSCOUT_URL" 2>/dev/null
else
	$FETCH -q -o "$PARTIAL" "$PORTSCOUT_URL" 2>/dev/null
fi
FETCHED=$?
TRIES=1

while [ $FETCHED -ne 0 -a -s "$PARTIAL" -a $TRIES -lt $PORTSCOUT_FETCH_TRIES ]
do
	$FETCH -q -r -o "$PARTIAL" "$PORTSCOUT_URL" 2>/dev/null
	FETCHED=$?
	TRIES=$((TRIES + 1))
done

#
# What is left of a transfer which never finished is not a copy anyone
# should load.
#
if [ $FETCHED -ne 0 ]
then
	${LOGGER} -t ${LOGGERTAG} "fetch failed with $FETCHED after $TRIES tries; using the copy from the last run, if any"
	rm -f "$PARTIAL"
elif [ -s "$PARTIAL" ]
then
	${LOGGER} -t ${LOGGERTAG} "fetched in $TRIES tries"
fi

if [ -s "$PARTIAL" ]
then
	mv -f "$PARTIAL" "$NEW" || exit 1
elif [ -s "$NEW" ]
then
	${LOGGER} -t ${LOGGERTAG} "no new copy; the one fetched earlier has yet to be loaded"
elif [ -s "$CURRENT" ]
then
	${LOGGER} -t ${LOGGERTAG} "no new copy; loading the one from the last run"
else
	${LOGGER} -t ${LOGGERTAG} "FATAL no copy of the portscout data to load"
	exit 1
fi

rm -f "$PARTIAL"

#
# The job's own flag first, so job-waiting.pl finds it when JOBWAITINGFLAG
# wakes it.
#
if ! touch ${PORTSCOUTUPSTREAMFLAG} ${JOBWAITINGFLAG}
then
	${LOGGER} -t ${LOGGERTAG} "FATAL could not raise ${PORTSCOUTUPSTREAMFLAG} and ${JOBWAITINGFLAG}"
	exit 1
fi

#
# After a failed fetch the last copy is still loaded, but say so in the exit
# status.  cron ignores that; the message logged above is what gets noticed.
#
if [ $FETCHED -ne 0 ]
then
	exit 1
fi

exit 0
