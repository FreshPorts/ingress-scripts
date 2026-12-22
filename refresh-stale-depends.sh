#!/bin/sh

# Refresh some of the ports whose dependencies compare-index.sh found stale.
#
# A change to DEFAULT_VERSIONS moves the dependencies of thousands of ports
# without a commit to any of them, so FreshPorts keeps showing the old ones
# (FreshPorts/freshports#47, #596).  Refreshing them all at once would hold up
# commit processing, so each run takes at most REFRESH_STALE_DEPENDS_MAX.
#
# job-waiting.pl runs this, with no arguments, when REFRESHSTALEDEPENDSFLAG
# exists.  compare-index-daily.sh raises that flag each night.
#
# It is one of job-waiting.pl's idle jobs: run only when no commit is waiting
# to be loaded, and told to stop, between ports, as soon as one arrives (the
# --yield-to below).  When ports are left at the end of a run, it raises its
# own flag again, and JOBWAITINGFLAG, so freshports.sh runs it again on its
# next pass, after loading whatever commits came in.  A backlog of thousands
# is worked off in the gaps between commits, a batch at a time.
# REFRESH_STALE_DEPENDS_UNTIL_DONE=0 stops after one batch, as it did when this
# ran once a night.
#
# docs/stale-depends.md has diagrams of the whole flow.
#
# It also refreshes the ports find-mk-uses-ports.sh lists in
# mk-uses-detail.txt: those a recent commit to Mk/Uses/ may have changed
# (FreshPorts/freshports#131).  That list has the same shape as
# stale-depends-detail.txt, so the two are read as one, and everything below
# applies to both.  Where a port is in both, its reasons are joined.
#
# find-missing-depends.sh writes another such list each night,
# missing-depends-detail.txt: the ports which were committed before a port
# they depend on, so that dependency was not saved.  It is read in the same
# way.
#
# One more list, pkg-message-detail.txt, is written only when asked for:
# refresh-generated-pkg-messages.sh lists there every port whose pkg-message
# is generated, so the refresh stores it (ingress-scripts#6).  It too is read
# with the others.  Unlike them it is not written again each night, so once
# every port in it has been tried, this removes it; otherwise its ports would
# come back when the history forgets them, REFRESH_STALE_DEPENDS_RETRY_DAYS
# later.
#
# Some ports are listed however often they are refreshed, because the refresh
# and make index disagree about them.  Without a memory of what has been tried
# those would fill the batch every night.  So REFRESH_STALE_DEPENDS_HISTORY
# holds a line for each port tried: when, the port, and its reasons (the
# dependencies which were stale or missing, and the Mk/Uses commits), tab
# separated.
# A port is tried again when it has a reason the history does not have for
# it, or after REFRESH_STALE_DEPENDS_RETRY_DAYS, which also gives another
# chance to a port whose refresh failed.
#
# Unless every refresh is failing, because the freshports jail is stopped,
# say: then the failures say nothing about the ports, and the ones which
# failed are not recorded.  See known_good below.
#
# Each reason is looked up on its own, not the reasons as one string.  A
# port's reasons can shrink without anything new happening: a Mk/Uses
# commit drops out of find-mk-uses-ports.sh's REFRESH_MK_USES_DAYS, or one
# of several stale dependencies clears.  Compared as one string, the shorter
# list would look new, and the port would be refreshed again for nothing.
# The reasons can come from more than one history line: a port refreshed
# for one Mk/Uses commit on Monday and for another on Tuesday has been tried
# for both.
#
# config.sh is sourced by absolute path because job-waiting.pl runs this with
# whatever working directory it happens to have.

. /usr/local/etc/freshports/config.sh

#
# The flag goes first, so one raised while this runs -- by
# compare-index-daily.sh, or by this script at the end, to carry on -- is
# not removed unread.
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
for variable in REFRESH_STALE_DEPENDS_MAX REFRESH_STALE_DEPENDS_RETRY_DAYS REFRESH_STALE_DEPENDS_UNTIL_DONE
do
	eval value=\$$variable

	case "$value" in
	''|*[!0-9]*)	fatal "$variable '$value' is not a number" ;;
	esac
done

DETAIL="${SPOOLINGDIR}/stale-depends-detail.txt"
MKUSES="${SPOOLINGDIR}/mk-uses-detail.txt"
MISSING="${SPOOLINGDIR}/missing-depends-detail.txt"
PKGMESSAGE="${SPOOLINGDIR}/pkg-message-detail.txt"
HISTORY="${SPOOLINGDIR}/stale-depends-history.txt"

# The queue of commits waiting to be loaded, which this gives way to.
INCOMING="${INGRESS_MSGDIR}/incoming"

# Any list may be missing: a host which has never run one of the scripts
# which write them.  This is run again after pkg-message-detail.txt is
# removed, below, so what is logged names only the lists still in use.
find_lists() {
	lists=''
	for file in $DETAIL $MKUSES $MISSING $PKGMESSAGE
	do
		if [ -s $file ]
		then
			lists="$lists $file"
		fi
	done
}

find_lists

if [ -z "$lists" ]
then
	say notice "found nothing to do in $DETAIL, $MKUSES, $MISSING or $PKGMESSAGE"
	exit 0
fi

wanted=$(mktemp ${SPOOLINGDIR}/refresh-stale-depends-wanted.XXXXXX) || exit 1
eligible=$(mktemp ${SPOOLINGDIR}/refresh-stale-depends-eligible.XXXXXX) || exit 1
batch=$(mktemp  ${SPOOLINGDIR}/refresh-stale-depends-batch.XXXXXX)  || exit 1
list=$(mktemp   ${SPOOLINGDIR}/refresh-stale-depends-list.XXXXXX)   || exit 1
output=$(mktemp ${SPOOLINGDIR}/refresh-stale-depends-output.XXXXXX) || exit 1
new=$(mktemp    ${SPOOLINGDIR}/refresh-stale-depends-new.XXXXXX)    || exit 1
probe=$(mktemp  ${SPOOLINGDIR}/refresh-stale-depends-probe.XXXXXX)  || exit 1
commits=$(mktemp ${SPOOLINGDIR}/refresh-stale-depends-commits.XXXXXX) || exit 1

trap "rm -f $wanted $eligible $batch $list $output $new $probe $commits" EXIT

# ^C or a kill: leave, and fail.  Removing the files is the EXIT trap's job.
trap 'exit 1' HUP INT TERM

touch $HISTORY || fatal "could not write $HISTORY"

now=$(/bin/date +%s)
oldest=$(( now - REFRESH_STALE_DEPENDS_RETRY_DAYS * 86400 ))

#
# The lists as one, a line per port, in the order the ports first
# appear: stale dependencies first.  A port in several gets one line, with the
# reasons from each, so it is refreshed once, and remembered with them all.
#
merge_lists() {
	awk -F '\t' '
		!($1 in why) { order[++n] = $1; why[$1] = $2; next }
		             { why[$1] = why[$1] " " $2 }
		END          { for (i = 1; i <= n; i++) print order[i] FS why[order[i]] }
	' $lists > $wanted || fatal 'could not read the lists of ports'
}

merge_lists

#
# The ports not tried recently, all of them, so the number left after this
# batch is known.  file, not NR == FNR: that would take the detail file for
# the history when the history is empty.
#
# A port has been tried when the history, within the retry window, has
# every one of its reasons for it (see the top of this script).  A port with
# no reasons, which no list should produce, counts as tried when the
# history has the port at all.  system_status.sh counts the same way, and
# its awk must stay the same as this one.
#
awk -F '\t' -v oldest=$oldest '
	function tried_all(port, reasons,    n, r, i) {
		n = split(reasons, r, " ")
		if (n == 0)
			return port in tried_port
		for (i = 1; i <= n; i++)
			if (!((port FS r[i]) in tried))
				return 0
		return 1
	}
	file == 1 { if ($1 + 0 >= oldest) {
	                tried_port[$2] = 1
	                n = split($3, r, " ")
	                for (i = 1; i <= n; i++)
	                    tried[$2 FS r[i]] = 1
	            }
	            next }
	tried_all($1, $2) { next }
	{ print }
' file=1 $HISTORY file=2 $wanted > $eligible || fatal 'could not choose the ports to refresh'

#
# pkg-message-detail.txt is done with once none of its ports is left to try.
# A port counts as left while it is eligible for any reason, which can keep
# the list a batch or a night longer than needed, never shorter.
#
if [ -s $PKGMESSAGE ] && ! awk -F '\t' '
	FNR == NR  { listed[$1] = 1; next }
	$1 in listed { found = 1; exit }
	END        { exit !found }
' $PKGMESSAGE $eligible
then
	rm -f $PKGMESSAGE && say notice "every port in $PKGMESSAGE has been tried; removed it"

	# Merge what is left again, so the total logged below no longer counts
	# the removed list's ports.  $eligible stays as it is: it has none of
	# that list's ports, or the list would not have been removed.  With no
	# list left, awk would read stdin, so empty $wanted instead.
	find_lists
	if [ -n "$lists" ]
	then
		merge_lists
	else
		: > $wanted
	fi
fi

# not head -n: it refuses -n 0, and 0 means refresh nothing
awk -v max=$REFRESH_STALE_DEPENDS_MAX 'NR <= max + 0' $eligible > $batch || fatal 'could not choose the ports to refresh'

if [ ! -s $batch ]
then
	say notice "nothing to refresh: every port in the lists was tried in the last $REFRESH_STALE_DEPENDS_RETRY_DAYS days, or the limit is 0"
	exit 0
fi

cut -f 1 $batch > $list || fatal 'could not write the list of ports'

#
# Put the ports tree on head first.  The refresh reads the Makefiles in the
# freshports jail's tree, and that tree is wherever commit processing left
# it: checked out at the last commit loaded.  That commit can be on a
# quarterly branch, and then every port in this batch would be given the
# quarterly branch's dependencies, on head, and not tried again for
# REFRESH_STALE_DEPENDS_RETRY_DAYS.
#
# This is the same script, and the same sudo entry, commit processing uses
# (FreshPorts::Utilities::gitCheckout).  It fetches, then checks out, which
# leaves a detached HEAD, just as processing does.  It runs between commits,
# never during one: job-waiting.pl runs this only when no commit is waiting,
# from the same freshports.sh loop which loads them.  The next commit loaded
# checks out its own hash, so leaving the tree on head does no harm.
#
# "Head" is not origin/main itself, but the newest commit there which is
# already in the database.  The fetch can bring in commits which are still to be
# loaded, and one of those may add a port.  A port in this batch which has just
# come to depend on it, through Mk/Uses say, would lose that dependency: the new
# port is not in the database yet.  Nothing would record that, and the port
# would count as tried.
#
# It is not simply the last commit loaded, either: that can be on a quarterly
# branch.  And no port in the database is newer than the commit chosen here,
# because this runs between commits, so none is taken back to an older version.
#
# git-checkout.sh sources config.sh from its working directory, hence the cd.
# Its output goes to job-waiting.pl's log, with the rest of this script's.
#
JAILPORTS="${FRESHPORTS_JAIL_BASE_DIR}${PORTSDIR}"

checkout() {
	say notice "checking $JAILPORTS out at $1"
	if ! (cd ${SCRIPTDIR} && $SUDO ${SCRIPTDIR}/git-checkout.sh $JAILPORTS $1)
	then
		fatal "could not check $JAILPORTS out at $1"
	fi
}

checkout origin/main

#
# The last 1000 commits on main, newest first, with their place in that order.
# message_id is the full hash of a git commit.  1000 is several days of
# commits: with none of them loaded, something is wrong with commit processing.
#
# The tree belongs to root; without safe.directory git refuses to read it.
# The connection settings are given to psql alone, not exported, so they do
# not reach refresh-listed-ports.pl, which has its own.
#
${GIT} -c safe.directory=${JAILPORTS} -C ${JAILPORTS} rev-list --first-parent -n 1000 HEAD > $commits || fatal "could not list the commits in $JAILPORTS"

values=$(awk '/^[0-9a-f]+$/ { printf "%s(%d, \047%s\047)", sep, NR, $1; sep = ", " }' $commits)
if [ -z "$values" ]
then
	fatal "found no commits in $JAILPORTS"
fi

loaded=$(PGDATABASE=$DB PGHOST=$HOST PGUSER=$DBUSER $PSQL --quiet --no-psqlrc --tuples-only --no-align -v ON_ERROR_STOP=1 "sslcertmode=disable" <<EOF
SELECT H.hash
  FROM (VALUES $values) AS H(place, hash)
  JOIN commit_log CL ON CL.message_id = H.hash
 ORDER BY H.place
 LIMIT 1;
EOF
) || fatal 'could not ask the database which commits are loaded'

if [ -z "$loaded" ]
then
	fatal "none of the last 1000 commits on origin/main is in the database"
fi

# the usual case: everything fetched is loaded, and the tree is already there
if [ "$loaded" != "$(head -n 1 $commits)" ]
then
	checkout $loaded
fi

total=$(wc -l     < $wanted   | tr -d ' ')
untried=$(wc -l   < $eligible | tr -d ' ')
count=$(wc -l     < $list     | tr -d ' ')
say notice "refreshing $count of the $total ports in$lists"

${SCRIPTDIR}/refresh-listed-ports.pl --depends --yield-to $INCOMING $list > $output 2>&1
RESULT=$?

# job-waiting.pl sends this to its log
cat $output

#
# Did ports fail because of the ports, or because nothing can be refreshed
# at the moment?
#
# refresh-listed-ports.pl exits 0 however many ports fail.  With the
# freshports jail stopped, or one of its scripts missing, every port fails.
# Recording those as tried, and raising the flag again for the next batch,
# would go through the whole backlog in minutes, refresh nothing, and leave
# every port alone for REFRESH_STALE_DEPENDS_RETRY_DAYS.
#
# So when any port failed, try one which should always work, the same way,
# with --dryrun so nothing is written.  If that works, the failures belong to
# the ports, and they are recorded as tried: otherwise a port whose Makefile
# is broken would take a place in every batch.  If it does not, fault=1, and
# below only the ports which were refreshed are recorded.
#
known_good='ports-mgmt/pkg'
fault=0

failed=$(sed -n 's/^refresh-listed-ports\.pl ends: .* \([0-9][0-9]*\) failed, .*/\1/p' $output)

if [ ${failed:-0} -gt 0 ]
then
	say notice "$failed ports failed; trying $known_good to see if any port can be refreshed"

	echo $known_good | ${SCRIPTDIR}/refresh-listed-ports.pl --depends --dryrun - > $probe 2>&1
	cat $probe

	# the exit status is 0 even when the port fails, so read the tally
	if ! grep -q '^refresh-listed-ports\.pl ends: 1 would be refreshed, ' $probe
	then
		fault=1
	fi
fi

#
# Record the ports refresh-listed-ports.pl got as far as starting on, rather
# than the whole batch: if it stopped early, the rest get their turn tomorrow,
# and the one it stopped on does not stop tomorrow's run too.  Old entries are
# dropped here as well, so the history does not grow without limit.
#
# With fault=1, only those it refreshed.  It prints a line for each, e.g.
#
#   refresh-listed-ports.pl devel/geany-plugin-vc: 2.0 -> 2.1
#
awk -F '\t' -v now=$now -v oldest=$oldest -v fault=$fault -v marker="${SCRIPTDIR}/refresh-listed-ports.pl working on '" '
	file == 1 && fault { if ($0 ~ /^refresh-listed-ports\.pl [^ :]+\/[^ :]+: .* -> /) {
	                rest = $0
	                sub(/^refresh-listed-ports\.pl /, "", rest)
	                sub(/:.*/, "", rest)
	                started[rest] = 1
	            }
	            next }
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

# Stop here, before the flag is raised again: the next batch would fail too.
# The nightly run tries again.
if [ $fault = 1 ]
then
	fatal "$failed ports failed, and so did $known_good, which should not: is the $FRESHPORTS_JAIL_NAME jail running?  The ports which failed are not recorded as tried; the nightly run tries them again"
fi

#
# Ports refresh-listed-ports.pl started on, and whether it stopped to let
# commits through.  The same markers as above.
#
started=$(grep -c -F "${SCRIPTDIR}/refresh-listed-ports.pl working on '" $output)
left=$(( untried - started ))

if grep -q -F "${SCRIPTDIR}/refresh-listed-ports.pl yielding:" $output
then
	yielded=1
else
	yielded=0
fi

#
# Carry on later with the rest: raise the flag again, and JOBWAITINGFLAG so
# freshports.sh runs job-waiting.pl again.  It does, on its next pass, after
# loading any commits which are waiting, and job-waiting.pl runs this only
# when there are none.
#
# Not after a failure: refresh-listed-ports.pl exits non-zero when it cannot
# run at all -- the database is down, say -- and raising the flag again would
# try that every few seconds.  The nightly run tries again.  When it runs but
# no port can be refreshed, this script has already stopped, above.
#
# Not when no port was started and nothing asked it to stop: then nothing
# was done, and nothing would be done next time either, every few seconds.
#
if [ $REFRESH_STALE_DEPENDS_UNTIL_DONE = 1 -a $RESULT = 0 -a $left -gt 0 ] && [ $started -gt 0 -o $yielded = 1 ]
then
	touch ${REFRESHSTALEDEPENDSFLAG} ${JOBWAITINGFLAG} || say err "could not raise ${REFRESHSTALEDEPENDSFLAG} and ${JOBWAITINGFLAG}: the other $left ports wait for the nightly run"
	if [ $yielded = 1 ]
	then
		say notice "gave way to commits after $started ports; $left left, to do once the commits are loaded"
	else
		say notice "$started ports done; $left left, for the next batch"
	fi
fi

say notice "has completed, refresh-listed-ports.pl exited $RESULT"

exit $RESULT
