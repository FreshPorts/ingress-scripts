#!/bin/sh

# List the ports whose sanity test failed because a dependency did not exist
# yet, and now does, so refresh-stale-depends.sh can refresh them.
#
# When a new port is committed just before a port it depends on, FreshPorts
# cannot find the dependency.  It records a sanity test failure and does not
# save the dependency.  The next commit adds the missing port, but nothing
# goes back to the first one, so the "This port is required by" list on the
# dependency's page stays incomplete.  On 2026-12-20 that was three new
# octave-forge ports.  devel/p5-Consumer-NonBlock had been missing from the
# page of devel/p5-Object-HashBase for eight months.
#
# compare-index.sh does not catch this: it looks for dependencies which
# FreshPorts has and the INDEX does not.  These are the other way round.
#
# A port is listed when all of these are true:
#
#   - a sanity test failure says one of its dependencies does not exist
#   - that failure is from the port's latest commit.  A later commit
#     refreshes the port, and that either saves the dependency or records a
#     failure of its own.  So there is no need to limit how far back this
#     looks.
#   - the dependency exists now.  One which never existed, such as a
#     misspelled origin, is for the port's maintainer to fix.
#   - the dependency is still not saved for the port.  Once a refresh has
#     saved it, the port is no longer listed.
#
# Only head: port.pm does not record these failures for the quarterly
# branches.
#
# The output is in the shape of stale-depends-detail.txt: the port, a tab,
# then why, space separated.  Here why is the missing dependency and the
# commit whose sanity test failed:
#
#   math/octave-forge-migras	missing:math/octave-forge-mtmpinvi@486de7a
#
# refresh-stale-depends.sh remembers the ports it has tried, and why, for
# REFRESH_STALE_DEPENDS_RETRY_DAYS, so a port whose refresh does not help is
# not refreshed every night.
#
# compare-index-daily.sh runs this each night, as the freshports user, and
# raises REFRESHSTALEDEPENDSFLAG when the list is not empty.  Most nights it
# is empty.
#
# The database user needs select on sanity_test_failures.
#
# usage: find-missing-depends.sh [-o FILE]
#
#   -o FILE   write the list here instead of
#             ${SPOOLINGDIR}/missing-depends-detail.txt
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

OUTPUT="${SPOOLINGDIR}/missing-depends-detail.txt"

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

# the same three as compare-index.sh, and the password from ~/.pgpass
export PGDATABASE=$DB
export PGHOST=$HOST
export PGUSER=$DBUSER

# Written here, then put in place, so a failed run leaves the last good list
# rather than half of one.
new=$(mktemp ${SPOOLINGDIR}/find-missing-depends.XXXXXX) || fatal "could not create a file in $SPOOLINGDIR: run this as the freshports user"

trap "rm -f $new" EXIT

# ^C or a kill: say so, leave, and fail.  Removing the file is the EXIT
# trap's job.
trap 'say err "stopped by a signal before writing $OUTPUT"; exit 1' HUP INT TERM

#
# ON_ERROR_STOP and sslcertmode=disable for the reasons given in
# compare-index.sh.
#
# The message is the one update_depends_helper() in port.pm records:
#
#   A port specified in the RUN_DEPENDS of math/octave-forge-migras does not
#   exist: 'math/octave-forge-mtmpinvi' on branch 'main'.
#
# It is saved with its lines wrapped, at a place which depends on the length
# of the names, so all white space becomes single spaces before matching.
# If that wording changes, this finds nothing.  One message can name several
# ports and dependencies, hence 'g'.
#
# dependency_type is the first letter of the variable's name, except for
# BUILD_RUN_DEPENDS, which is A: see depends_type_long() in port.pm.
#
if ! $PSQL --quiet --no-psqlrc -v ON_ERROR_STOP=1 "sslcertmode=disable" <<EOF
CREATE TEMP VIEW missing_depends AS
WITH failures AS (
    SELECT S.commit_log_id,
           M.found[1] AS depends_type,
           M.found[2] AS origin,
           M.found[3] AS depends_origin
      FROM sanity_test_failures S
     CROSS JOIN LATERAL regexp_matches(
               regexp_replace(S.message, '[[:space:]]+', ' ', 'g'),
               'specified in the ([A-Z_]+) of ([^ ]+) does not exist: ''([^'' ]+)'' on branch',
               'g') AS M(found)
)
SELECT F.origin,
       string_agg(DISTINCT 'missing:' || F.depends_origin || '@' || CL.commit_hash_short, ' ') AS reasons
  FROM failures F
  JOIN commit_log       CL  ON CL.id          = F.commit_log_id
  JOIN element_pathname EP  ON EP.pathname    = '/ports/head/' || F.origin
  JOIN element          E   ON E.id           = EP.element_id
  JOIN ports            P   ON P.element_id   = EP.element_id
  JOIN element_pathname EPD ON EPD.pathname   = '/ports/head/' || F.depends_origin
  JOIN element          ED  ON ED.id          = EPD.element_id
  JOIN ports            PD  ON PD.element_id  = EPD.element_id
 WHERE E.status  = 'A'
   AND ED.status = 'A'
   AND P.last_commit_id = F.commit_log_id
   AND NOT EXISTS (SELECT 1
                     FROM port_dependencies D
                    WHERE D.port_id                = P.id
                      AND D.port_id_dependent_upon = PD.id
                      AND D.dependency_type = CASE F.depends_type
                                                   WHEN 'BUILD_RUN_DEPENDS' THEN 'A'
                                                   ELSE left(F.depends_type, 1)
                                              END)
 GROUP BY F.origin
 ORDER BY F.origin;

\copy (SELECT * FROM missing_depends) TO '$new'
EOF
then
	fatal 'the query failed -- psql wrote why to standard error: the cron mail, when run from compare-index-daily.sh'
fi

# cat, not mv: mv would give the list the 0600 of mktemp
cat $new > $OUTPUT || fatal "could not write $OUTPUT"

count=$(wc -l < $OUTPUT | tr -d ' ')
say notice "$count ports in $OUTPUT, missing a dependency which now exists"

exit 0
