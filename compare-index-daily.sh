#!/bin/sh

# Compare the ports INDEX with the database, once a day.  Mail only when
# there is something to look at: see the end of this script.
#
# The INDEX is built at the commit FreshPorts has finished processing, so the
# two sides describe the same tree.  Without that the comparison reports ports
# which moved between the two moments, which is not drift.
#
# Runs as the freshports user, named in the entry, so this goes in a crontab
# which has a user field -- /etc/crontab or a file under cron.d -- rather
# than in a user's own.  02:04 UTC:
#
#   CRON_TZ=UTC
#   4 2 * * * freshports /usr/local/libexec/freshports/compare-index-daily.sh
#
# CRON_TZ because 02:04 was asked for in UTC; without it cron uses the
# machine's own time.
#
# Nothing here needs arguments.  compare-index.sh does the work; this finds
# the commit, hands it over, and mails what comes back if it needs reading.

. /usr/local/etc/freshports/config.sh

if [ $OFFLINE = 1 ]
then
	exit 0
fi

logger -p local3.notice -t FreshPorts $0 has started.

TO_EMAIL="${ADMINEMAIL}"
SUBJECT="FreshPorts -- compare-index"

SPOOL_FILE=$(mktemp ${SPOOLINGDIR}/compare-index-daily.XXXXXX) || exit 1

#
# When this run started.  compare-index.sh exits 0 without writing anything
# when the INDEX has not changed since its last run, leaving refresh.txt
# from that run behind.  A refresh.txt no newer than this is that old list.
# The run which wrote it has already dealt with it, by scheduling it or by
# refusing it as too long, so it is left alone.
#
STARTED=$(mktemp ${SPOOLINGDIR}/compare-index-daily-started.XXXXXX) || exit 1

# the ports to name in the mail, from one list at a time: see the end
REPORT=$(mktemp ${SPOOLINGDIR}/compare-index-daily-report.XXXXXX) || exit 1

trap "rm -f $SPOOL_FILE $STARTED $REPORT" EXIT

# ^C or a kill: leave, and fail.  Removing the files is the EXIT trap's job.
# A trap which only removed them would let sh carry on to the next command
# with the files gone, and exit 0 at the end.
trap 'exit 1' HUP INT TERM

#
# The last commit FreshPorts has processed on main.  git-delta.sh records it
# in LATEST_COMMITS_FILE, but only once git-to-freshports-xml.py has returned
# 0 for the batch, so it is the ingress saying how far it has got, which is
# exactly the commit the INDEX should be built at.  That is asked rather than
# the database: it is on main by construction, it cannot name a src or doc
# commit, and it does not move part way through a batch.
#
# origin and main are spelled out here because git-delta.sh spells them out
# too, in REMOTE and NAME_OF_HEAD.
#
# This used to be the freshports/origin/main tag in the ports repo; see
# https://github.com/FreshPorts/freshports/issues/522
#
. ${SCRIPTDIR}/latest-commits.sh || exit 1

COMMIT=$(latest_commit_get ports origin/main)

if [ "${COMMIT}x" = 'x' ]
then
	logger -p local3.error -t FreshPorts $0 found no ports origin/main in $LATEST_COMMITS_FILE
	echo "$0: no ports origin/main in $LATEST_COMMITS_FILE -- has git-delta.sh ever completed a batch?" |
		mail -s "$SUBJECT -- no commit found" "$TO_EMAIL"
	exit 1
fi

logger -p local3.notice -t FreshPorts $0 comparing at $COMMIT

#
# compare-index.sh reads config.sh from the current directory, so it has to
# be run from where it lives.
#
cd ${SCRIPTDIR} || exit 1

./compare-index.sh -b -c $COMMIT > ${SPOOL_FILE} 2>&1
RESULT=$?

if [ $RESULT = 0 ]
then
	SUBJECT="$SUBJECT -- $COMMIT"

	#
	# Hand the work to job-waiting.pl, which runs refresh-from-index.sh.
	# The flag only goes up when there is something in the list: raising it
	# for an empty one would start a job with nothing to do, and the usual
	# night has nothing to do.
	#
	# Scheduled rather than run here: a refresh writes to the database and
	# clears caches, which belongs in the queue with everything else of that
	# kind, not in a cron job holding the INDEX build open behind it.
	#
	# fp-daemon starts job-waiting.pl only when JOBWAITINGFLAG exists, so
	# that goes up too.  Without it the refresh waits for some unrelated
	# commit (UPDATING, MOVED, vuxml...) to raise it.
	#
	REFRESH_LIST="${SPOOLINGDIR}/refresh.txt"

	#
	# A list longer than this is more likely a fault than real drift -- an
	# INDEX built from the wrong tree, a database which has fallen behind --
	# and refreshing it all would be slow and hide the cause.  So stop and
	# say so, and leave it for someone to look at.  config.sh may set it;
	# 50 otherwise.
	#
	REFRESH_FROM_INDEX_MAX=${REFRESH_FROM_INDEX_MAX:-50}

	#
	# Not a number makes the -gt below an error, which reads as false and
	# would schedule any number of ports.  Treat it as a limit of nothing.
	#
	case "$REFRESH_FROM_INDEX_MAX" in
	*[!0-9]*)
		logger -p local3.error -t FreshPorts $0 REFRESH_FROM_INDEX_MAX "'$REFRESH_FROM_INDEX_MAX'" is not a number, using 0
		REFRESH_FROM_INDEX_MAX=0
		;;
	esac

	if [ -s $REFRESH_LIST -a ! $REFRESH_LIST -nt $STARTED ]
	then
		logger -p local3.notice -t FreshPorts $0 the INDEX is unchanged, so $REFRESH_LIST is from an earlier run: not scheduling it again
	elif [ -s $REFRESH_LIST ]
	then
		REFRESH_COUNT=$(wc -l < $REFRESH_LIST | tr -d ' ')

		if [ $REFRESH_COUNT -gt $REFRESH_FROM_INDEX_MAX ]
		then
			MESSAGE="FATAL: $REFRESH_LIST lists $REFRESH_COUNT ports, more than REFRESH_FROM_INDEX_MAX ($REFRESH_FROM_INDEX_MAX); not scheduling a refresh"
			logger -p local3.crit -t FreshPorts $0 $MESSAGE
			echo "$0: $MESSAGE" >> ${SPOOL_FILE}
			SUBJECT="$SUBJECT -- TOO MANY REFRESHES ($REFRESH_COUNT)"
			RESULT=1
		else
			logger -p local3.notice -t FreshPorts $0 scheduling a refresh of $REFRESH_COUNT ports
			#
			# The job's own flag first, so job-waiting.pl finds it when
			# JOBWAITINGFLAG wakes it.
			#
			touch ${REFRESHFROMINDEXFLAG}
			touch ${JOBWAITINGFLAG}

			#
			# Keep every port refresh.txt has ever named, once each.
			# refresh.txt is rewritten on every run, so without this there is
			# no telling which ports keep drifting.
			#
			# Here rather than in compare-index.sh so only the scheduled runs
			# count, not a test run writing its lists somewhere else with -o.
			# And only a list which is being scheduled: one refused above as
			# too long is more likely a fault than drift, and would bury the
			# ports which really do keep drifting.
			#
			# sort may write its output over one of its inputs, so the
			# history is merged in place.  -u keeps each port once however
			# often it is named.
			#
			# Doing that, sort writes a temporary file and renames it over the
			# history, so the history ends up 0600 like the temporary file
			# whatever it was before.  chmod puts it back to match
			# refresh.txt, so it can be read by someone other than freshports.
			#
			REFRESH_HISTORY="${SPOOLINGDIR}/refresh-history.txt"

			touch $REFRESH_HISTORY
			if sort -u -o $REFRESH_HISTORY $REFRESH_HISTORY $REFRESH_LIST
			then
				chmod 644 $REFRESH_HISTORY
			else
				logger -p local3.error -t FreshPorts $0 could not add $REFRESH_LIST to $REFRESH_HISTORY
			fi
		fi
	fi

	#
	# Ports whose dependencies are stale.  refresh-stale-depends.sh works
	# through them a batch at a time, between commits, and remembers what it
	# has tried, so there is no limit on the length of the list, and it does
	# not matter that an unchanged INDEX leaves an earlier run's list behind:
	# that list may hold ports which have not had their turn.
	#
	# Not when refresh.txt was refused above: that suggests the INDEX or the
	# database is wrong, and this list came from the same two.
	#
	if [ $RESULT = 0 -a -s ${SPOOLINGDIR}/stale-depends-detail.txt ]
	then
		logger -p local3.notice -t FreshPorts $0 scheduling a refresh of ports with stale dependencies
		touch ${REFRESHSTALEDEPENDSFLAG}
		touch ${JOBWAITINGFLAG}
	fi

	#
	# Ports a recent commit to Mk/Uses/ may have changed: see
	# find-mk-uses-ports.sh.  refresh-stale-depends.sh refreshes them along
	# with the stale ones.  This list comes from the database alone, not the
	# INDEX, so it is not held back when refresh.txt was refused.  A failure
	# is logged there, and leaves the last list in place.
	#
	if ${SCRIPTDIR}/find-mk-uses-ports.sh && [ -s ${SPOOLINGDIR}/mk-uses-detail.txt ]
	then
		logger -p local3.notice -t FreshPorts $0 scheduling a refresh of ports changed by commits to Mk/Uses/
		touch ${REFRESHSTALEDEPENDSFLAG}
		touch ${JOBWAITINGFLAG}
	fi

	#
	# Ports committed before a port they depend on, so the dependency was not
	# saved: see find-missing-depends.sh.  Refreshed along with the others.
	# This list too comes from the database alone.
	#
	if ${SCRIPTDIR}/find-missing-depends.sh && [ -s ${SPOOLINGDIR}/missing-depends-detail.txt ]
	then
		logger -p local3.notice -t FreshPorts $0 scheduling a refresh of ports missing a dependency
		touch ${REFRESHSTALEDEPENDSFLAG}
		touch ${JOBWAITINGFLAG}
	fi

	#
	# Ask for the dependencies which differ from amd64 on another architecture
	# to be checked, for every port.  Refreshing a port checks that port too, but
	# the refreshes above are only of some ports: those whose amd64 INDEX entry
	# is wrong, those using a changed Mk/Uses/ file, and those missing a
	# dependency.  Another change in Mk/ which affects only aarch64 is not
	# noticed by any of them.
	#
	# This only raises a flag.  It is raised every night because
	# recheck-arch-depends.sh decides whether a pass is due (every
	# RECHECK_ARCH_DEPENDS_DAYS), or has ports left from one which stopped.
	#
	touch ${RECHECKARCHDEPENDSFLAG} ${JOBWAITINGFLAG}

	if [ $RESULT = 0 ]
	then
		#
		# Tell watchgoose the run finished.  On success only: a ping after a
		# failed run would report the check as healthy when it is not, which is
		# worse than no monitoring at all.
		#
		# The URL carries a token, so it lives in config.sh rather than here.
		# Empty means do not ping, which keeps this quiet on a host which is not
		# being watched.
		#
		if [ "${WATCHGOOSE_COMPARE_INDEX}x" != 'x' ]
		then
			#
			# At most 3 tries, 30 seconds each, 10 seconds apart.  fetch --retry
			# has no limit, so with watchgoose unreachable it would retry forever,
			# and the mail below would never be sent.  A failed ping is logged
			# but does not fail the run.
			#
			ping_ok=no
			for attempt in 1 2 3
			do
				if $FETCH -T 30 -o /dev/null -q "$WATCHGOOSE_COMPARE_INDEX"
				then
					ping_ok=yes
					break
				fi
				[ $attempt -lt 3 ] && sleep 10
			done
			[ $ping_ok = yes ] || \
				logger -p local3.warning -t FreshPorts $0 watchgoose ping failed
		fi
	fi
else
	SUBJECT="$SUBJECT -- FAILED at $COMMIT"
fi

#
# Mail only when there is something for a person to do.  A run that went well
# used to send mail too, which came to one per host per day, all alike, and
# those got skimmed past.  A mail which arrives only when it matters gets
# read.
#
# Worth a mail:
#
#   - the run failed, or refused a refresh list as too long (RESULT is not 0)
#   - not-in-index.txt or not-in-freshports.txt has something in it.  Those
#     two mean the database and the ports tree disagree about which ports
#     exist, and nothing fixes that automatically.  Except for a port added
#     or deleted since the INDEX's commit: see changed_since_index below.
#
# Not worth a mail:
#
#   - refresh.txt.  Those ports were handed to refresh-from-index.sh above.
#   - stale-depends.txt.  refresh-stale-depends.sh works through it.
#   - index-behind.txt.  The INDEX lags the ports tree, and the next INDEX
#     catches up.  Nothing to do.
#
# A list counts only if this run wrote it (newer than STARTED).  When the
# INDEX is unchanged, the lists are left over from an earlier run, and that
# run sent its own mail.
#
# Still noticed without a mail: a run that never happens, or that dies
# before getting here, does not ping watchgoose, and watchgoose complains.
# On a host with no WATCHGOOSE_COMPARE_INDEX nothing would notice that,
# which was just as true when every run sent mail but nobody read it.
#
MAIL=0

#
# changed_since_index bucket origin
#
# e.g. changed_since_index not-in-index www/wabt1041
#
# Returns 0 if the port is in that list only because of a commit newer than
# $COMMIT, the one the INDEX was built at.
#
# Building the INDEX can take an hour, and commits are still being processed
# meanwhile.  By the time of the comparison the database has them and the
# INDEX does not, with nothing wrong:
#
#   - a port added in that time is in not-in-index.txt.  On 2026-12-18 that
#     was www/wabt1041: committed at 03:08, with the INDEX built at a commit
#     from 01:39.
#   - a port deleted in that time is in not-in-freshports.txt.
#
# The next INDEX catches up with both.
#
# The test: an added port is not in the tree at $COMMIT, but is in
# origin/main.  A deleted one is the other way round.  Anything else is worth
# a mail: a port FreshPorts should have deleted is in neither tree, and one
# FreshPorts should have is in both.
#
# origin/main, not the last commit processed: git-delta.sh fetches before it
# processes anything, so origin/main has every commit the database has.
#
# If git cannot answer (no repo, $COMMIT not in it), this returns 1 and the
# port stays in the mail.  Both commits are checked first, because asking
# about a port in a commit which is not there looks just like the port not
# being in it.
#
# The repo belongs to the ingress user and this runs as freshports.  Git
# refuses to read another user's repo unless safe.directory names it.
#
PORTS_REPO="${INGRESS_PORTS_DIR_BASE}/$(convert_repo_label_to_directory ports)"

ports_git() {
	${GIT} -c safe.directory="$PORTS_REPO" -C "$PORTS_REPO" "$@" 2>/dev/null
}

changed_since_index() {
	local without with

	case $1 in
	not-in-index)		without=$COMMIT;     with=origin/main ;;
	not-in-freshports)	without=origin/main; with=$COMMIT     ;;
	*)			return 1 ;;
	esac

	ports_git cat-file -e "${without}^{commit}"     || return 1
	ports_git cat-file -e "${with}^{commit}"        || return 1
	ports_git cat-file -e "${without}:$2/Makefile"  && return 1
	ports_git cat-file -e "${with}:$2/Makefile"
}

if [ $RESULT != 0 ]
then
	MAIL=1
fi

for bucket in not-in-index not-in-freshports
do
	LIST="${SPOOLINGDIR}/${bucket}.txt"

	# nothing in it, or left over from an earlier run
	if [ ! -s $LIST -o ! $LIST -nt $STARTED ]
	then
		continue
	fi

	#
	# The list itself is left as compare-index.sh wrote it.  Only the mail
	# goes without the ports which changed since the INDEX's commit.
	#
	CHANGED=0
	: > $REPORT
	while read -r origin
	do
		if changed_since_index $bucket "$origin"
		then
			CHANGED=$((CHANGED + 1))
		else
			echo "$origin" >> $REPORT
		fi
	done < $LIST

	if [ -s $REPORT ]
	then
		MAIL=1
		COUNT=$(wc -l < $REPORT | tr -d ' ')
		SUBJECT="$SUBJECT -- $COUNT $bucket"

		#
		# The ports themselves, so the mail can be acted on without
		# logging in.  Capped: a list this long is more likely a fault
		# (the wrong tree, a database behind) than that many ports, and the
		# count above already says so.
		#
		echo ""                      >> ${SPOOL_FILE}
		echo "${bucket}.txt:"        >> ${SPOOL_FILE}
		head -n 50 $REPORT           >> ${SPOOL_FILE}
		if [ $COUNT -gt 50 ]
		then
			echo "... and $((COUNT - 50)) more in $LIST" >> ${SPOOL_FILE}
		fi
		# so the count here and the one compare-index.sh printed add up
		if [ $CHANGED -gt 0 ]
		then
			echo "($CHANGED more in $LIST, added or deleted since $COMMIT, so not a problem)" >> ${SPOOL_FILE}
		fi
	fi
done

if [ $MAIL = 1 ]
then
	#
	# make index names every category as it goes, sixty-odd lines of
	# '--- describe.foo ---' around the five lines anyone reads.  They are
	# left in the spool file and taken out of the mail.  The markers are
	# removed, not whole lines, because the first and last are run together
	# with the text either side of them.
	#
	sed -e 's/--- describe\.[^ ]* ---//g' -e '/^[[:space:]]*$/d' ${SPOOL_FILE} |
		mail -s "$SUBJECT" "$TO_EMAIL"
else
	logger -p local3.notice -t FreshPorts $0 nothing to report, no mail sent
fi

logger -p local3.notice -t FreshPorts $0 has completed.

exit $RESULT
