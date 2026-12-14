#!/bin/sh
#
# List every port whose pkg-message is generated, for refresh-stale-depends.sh
# to refresh, so FreshPorts stores the message.
#
# A generated pkg-message is one where `make -V PKGMESSAGE` points into the
# port's work directory: usually files/pkg-message.in filled in through
# SUB_FILES and SUB_LIST, or a slave port using its master's.  port.pm gets
# those from make-pkg-message-in.sh in the freshports jail.  For years that
# failed silently on every host except r720-02, so those ports have no
# pkg-message in the database.  Refreshing them stores it.
# See https://github.com/FreshPorts/ingress-scripts/issues/6
#
# To start it, on any host, with nothing stopped:
#
#   touch ${REFRESHGENERATEDPKGMESSAGESFLAG} ${JOBWAITINGFLAG}
#
# job-waiting.pl then runs this as one of its idle jobs, between commits.
# It checks the jail's ports tree out at head, the same way
# refresh-stale-depends.sh does, and lists the ports from that tree into
# SPOOLINGDIR/pkg-message-detail.txt, a port and a reason on each line, the
# shape of stale-depends-detail.txt.  The reason, pkg-message@<head>, makes
# each run a new reason, so a later run refreshes the ports again rather
# than finding them already tried.  Listing takes a couple of minutes, while
# commits wait.
#
# It then raises REFRESHSTALEDEPENDSFLAG.  refresh-stale-depends.sh reads
# pkg-message-detail.txt with its other lists and refreshes the ports in
# batches, giving way to commits and going back to head before each batch.
# It removes pkg-message-detail.txt once every port in it has been tried.
#
# Usage: refresh-generated-pkg-messages.sh [-n]
#   -n  only print the list, one category/port per line, from the tree as
#       it is now; check nothing out, write no file, raise no flag
#

. /usr/local/etc/freshports/config.sh

say() {
	$LOGGER -p local3.$1 -t FreshPorts "$0 $2"
}

fatal() {
	say err "FATAL: $1"
	exit 1
}

TREE=${FRESHPORTS_JAIL_BASE_DIR}${PORTSDIR}
LIST=${SPOOLINGDIR}/pkg-message-detail.txt

#
# Asking make about all 35,000 ports takes a long time, so ask only about
# those which might have a generated message: a Makefile which mentions a
# pkg-message, SUB_FILES, a master port, or a USES which writes its own
# message, or a files/pkg-message*.in.  make then decides.
#
list_ports() {
	cd ${TREE} || return 1
	{
		/usr/bin/find . -mindepth 3 -maxdepth 3 -name 'Makefile*' -path './[a-z]*/*/*' | \
			/usr/bin/xargs /usr/bin/grep -l -E 'pkg-message|SUB_FILES|MASTERDIR|php|nextcloud' | \
			/usr/bin/cut -d/ -f2,3
		/usr/bin/find . -mindepth 4 -maxdepth 4 -path './[a-z]*/*/files/pkg-message*.in' | \
			/usr/bin/cut -d/ -f2,3
	} | /usr/bin/sort -u | /usr/bin/grep -v '^distfiles/' | \
	/usr/bin/xargs -P 8 -n 1 /bin/sh -c '
		m=$(/usr/bin/make -C "$0/$1" PORTSDIR="$0" -V PKGMESSAGE 2>/dev/null)
		case "$m" in
			*/work/*|*/work-*/*) echo "$1" ;;
		esac' "${TREE}" | /usr/bin/sort
}

if [ "$1" = "-n" ]
then
	list_ports
	exit $?
fi

#
# The flag goes first, so one raised while this runs is not removed unread.
#
rm -f ${REFRESHGENERATEDPKGMESSAGESFLAG}

say notice 'has started.'

if [ $OFFLINE = 1 ]
then
	say notice 'exits because system is offline'
	exit 0
fi

#
# Head first: the tree is wherever commit processing left it, which can be
# a quarterly branch.  See the same step in refresh-stale-depends.sh.
# git-checkout.sh sources config.sh from its working directory, hence the cd.
#
say notice "checking $TREE out at origin/main"
if ! (cd ${SCRIPTDIR} && $SUDO ${SCRIPTDIR}/git-checkout.sh $TREE origin/main)
then
	fatal "could not check $TREE out at origin/main"
fi

# The tree belongs to root; without safe.directory git refuses to read it.
HEAD=$(${GIT} -c safe.directory=${TREE} -C ${TREE} rev-parse --short=12 HEAD) || fatal "could not read the commit $TREE is at"

new=$(mktemp ${SPOOLINGDIR}/pkg-message-detail.XXXXXX) || exit 1
trap "rm -f $new" EXIT
trap 'exit 1' HUP INT TERM

list_ports | /usr/bin/awk -v reason="pkg-message@${HEAD}" '{ print $0 "\t" reason }' > $new || fatal 'could not list the ports'

COUNT=$(/usr/bin/wc -l < $new | /usr/bin/tr -d ' ')
if [ "$COUNT" -eq 0 ]
then
	fatal "found no ports with a generated pkg-message in $TREE"
fi

# cat, not mv: mv would give the list the 0600 of mktemp
cat $new > $LIST || fatal "could not write $LIST"

touch ${REFRESHSTALEDEPENDSFLAG} ${JOBWAITINGFLAG} || fatal "could not raise ${REFRESHSTALEDEPENDSFLAG} and ${JOBWAITINGFLAG}"

say notice "listed $COUNT ports with a generated pkg-message, at $HEAD, in $LIST; refresh-stale-depends.sh refreshes them between commits"
