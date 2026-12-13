#!/bin/sh
#
# Delete distfiles the freshports jail fetched more than PRUNE_DISTFILES_DAYS
# days ago, then the directories left empty.
#
# make-pkg-message-in.sh runs `make extract` in the jail to build generated
# pkg-messages (files/pkg-message.in and the like), which fetches the port's
# distfile.  `make clean` keeps the distfiles (a4a6348), so refreshing the
# same port again soon, for example in the nightly Mk/Uses refresh, does not
# fetch it again.  Without pruning they pile up: about 6-7G a month on
# r720-02.  See https://github.com/FreshPorts/ingress-scripts/issues/6
#
# Age is by ctime, not mtime.  fetch(1) sets a file's mtime to the server's
# Last-Modified, often years ago, so by mtime a file fetched today could be
# deleted tonight.  ctime is when the file arrived here.  A file used again
# keeps its ctime, so each distfile is fetched again at most once every
# PRUNE_DISTFILES_DAYS days.
#
# Runs as root: the files are written by root inside the jail.
# periodic/daily/240.fp_prune_distfiles runs it.
#
# Usage: prune-distfiles.sh [-n]
#   -n  dry run: list what would be deleted, delete nothing
#

. /usr/local/etc/freshports/config.sh

LOGGERTAG=prune-distfiles.sh

DRYRUN=0
if [ "$1" = "-n" ]
then
	DRYRUN=1
fi

case "${PRUNE_DISTFILES_DAYS}" in
	''|*[!0-9]*)
		${LOGGER} -t ${LOGGERTAG} "PRUNE_DISTFILES_DAYS is '${PRUNE_DISTFILES_DAYS}', not a number of days; nothing pruned"
		echo "PRUNE_DISTFILES_DAYS is '${PRUNE_DISTFILES_DAYS}', not a number of days" >&2
		exit 1
		;;
	0)
		exit 0
		;;
esac

if [ ! -d "${PRUNE_DISTFILES_DIR}" ]
then
	${LOGGER} -t ${LOGGERTAG} "${PRUNE_DISTFILES_DIR} does not exist; nothing pruned"
	exit 0
fi

# -x: stay on that filesystem.  On r720-02 distfiles is its own dataset,
# mounted at PRUNE_DISTFILES_DIR, which -x still covers.
if [ ${DRYRUN} -eq 1 ]
then
	/usr/bin/find -x "${PRUNE_DISTFILES_DIR}" -type f -ctime +${PRUNE_DISTFILES_DAYS}
	exit 0
fi

SIZE=$(/usr/bin/find -x "${PRUNE_DISTFILES_DIR}" -type f -ctime +${PRUNE_DISTFILES_DAYS} -print0 | \
	/usr/bin/xargs -0 /usr/bin/stat -f %z | /usr/bin/awk '{s += $1} END {printf "%d", s / 1048576}')
COUNT=$(/usr/bin/find -x "${PRUNE_DISTFILES_DIR}" -type f -ctime +${PRUNE_DISTFILES_DAYS} -print -delete | /usr/bin/wc -l | /usr/bin/tr -d ' ')

# make extract creates DIST_SUBDIR even when the fetch fails, so empty
# directories collect too.  -mindepth 1 keeps the distfiles directory itself.
DIRS=$(/usr/bin/find -x "${PRUNE_DISTFILES_DIR}" -mindepth 1 -type d -empty -print -delete | /usr/bin/wc -l | /usr/bin/tr -d ' ')

${LOGGER} -t ${LOGGERTAG} "deleted ${COUNT} distfiles (${SIZE} MB) fetched more than ${PRUNE_DISTFILES_DAYS} days ago, and ${DIRS} empty directories, from ${PRUNE_DISTFILES_DIR}"
