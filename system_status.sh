#!/bin/sh
#
# Copyright (c) 2001-2026 Dan Langille
#

#
# This script does not check for OFFLINE because it does not access the database
#

# for HTMLROOT, INGRESS_MSGDIR, MSGDIR, VUXMLMUTEX, SPOOLINGDIR, SCRIPTDIR,
# JOBWAITINGFLAG, CHECKGITFILE, and the REFRESH_STALE_DEPENDS_* settings
. /usr/local/etc/freshports/config.sh

# Temporary files go in HTMLROOT itself, not SPOOLINGDIR: they are separate
# ZFS filesystems, so a mv between them is a copy, and www could read a
# half-written file.  Within one filesystem, mv is an atomic rename.
SPOOL="${HTMLROOT}/.backend-status.html.$$.tmp"

# is commit processing enabled?
COMMITS=$(/usr/sbin/service ingress status)
PROCESSING=$(/usr/sbin/service freshports status)

# count of messages in the incoming queue
COUNT=$(/bin/ls ${INGRESS_MSGDIR}/incoming/ | /usr/bin/wc -l)

PROCESSED=$(/bin/ls ${MSGDIR}/recent/ | /usr/bin/grep -c xml)

# Commits processed in the past hour and the past 3 minutes, by the mtime of
# their XML in recent/: when the XML was written, usually within seconds of
# processing (moving it into recent/ keeps the mtime).  3 minutes matches how
# often cron runs this script, so each run counts only what the last one did
# not.  recent/ is emptied by the daily archive-messages.sh run, so for up to
# an hour after that the past-hour figure is low.
PROCESSED_HOUR=$(/usr/bin/find ${MSGDIR}/recent/ -maxdepth 1 -name '*.xml' -mmin -60 | /usr/bin/wc -l)
PROCESSED_3MIN=$(/usr/bin/find ${MSGDIR}/recent/ -maxdepth 1 -name '*.xml' -mmin -3  | /usr/bin/wc -l)

echo '<p>Number of queued commits:   '  $COUNT       '</p>' >> ${SPOOL}
echo '<p>Commits processed today:    '  $PROCESSED   '</p>' >> ${SPOOL}
echo '<p>Commits processed in the past hour:      '  $PROCESSED_HOUR  '</p>' >> ${SPOOL}
echo '<p>Commits processed in the past 3 minutes: '  $PROCESSED_3MIN  '</p>' >> ${SPOOL}
echo '<p>git commit checking status: '  $COMMITS     '</p>' >> ${SPOOL}
echo '<p>xml processing status:      '  $PROCESSING  '</p>' >> ${SPOOL}

#
# The commit freshports.sh is loading now, if any: load_xml_into_db.pl's
# command line names the XML, which stays in incoming/ until the load is
# done.  From the process list, as for job-waiting.pl below, so it cannot be
# out of date.  While a commit loads, the idle jobs wait (job-waiting.pl
# runs them only when incoming/ is empty), so this says what they wait for.
#
# Nothing from the XML reaches the page unchecked: the file name must look
# like the ones git-to-freshports-xml.py writes, the hash must be 40 hex
# digits, the repository one of ours, and the subject has < and > removed.
# The subject comes from an XML attribute, so its & " and ' are already
# entities, which HTML shows as they are.
#
LOAD=
LOADPID=$(/bin/pgrep -o -f 'load_xml_into_db\.pl [^ ]+\.xml')
if [ -n "${LOADPID}" ]
then
	# "seconds-running /path/to/file.xml"
	LOAD=$(/bin/ps -o etimes= -o command= -p ${LOADPID} | /usr/bin/awk '{
		for (i = 2; i <= NF; i++)
			if ($i ~ /\.xml$/) {
				print $1, $i
				exit
			}
	}')
fi

LOADXML=${LOAD#* }
if [ -n "${LOAD}" ] && echo "${LOADXML##*/}" | /usr/bin/grep -q -E '^[0-9]{4}(\.[0-9]+){6}\.[0-9a-f]{40}\.xml$' && [ -r "${LOADXML}" ]
then
	LOADELAPSED=${LOAD%% *}
	LOADSTARTED=$(/bin/date -u -r $(( $(/bin/date +%s) - LOADELAPSED )) '+%Y-%m-%d %H:%M:%S%z')
	LOADHOURS=$(( LOADELAPSED / 3600 ))
	LOADMINUTES=$(( LOADELAPSED % 3600 / 60 ))

	# the <COMMIT .../> line: Hash, HashShort, Subject, Repository
	COMMITLINE=$(/usr/bin/grep -m 1 '<COMMIT ' "${LOADXML}")
	attr() {
		echo "${COMMITLINE}" | /usr/bin/sed -n "s/.* $1=\"\([^\"]*\)\".*/\1/p"
	}
	HASH=$(attr Hash)
	HASHSHORT=$(attr HashShort)
	REPO=$(attr Repository)
	SUBJECT=$(attr Subject | /usr/bin/tr -d '<>' | /usr/bin/cut -c 1-120)
	FILES=$(/usr/bin/grep -c '<FILE ' "${LOADXML}")
	if [ "${FILES}" = 1 ]; then FILES="1 file"; else FILES="${FILES} files"; fi

	case "${REPO}" in
		ports|src|doc) ;;
		*) REPO= ;;
	esac

	if echo "${HASH}" | /usr/bin/grep -q -E '^[0-9a-f]{40}$' && echo "${HASHSHORT}" | /usr/bin/grep -q -E '^[0-9a-f]+$' && [ -n "${REPO}" ]
	then
		echo "<p class=\"in-progress\">Loading commit <a href=\"https://cgit.freebsd.org/${REPO}/commit/?id=${HASH}\">${HASHSHORT}</a> (${REPO}, ${FILES}): ${SUBJECT}; since ${LOADSTARTED} (${LOADHOURS} hours ${LOADMINUTES} minutes)</p>" >> ${SPOOL}
	else
		echo "<p class=\"in-progress\">Loading commit: ${LOADXML##*/}, since ${LOADSTARTED} (${LOADHOURS} hours ${LOADMINUTES} minutes)</p>" >> ${SPOOL}
	fi
else
	echo '<p>Loading commit: none</p>' >> ${SPOOL}
fi

# process_vuxml.sh holds VUXMLMUTEX while it runs; its mtime is when processing started
if [ -n "${VUXMLMUTEX}" -a -f "${VUXMLMUTEX}" ]
then
	VUXMLSTARTED=$(TZ=UTC /usr/bin/stat -f %Sm -t '%Y-%m-%d %H:%M:%S%z' ${VUXMLMUTEX})
	VUXMLELAPSED=$(( $(/bin/date +%s) - $(/usr/bin/stat -f %m ${VUXMLMUTEX}) ))
	VUXMLHOURS=$(( VUXMLELAPSED / 3600 ))
	VUXMLMINUTES=$(( VUXMLELAPSED % 3600 / 60 ))
	echo '<p class="in-progress">vuxml processing status: in progress since' $VUXMLSTARTED "(${VUXMLHOURS} hours ${VUXMLMINUTES} minutes)" '</p>' >> ${SPOOL}
else
	echo '<p>vuxml processing status:    not in progress</p>' >> ${SPOOL}
fi

#
# What job-waiting.pl is running, for each user which runs it: freshports.sh
# runs it as freshports, ingress.sh as ingress.
#
# This reads the process list, not a status file.  A status file would be
# left behind, still saying a job is running, if job-waiting.pl died; the
# process list cannot be out of date.  This runs as freshports, and sees the
# ingress user's processes because security.bsd.see_other_uids is 1, the
# default.
#
# job-waiting.pl runs each job with system() and a redirect, so its child is
# "sh -c <script> >> <log> 2>&1", or the script itself if sh execs it.
# Either way, the first word ending in .sh, .pl or .py names the job.  Only
# a name made of letters, digits, '.', '_' and '-' is shown, so nothing from
# a command line can reach the page as HTML.
#
JOB_WAITING_USERS="freshports ingress"

for user in ${JOB_WAITING_USERS}
do
	# -o: the oldest, should there ever be two
	JWPID=$(/bin/pgrep -o -U ${user} -f 'perl[^ ]* ([^ ]*/)?job-waiting\.pl')
	if [ -z "${JWPID}" ]
	then
		echo "<p>job-waiting.pl (${user}): idle</p>" >> ${SPOOL}
		continue
	fi

	# "seconds-running script-name", or nothing if the job has just finished
	JOB=
	CHILD=$(/bin/pgrep -n -P ${JWPID})
	if [ -n "${CHILD}" ]
	then
		JOB=$(/bin/ps -o etimes= -o command= -p ${CHILD} | /usr/bin/awk '{
			for (i = 2; i <= NF; i++)
				if ($i ~ /(^|\/)[A-Za-z0-9_.-]+\.(sh|pl|py)$/) {
					n = split($i, part, "/")
					print $1, part[n]
					exit
				}
			print $1, "an unknown job"
		}')
	fi

	if [ -z "${JOB}" ]
	then
		echo "<p class=\"in-progress\">job-waiting.pl (${user}): running, between jobs</p>" >> ${SPOOL}
		continue
	fi

	JOBELAPSED=${JOB%% *}
	JOBSCRIPT=${JOB#* }
	JOBSTARTED=$(/bin/date -u -r $(( $(/bin/date +%s) - JOBELAPSED )) '+%Y-%m-%d %H:%M:%S%z')
	JOBHOURS=$(( JOBELAPSED / 3600 ))
	JOBMINUTES=$(( JOBELAPSED % 3600 / 60 ))

	#
	# refresh-stale-depends.sh works through a batch of ports.  Its batch,
	# one port a line, and the output of refresh-listed-ports.pl, one
	# "working on" line for each port started, are in mktemp files in
	# SPOOLINGDIR; the marker is the one refresh-stale-depends.sh counts.
	# They are 0600, and readable here because both run as freshports.
	#
	BATCHPROGRESS=
	if [ "${JOBSCRIPT}" = refresh-stale-depends.sh ]
	then
		BATCH=$(/bin/ls -t ${SPOOLINGDIR}/refresh-stale-depends-batch.* 2>/dev/null | /usr/bin/head -n 1)
		OUTPUT=$(/bin/ls -t ${SPOOLINGDIR}/refresh-stale-depends-output.* 2>/dev/null | /usr/bin/head -n 1)
		if [ -r "${BATCH}" -a -r "${OUTPUT}" ]
		then
			BATCHSIZE=$(/usr/bin/wc -l < ${BATCH} | /usr/bin/tr -d ' ')
			BATCHSTARTED=$(/usr/bin/grep -c -F "${SCRIPTDIR}/refresh-listed-ports.pl working on '" ${OUTPUT})
			BATCHPROGRESS=", on port ${BATCHSTARTED} of a batch of ${BATCHSIZE}"
		fi
	fi

	echo "<p class=\"in-progress\">job-waiting.pl (${user}): running ${JOBSCRIPT} since ${JOBSTARTED} (${JOBHOURS} hours ${JOBMINUTES} minutes${BATCHPROGRESS})</p>" >> ${SPOOL}
done

#
# Jobs waiting to run: the flag files.  The freshports user's are in the
# directory of JOBWAITINGFLAG, the ingress user's in that of CHECKGITFILE.
# VUXMLMUTEX is not a job, and the vuxml line above reports it.  A name is
# shown with anything but letters, digits, '.', '_' and '-' turned into '?',
# so nothing can reach the page as HTML.
#
# Two or more jobs are shown as a list, one job per item, so the names are
# not strung out along one line.  None or one stays on the line itself.
#
pending_flags() {
	# $1 = user, $2 = signal directory
	FLAGS=
	if [ -d "$2" ]
	then
		# one name per line
		FLAGS=$(/bin/ls -1 "$2" | /usr/bin/grep -v -x -F "${VUXMLMUTEX##*/}" | \
			/usr/bin/sed 's/[^A-Za-z0-9_.-]/?/g')
	fi

	if [ -z "${FLAGS}" ]
	then
		echo "<p>Pending jobs ($1): none</p>"
		return
	fi

	FLAGCOUNT=$(echo "${FLAGS}" | /usr/bin/wc -l | /usr/bin/tr -d ' ')
	if [ "${FLAGCOUNT}" -eq 1 ]
	then
		echo "<p>Pending jobs ($1): ${FLAGS}</p>"
		return
	fi

	echo "<p>Pending jobs ($1):</p>"
	echo '<ul>'
	echo "${FLAGS}" | /usr/bin/sed 's|.*|<li>&</li>|'
	echo '</ul>'
}

pending_flags freshports "${JOBWAITINGFLAG%/*}" >> ${SPOOL}
pending_flags ingress    "${CHECKGITFILE%/*}"   >> ${SPOOL}

#
# The stale-dependency backlog: the ports compare-index.sh found with stale
# dependencies, and how many refresh-stale-depends.sh has yet to try.  "Not
# yet tried" is worked out as refresh-stale-depends.sh does it, and this awk
# must stay the same as the one there: a port counts as tried when the
# history, from the last REFRESH_STALE_DEPENDS_RETRY_DAYS days, has every
# one of its reasons for it, each looked up on its own.  The top of
# refresh-stale-depends.sh says why.
#
# The reasons are not always just the stale dependencies.  A port which is
# also in mk-uses-detail.txt (find-mk-uses-ports.sh: its USES were changed
# by a recent commit to Mk/Uses/) or in missing-depends-detail.txt
# (find-missing-depends.sh: a dependency was not saved) is refreshed once, and
# remembered with the reasons from all the lists, joined.  stale_wanted,
# below, joins them the same way, so such a port is counted as refreshed or
# skipped, and not shown as waiting forever.  It counts only the ports in the stale-dependencies list:
# the ports in the other lists are not stale dependencies, and are not counted
# here.
#
# The list is written once a night, so it still names ports refreshed since.
# Say when it was written, and how many of its ports the history shows were
# tried after that, or the page shows last night's backlog as if it were
# still there.
#
# The rest were tried before the list was written, inside the retry window,
# for the same reasons, so refresh-stale-depends.sh skips them.
# These are mostly ports which a refresh and make index disagree about, and
# which come back every night.  Count them too, so the three figures add up
# to the total and a small "refreshed since" does not look like a stall.
#
DETAIL="${SPOOLINGDIR}/stale-depends-detail.txt"
MKUSES="${SPOOLINGDIR}/mk-uses-detail.txt"
MISSING="${SPOOLINGDIR}/missing-depends-detail.txt"
HISTORY="${SPOOLINGDIR}/stale-depends-history.txt"

# Missing or empty on a host which has never run find-mk-uses-ports.sh: then
# only the stale-dependencies list is read, as before.
if [ -s "${MKUSES}" ]
then
	MKUSESLIST=${MKUSES}
else
	MKUSESLIST=
fi

# The same for find-missing-depends.sh.
if [ -s "${MISSING}" ]
then
	MISSINGLIST=${MISSING}
else
	MISSINGLIST=
fi

#
# The ports in the stale-dependencies list, one line each: the port, a tab,
# and its reasons, joined as refresh-stale-depends.sh joins them (its awk
# which writes $wanted): stale dependencies first, then the Mk/Uses reasons,
# then the missing dependencies.
#
stale_wanted() {
	/usr/bin/awk -F '\t' '
		FILENAME == detail { indetail[$1] = 1 }
		!($1 in why) { order[++n] = $1; why[$1] = $2; next }
		             { why[$1] = why[$1] " " $2 }
		END          { for (i = 1; i <= n; i++)
		                   if (order[i] in indetail) print order[i] FS why[order[i]] }
	' detail=${DETAIL} ${DETAIL} ${MKUSESLIST} ${MISSINGLIST}
}

#
# The three counts, from stale_wanted on standard input and the history:
#   untried  not tried in the retry window (as refresh-stale-depends.sh)
#   done     tried, and the history has the port since the list was written
#   skipped  tried, but not since the list was written
# Every port is in exactly one, so the three add up to the total.
#
# $1 = the oldest history time in the retry window, $2 = when the list was
# written, $3 = which count to print.
#
stale_count() {
	/usr/bin/awk -F '\t' -v oldest=$1 -v written=$2 -v want=$3 '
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
		            if ($1 + 0 >= written) since[$2] = 1
		            next }
		{
			if (!tried_all($1, $2))  kind = "untried"
			else if ($1 in since)    kind = "done"
			else                     kind = "skipped"
			if (kind == want) count++
		}
		END { print count + 0 }
	' file=1 ${HISTORY} file=2 -
}

if [ -s "${DETAIL}" ]
then
	STALETOTAL=$(/usr/bin/wc -l < ${DETAIL} | /usr/bin/tr -d ' ')
	STALEWRITTEN=$(TZ=UTC /usr/bin/stat -f %Sm -t '%Y-%m-%d %H:%M UTC' ${DETAIL})

	[ -f "${HISTORY}" ] || HISTORY=/dev/null
	WRITTEN=$(/usr/bin/stat -f %m ${DETAIL})

	case "${REFRESH_STALE_DEPENDS_RETRY_DAYS}" in
	''|*[!0-9]*)
		# Without a retry window, only "since the list was written"
		# can be worked out: count from then.
		STALEDONE=$(stale_wanted | stale_count ${WRITTEN} ${WRITTEN} done)
		STALEUNTRIED=
		STALESKIPPED=
		;;
	*)
		OLDEST=$(( $(/bin/date +%s) - REFRESH_STALE_DEPENDS_RETRY_DAYS * 86400 ))
		STALEDONE=$(stale_wanted    | stale_count ${OLDEST} ${WRITTEN} done)
		STALEUNTRIED=$(stale_wanted | stale_count ${OLDEST} ${WRITTEN} untried)
		STALESKIPPED=$(stale_wanted | stale_count ${OLDEST} ${WRITTEN} skipped)
		;;
	esac

	#
	# How refresh-stale-depends.sh works through them: REFRESH_STALE_DEPENDS_MAX
	# ports a run, run again after each batch until done, or once a night
	# when REFRESH_STALE_DEPENDS_UNTIL_DONE is 0.
	#
	case "${REFRESH_STALE_DEPENDS_MAX}" in
	''|*[!0-9]*)
		STALEBATCH=
		;;
	*)
		if [ "${REFRESH_STALE_DEPENDS_UNTIL_DONE}" = 0 ]
		then
			STALEBATCH="${REFRESH_STALE_DEPENDS_MAX}, one batch a night"
		else
			STALEBATCH="${REFRESH_STALE_DEPENDS_MAX}, run one after another until every port has been tried"
		fi
		;;
	esac

	#
	# A list, one figure per item, so the count found that night is not lost
	# in a sentence.  The skipped, waiting and batch items are left out when
	# their setting is not a number.
	#
	{
		echo '<p>Ports with stale dependencies, where the dependencies in the database differ from the ports INDEX:</p>'
		echo '<ul>'
		echo "<li>Found by the nightly comparison at ${STALEWRITTEN}: ${STALETOTAL}</li>"
		echo "<li>Refreshed since that comparison: ${STALEDONE}</li>"
		[ -n "${STALESKIPPED}" ] && echo "<li>Skipped, already refreshed in the past ${REFRESH_STALE_DEPENDS_RETRY_DAYS} days with the same stale dependencies: ${STALESKIPPED}</li>"
		[ -n "${STALEUNTRIED}" ] && echo "<li>Waiting to be tried (not tried in the past ${REFRESH_STALE_DEPENDS_RETRY_DAYS} days): ${STALEUNTRIED}</li>"
		[ -n "${STALEBATCH}" ]   && echo "<li>Batch size: ${STALEBATCH}</li>"
		echo '</ul>'
	} >> ${SPOOL}
else
	echo '<p>Ports with stale dependencies: none listed</p>' >> ${SPOOL}
fi

/bin/mv ${SPOOL} ${HTMLROOT}/backend-status.html

#
# The versions of the ingress code and its packages, one "name version" per line;
# a git checkout adds its branch: "name version branch".
# www shows them as HTML comments on /other-copyrights.php, where the
# all-hosts versions page reads them.
#
VERSIONS="${HTMLROOT}/.ingress-versions.txt.$$.tmp"

# A git checkout (dev, dvl) reports git describe; its package is only a
# 9999 placeholder.  Anywhere else, report the package version.
# The checkout belongs to someone else, so git needs safe.directory.
#
# A git checkout also reports the branch it is on, as a third field, so the
# versions page can show which branch dvl and dev are testing.  A detached
# HEAD has no branch and gets no third field, nor does a package install,
# so on a package host every line keeps the "name version" form.
#
#   $1 = name to report, $2 = directory, $3 = package which installs it
ingress_version() {
	BRANCH=
	if [ -d "$2/.git" ]
	then
		VERSION=$(/usr/local/bin/git -c safe.directory="$2" -C "$2" describe --tags --always 2>/dev/null)
		BRANCH=$(/usr/local/bin/git -c safe.directory="$2" -C "$2" symbolic-ref --short -q HEAD 2>/dev/null)
	else
		VERSION=$(/usr/sbin/pkg query %v "$3" 2>/dev/null)
	fi
	echo "$1 ${VERSION:-unknown}${BRANCH:+ ${BRANCH}}"
}

ingress_version ingress-scripts /usr/local/libexec/freshports          p5-freshports-ingress-scripts >> ${VERSIONS}
ingress_version ingress-modules /usr/local/lib/perl5/site_perl/FreshPorts p5-freshports-ingress-modules >> ${VERSIONS}

# every other FreshPorts package; the two above are already reported.
# Pick them by origin (the freshports/ category of the FreshPorts ports
# tree), not by name: py314-packages-import has no "freshports" in its
# name, so matching names left it off the versions page.
/usr/sbin/pkg query '%o %n %v' | \
	/usr/bin/awk '$1 ~ /^freshports\// { print $2, $3 }' | \
	/usr/bin/grep -v -e '^p5-freshports-ingress-scripts ' -e '^p5-freshports-ingress-modules ' >> ${VERSIONS}

# Replace the file only when a version changes: www uses its mtime for
# Last-Modified, so rewriting it every run would defeat conditional GETs.
if /usr/bin/cmp -s ${VERSIONS} ${HTMLROOT}/ingress-versions.txt
then
	/bin/rm ${VERSIONS}
else
	/bin/mv ${VERSIONS} ${HTMLROOT}/ingress-versions.txt
fi
