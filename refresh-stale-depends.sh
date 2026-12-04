#!/bin/sh

# Refresh some of the ports whose dependencies compare-index.sh found stale.
#
# A change to DEFAULT_VERSIONS moves the dependencies of thousands of ports
# without a commit to any of them, so FreshPorts keeps showing the old ones
# (FreshPorts/freshports#47, #596).  Refreshing them all at once would hold up
# commit processing, so each run takes at most REFRESH_STALE_DEPENDS_MAX.
#
# job-waiting.pl runs this, with no arguments, when REFRESHSTALEDEPENDSFLAG
# exists.  compare-index-daily.sh raises that flag.
#
# Some ports are listed however often they are refreshed, because the refresh
# and make index disagree about them.  Without a memory of what has been tried
# those would fill the batch every night.  So REFRESH_STALE_DEPENDS_HISTORY
# holds a line for each port tried: when, the port, and the dependencies which
# were stale, tab separated.  A port is tried again when that set of stale
# dependencies changes, or after REFRESH_STALE_DEPENDS_RETRY_DAYS, which also
# gives another chance to a port whose refresh failed.
#
# config.sh is sourced by absolute path because job-waiting.pl runs this with
# whatever working directory it happens to have.

. /usr/local/etc/freshports/config.sh

#
# The flag goes first.  job-waiting.pl loops until every flag is gone and
# complains after five passes, so a script which leaves its own flag behind
# looks like a job which is stuck.
#
rm -f ${REFRESHSTALEDEPENDSFLAG}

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

# Anything but a number would reach awk as 0 or as nonsense.  0 is allowed, and
# means refresh nothing.
for variable in REFRESH_STALE_DEPENDS_MAX REFRESH_STALE_DEPENDS_RETRY_DAYS
do
	eval value=\$$variable

	case "$value" in
	''|*[!0-9]*)	fatal "$variable '$value' is not a number" ;;
	esac
done

DETAIL="${SPOOLINGDIR}/stale-depends-detail.txt"
HISTORY="${SPOOLINGDIR}/stale-depends-history.txt"

if [ ! -s $DETAIL ]
then
	say notice "found nothing to do in $DETAIL"
	exit 0
fi

batch=$(mktemp  ${SPOOLINGDIR}/refresh-stale-depends-batch.XXXXXX)  || exit 1
list=$(mktemp   ${SPOOLINGDIR}/refresh-stale-depends-list.XXXXXX)   || exit 1
output=$(mktemp ${SPOOLINGDIR}/refresh-stale-depends-output.XXXXXX) || exit 1
new=$(mktemp    ${SPOOLINGDIR}/refresh-stale-depends-new.XXXXXX)    || exit 1

trap "rm -f $batch $list $output $new" EXIT

# ^C or a kill: leave, and fail.  Removing the files is the EXIT trap's job.
trap 'exit 1' HUP INT TERM

touch $HISTORY || fatal "could not write $HISTORY"

now=$(/bin/date +%s)
oldest=$(( now - REFRESH_STALE_DEPENDS_RETRY_DAYS * 86400 ))

#
# The ports not tried recently.  file, not NR == FNR: that would take the
# detail file for the history when the history is empty.
#
awk -F '\t' -v oldest=$oldest -v max=$REFRESH_STALE_DEPENDS_MAX '
	file == 1 { if ($1 + 0 >= oldest) tried[$2 FS $3] = 1; next }
	($1 FS $2) in tried { next }
	n < max + 0 { n++; print }
' file=1 $HISTORY file=2 $DETAIL > $batch || fatal 'could not choose the ports to refresh'

if [ ! -s $batch ]
then
	say notice "nothing to refresh: every port in $DETAIL was tried in the last $REFRESH_STALE_DEPENDS_RETRY_DAYS days, or the limit is 0"
	exit 0
fi

cut -f 1 $batch > $list || fatal 'could not write the list of ports'

total=$(wc -l < $DETAIL | tr -d ' ')
count=$(wc -l < $list   | tr -d ' ')
say notice "refreshing $count of the $total ports in $DETAIL"

${SCRIPTDIR}/refresh-listed-ports.pl --depends $list > $output 2>&1
RESULT=$?

# job-waiting.pl sends this to its log
cat $output

#
# Record the ports refresh-listed-ports.pl got as far as starting on, rather
# than the whole batch: if it stopped early, the rest get their turn tomorrow,
# and the one it stopped on does not stop tomorrow's run too.  Old entries are
# dropped here as well, so the history does not grow without limit.
#
awk -F '\t' -v now=$now -v oldest=$oldest -v marker="${SCRIPTDIR}/refresh-listed-ports.pl working on '" '
	file == 1 { if (index($0, marker) == 1) {
	                rest = substr($0, length(marker) + 1)
	                sub(/\047.*/, "", rest)
	                started[rest] = 1
	            }
	            next }
	file == 2 { if ($1 + 0 >= oldest) print; next }
	$1 in started { print now FS $1 FS $2 }
' file=1 $output file=2 $HISTORY file=3 $batch > $new || fatal "could not update $HISTORY"

# cat, not mv: mv would give the history the 0600 of mktemp
cat $new > $HISTORY || fatal "could not write $HISTORY"

say notice "has completed, refresh-listed-ports.pl exited $RESULT"

exit $RESULT
