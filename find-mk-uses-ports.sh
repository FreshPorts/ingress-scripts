#!/bin/sh

# List the ports which a recent commit to Mk/Uses/ may have changed, so
# refresh-stale-depends.sh can refresh them.
#
# A port's values are stored when the port is refreshed, and a port is
# refreshed when a commit touches it.  A commit to Mk/Uses/<name>.mk changes
# what make says about every port with <name> in USES, without touching any
# of them, so FreshPorts keeps showing the old values.  In December 2026 that
# was 33 CentOS 7 ports with no deprecation notice: Mk/Uses/linux.mk had set
# DEPRECATED for them in October 2024 (FreshPorts/freshports#131).
#
# compare-index.sh catches this for dependencies only, by comparing them with
# the INDEX.  The INDEX has no DEPRECATED, EXPIRATION_DATE or the like, so
# there is nothing to compare those with.  Instead, refresh every port the
# commit could have changed.
#
# The ports: on head, not deleted, with <name> in USES, either alone or as
# <name>:args.  Not those with a commit of their own after the Mk/Uses one:
# that commit refreshed them.
#
# The commits: to /ports/head/Mk/Uses/*.mk in the last REFRESH_MK_USES_DAYS.
# Only those, not Mk/bsd.port.mk or the other Mk files: those reach every
# port, and refreshing 35,000 ports for each commit to them is not worth it.
#
# The output is in the shape of stale-depends-detail.txt: the port, a tab,
# then why, space separated.  Here why is the Mk/Uses file and the commit:
#
#   x11/linux-c7-xorg-libs	Mk/Uses/linux.mk@45d64d8
#
# refresh-stale-depends.sh remembers the ports it has tried, and why, for
# REFRESH_STALE_DEPENDS_RETRY_DAYS.  The why names the commit, so a port is
# refreshed once for each commit, and again for the next commit to the same
# file.  That is also why REFRESH_MK_USES_DAYS must not be longer than
# REFRESH_STALE_DEPENDS_RETRY_DAYS: a commit still in this list after the
# history has forgotten it would be refreshed all over again.
#
# compare-index-daily.sh runs this each night, as the freshports user, and
# raises REFRESHSTALEDEPENDSFLAG when the list is not empty.
#
# usage: find-mk-uses-ports.sh [-o FILE]
#
#   -o FILE   write the list here instead of ${SPOOLINGDIR}/mk-uses-detail.txt
#
# config.sh is sourced by absolute path, as in refresh-stale-depends.sh.

. /usr/local/etc/freshports/config.sh

say() {
	$LOGGER -p local3.$1 -t FreshPorts "$0 $2"
}

fatal() {
	say err "FATAL: $1"
	echo "$0: FATAL: $1" >&2
	exit 1
}

OUTPUT="${SPOOLINGDIR}/mk-uses-detail.txt"

while getopts o: opt
do
	case $opt in
	o)	OUTPUT=$OPTARG ;;
	*)	echo "usage: $0 [-o FILE]" >&2; exit 1 ;;
	esac
done

say notice 'has started.'

if [ $OFFLINE = 1 ]
then
	say notice 'exits because system is offline'
	exit 0
fi

for variable in REFRESH_MK_USES_DAYS REFRESH_STALE_DEPENDS_RETRY_DAYS
do
	eval value=\$$variable

	case "$value" in
	''|*[!0-9]*)	fatal "$variable '$value' is not a number" ;;
	esac
done

if [ $REFRESH_MK_USES_DAYS -gt $REFRESH_STALE_DEPENDS_RETRY_DAYS ]
then
	fatal "REFRESH_MK_USES_DAYS ($REFRESH_MK_USES_DAYS) is longer than REFRESH_STALE_DEPENDS_RETRY_DAYS ($REFRESH_STALE_DEPENDS_RETRY_DAYS): ports would be refreshed twice for one commit"
fi

# the same three as compare-index.sh, and the password from ~/.pgpass
export PGDATABASE=$DB
export PGHOST=$HOST
export PGUSER=$DBUSER

# Written here, then put in place, so a failed run leaves the last good list
# rather than half of one.  SPOOLINGDIR, as with every other temporary file
# these scripts write.
new=$(mktemp ${SPOOLINGDIR}/find-mk-uses-ports.XXXXXX) || fatal "could not create a file in $SPOOLINGDIR: run this as the freshports user"

trap "rm -f $new" EXIT

# ^C or a kill: say so, leave, and fail.  Removing the file is the EXIT
# trap's job.  Without the message a run stopped part way leaves only
# "has started." in the log, and nothing to say why the list was not written.
trap 'say err "stopped by a signal before writing $OUTPUT"; exit 1' HUP INT TERM

#
# ON_ERROR_STOP and sslcertmode=disable for the reasons given in
# compare-index.sh.
#
# The name comes out of a pathname and goes into a regular expression, so
# only names made of the characters Mk/Uses file names are made of get
# through.  Any other would be a file nobody can put in USES anyway.
#
# A port is listed when its own last commit is not later than the commit to
# Mk/Uses/.  Commits pushed together can carry the same second, so the same
# time counts too: refreshing a port once too often does no harm.  A port which
# is part of that very commit is left out: it was loaded with the new file.
#
# A port can be listed by more than one commit, to the same file or to
# others; it gets one line, with every reason.
#
if ! $PSQL --quiet --no-psqlrc -v ON_ERROR_STOP=1 "sslcertmode=disable" <<EOF
CREATE TEMP VIEW mk_uses_ports AS
WITH mk AS (
    SELECT DISTINCT
           regexp_replace(EP.pathname, '^/ports/head/Mk/Uses/(.*)\.mk\$', '\1') AS uses_name,
           CL.commit_hash_short AS hash,
           CL.commit_date,
           CL.id AS commit_log_id
      FROM commit_log_elements CLE
      JOIN commit_log          CL ON CL.id         = CLE.commit_log_id
      JOIN element_pathname    EP ON EP.element_id = CLE.element_id
     WHERE EP.pathname LIKE '/ports/head/Mk/Uses/%.mk'
       AND CL.commit_date > now() - interval '${REFRESH_MK_USES_DAYS} days'
),
hits AS (
    SELECT substr(EP.pathname, length('/ports/head/') + 1) AS origin,
           'Mk/Uses/' || mk.uses_name || '.mk@' || mk.hash AS reason
      FROM mk
      JOIN ports            P  ON P.uses ~ ('(^| )' || mk.uses_name || '(:| |\$)')
      JOIN element          E  ON E.id          = P.element_id
      JOIN element_pathname EP ON EP.element_id = P.element_id
      LEFT JOIN commit_log  LC ON LC.id         = P.last_commit_id
     WHERE mk.uses_name ~ '^[a-z0-9_-]+\$'
       AND E.status = 'A'
       AND EP.pathname LIKE '/ports/head/%'
       AND (LC.id IS NULL OR (LC.commit_date <= mk.commit_date AND LC.id <> mk.commit_log_id))
)
SELECT origin,
       string_agg(DISTINCT reason, ' ' ORDER BY reason) AS reasons
  FROM hits
 GROUP BY origin
 ORDER BY origin;

\copy (SELECT * FROM mk_uses_ports) TO '$new'
EOF
then
	fatal 'the query failed -- psql wrote why to standard error: the cron mail, when run from compare-index-daily.sh'
fi

# cat, not mv: mv would give the list the 0600 of mktemp
cat $new > $OUTPUT || fatal "could not write $OUTPUT"

count=$(wc -l < $OUTPUT | tr -d ' ')
say notice "$count ports in $OUTPUT, from commits to Mk/Uses/ in the last $REFRESH_MK_USES_DAYS days"

exit 0
