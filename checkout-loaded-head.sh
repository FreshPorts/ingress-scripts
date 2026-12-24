#!/bin/sh
#
# Sourced, not run.  Source config.sh first.
#
# Put the freshports jail's ports tree on head, before refreshing ports.
# Used by refresh-from-index.sh and refresh-stale-depends.sh.
#
# A refresh reads the Makefiles in that tree, and the tree is wherever commit
# processing left it: checked out at the last commit loaded.  That commit can
# be on a quarterly branch, and then every port refreshed would be given the
# quarterly branch's versions and dependencies, on head.
#
# "Head" is not origin/main itself, but the newest commit there which is
# already in the database.  The fetch can bring in commits which are still to be
# loaded, and one of those may add a port.  A port being refreshed which has
# just come to depend on it, through Mk/Uses say, would lose that dependency:
# the new port is not in the database yet.  Nothing would record that.
#
# It is not simply the last commit loaded, either: that can be on a quarterly
# branch.  And no port in the database is newer than the commit chosen here,
# because this runs between commits, so none is taken back to an older version.
#
# Only for scripts job-waiting.pl runs: it runs them between commits, never
# during one, from the same freshports.sh loop which loads them.  The next
# commit loaded checks out its own hash, so leaving the tree on head does no
# harm.
#

#
# checkout_jail_ports commit
#
# This is the same script, and the same sudo entry, commit processing uses
# (FreshPorts::Utilities::gitCheckout).  It fetches, then checks out, which
# leaves a detached HEAD, just as processing does.  Its output goes to
# job-waiting.pl's log, with the rest of the calling script's.
#
# git-checkout.sh sources config.sh from its working directory, hence the cd.
#
checkout_jail_ports() {
	$LOGGER -p local3.notice -t FreshPorts "$0 checking ${FRESHPORTS_JAIL_BASE_DIR}${PORTSDIR} out at $1"
	(cd ${SCRIPTDIR} && $SUDO ${SCRIPTDIR}/git-checkout.sh ${FRESHPORTS_JAIL_BASE_DIR}${PORTSDIR} $1) && return 0

	$LOGGER -p local3.err -t FreshPorts "$0 FATAL: could not check ${FRESHPORTS_JAIL_BASE_DIR}${PORTSDIR} out at $1"
	return 1
}

#
# checkout_loaded_head
#
# Returns 0 with the tree at that commit.  On any failure, logs why and
# returns 1; the caller should then refresh nothing.
#
checkout_loaded_head() {
	local tree commits values loaded

	tree="${FRESHPORTS_JAIL_BASE_DIR}${PORTSDIR}"

	checkout_jail_ports origin/main || return 1

	#
	# The last 1000 commits on main, newest first, with their place in that
	# order.  message_id is the full hash of a git commit.  1000 is several
	# days of commits: with none of them loaded, something is wrong with
	# commit processing.
	#
	# The tree belongs to root; without safe.directory git refuses to read it.
	#
	if ! commits=$(${GIT} -c safe.directory=${tree} -C ${tree} rev-list --first-parent -n 1000 HEAD)
	then
		$LOGGER -p local3.err -t FreshPorts "$0 FATAL: could not list the commits in $tree"
		return 1
	fi

	values=$(echo "$commits" | awk '/^[0-9a-f]+$/ { printf "%s(%d, \047%s\047)", sep, NR, $1; sep = ", " }')
	if [ -z "$values" ]
	then
		$LOGGER -p local3.err -t FreshPorts "$0 FATAL: found no commits in $tree"
		return 1
	fi

	#
	# The connection settings are given to psql alone, not exported, so they do
	# not reach refresh-listed-ports.pl, which has its own.
	#
	if ! loaded=$(PGDATABASE=$DB PGHOST=$HOST PGUSER=$DBUSER $PSQL --quiet --no-psqlrc --tuples-only --no-align -v ON_ERROR_STOP=1 "sslcertmode=disable" <<EOF
SELECT H.hash
  FROM (VALUES $values) AS H(place, hash)
  JOIN commit_log CL ON CL.message_id = H.hash
 ORDER BY H.place
 LIMIT 1;
EOF
	)
	then
		$LOGGER -p local3.err -t FreshPorts "$0 FATAL: could not ask the database which commits are loaded"
		return 1
	fi

	if [ -z "$loaded" ]
	then
		$LOGGER -p local3.err -t FreshPorts "$0 FATAL: none of the last 1000 commits on origin/main is in the database"
		return 1
	fi

	# the usual case: everything fetched is loaded, and the tree is already there
	if [ "$loaded" != "$(echo "$commits" | head -n 1)" ]
	then
		checkout_jail_ports $loaded || return 1
	fi

	return 0
}
