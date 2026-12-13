#!/bin/sh
#
# Sometimes the pkg-message file is in the ports tree, but is not ready for
# public consumption until after `make apply-slist`. For example, files/pkg-message-in
# There is no need to invoke this function if `make -V PKGMESSAGE` exists.
#
# This extracts the pkgmessage file for a given port for which the output of
# `make -V PKGMESSAGE` does not point to a file in the repo. In that case, we
# run `make apply-slist` and see if that generates the file.
#
# sudo /usr/sbin/jexec JAIL /make-pkg-message-in.sh REPO_PATH PORT PKGMESSAGE
#
# where JAIL       - name of the jail
#       REPO_PATH  - path to the SVN repository, usually /usr/ports
#       PORT       - sysutils/bacula-server
#       PKGMESSAGE - the filename output by `make -V PKGMESSAGE` which does not exist in the repo
#

. ./vars.sh

REPO_PATH=$1
PORT=$2
PKGMESSAGE=$3

cd ${REPO_PATH}/${PORT}

#
# `make extract` has to fetch the distfile.  If that fails, there is no
# pkg-message and the caller stores none.  This used to fail silently: all
# output went to /dev/null and the script still exited 0, so for years only
# the r720-02 jail, the one with a resolv.conf, produced these messages.
# Now the last lines of make's output go to stderr, which port.pm writes
# to the commit's processing log, and the script exits 1.
# See https://github.com/FreshPorts/ingress-scripts/issues/6
#
MAKEOUTPUT=$(mktemp -t make-pkg-message-in)
STATUS=0

${MAKE} extract apply-slist -DNO_DIALOG > ${MAKEOUTPUT} 2>&1
if [ $? -eq 0 ]
then
  if [ -r $PKGMESSAGE ]
  then
    cat $PKGMESSAGE
  fi
else
  STATUS=1
  echo "make-pkg-message-in.sh: make extract apply-slist failed for ${PORT}; last lines:" >&2
  tail -n 10 ${MAKEOUTPUT} >&2
fi

rm -f ${MAKEOUTPUT}

# clean, and also remove the options files.  The distfiles are kept, so
# running this again for the same port does not fetch again (a4a6348).
# [root@mydev:/usr/ports/x11/nvidia-hybrid-graphics] # make -V OPTIONS_FILE
# /var/db/ports/x11_nvidia-hybrid-graphics/options
#

${MAKE} clean rmconfig-recursive > /dev/null 2>&1

exit ${STATUS}
