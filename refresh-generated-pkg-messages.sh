#!/bin/sh
#
# Refresh every port whose pkg-message is generated, so FreshPorts stores it.
#
# A generated pkg-message is one where `make -V PKGMESSAGE` points into the
# port's work directory: usually files/pkg-message.in filled in through
# SUB_FILES and SUB_LIST, or a slave port using its master's.  port.pm gets
# those from make-pkg-message-in.sh in the freshports jail.  For years that
# failed silently on every host except r720-02, so those ports have no
# pkg-message in the database.  Refreshing them stores it.
# See https://github.com/FreshPorts/ingress-scripts/issues/6
#
# The list is built from this host's own jail ports tree each time, not
# passed in, because the tree changes daily.  It is written to
# SPOOLINGDIR/generated-pkg-messages.txt and then refreshed with
# refresh-listed-ports.pl --depends: the versions are not expected to move.
#
# One-off, run by hand as the freshports user, on each host.  As with any
# refresh: stop ingress and freshports first, have the jail's ports tree at
# head, and start them again afterwards.
#
# Usage: refresh-generated-pkg-messages.sh [-n]
#   -n  only print the list, one category/port per line; refresh nothing
#       and write no file
#

. /usr/local/etc/freshports/config.sh

DRYRUN=0
if [ "$1" = "-n" ]
then
	DRYRUN=1
fi

TREE=${FRESHPORTS_JAIL_BASE_DIR}${PORTSDIR}
LIST=${SPOOLINGDIR}/generated-pkg-messages.txt

cd ${TREE} || exit 1

#
# Asking make about all 35,000 ports takes a long time, so ask only about
# those which might have a generated message: a Makefile which mentions a
# pkg-message, SUB_FILES, a master port, or a USES which writes its own
# message, or a files/pkg-message*.in.  make then decides.
#
list_ports() {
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

if [ ${DRYRUN} -eq 1 ]
then
	list_ports
	exit 0
fi

list_ports > ${LIST}
COUNT=$(/usr/bin/wc -l < ${LIST} | /usr/bin/tr -d ' ')

${LOGGER} -t FreshPorts "$0 refreshing ${COUNT} ports with a generated pkg-message, listed in ${LIST}"
echo "refreshing ${COUNT} ports listed in ${LIST}"

${SCRIPTDIR}/refresh-listed-ports.pl --depends ${LIST}
RESULT=$?

${LOGGER} -t FreshPorts "$0 has completed, refresh-listed-ports.pl exited ${RESULT}"
exit ${RESULT}
