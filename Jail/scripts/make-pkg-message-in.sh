#!/bin/sh
#
# Sometimes the pkg-message file is in the ports tree, but is not ready for
# public consumption until after `make apply-slist`. For example, files/pkg-message-in
# There is no need to invoke this function if `make -V PKGMESSAGE` exists.
#
# This extracts the pkgmessage file for a given port for which the output of
# `make -V PKGMESSAGE` does not point to a file in the repo. In that case, we
# run `make apply-slist` (or `make patch`) and see if that generates the file.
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
# Nearly every such port builds its message with SUB_FILES: the apply-slist
# target in Mk/bsd.port.mk runs sed over files/<name>.in and writes the
# result to WRKDIR.  That needs only the ports tree and an existing WRKDIR,
# not the distfile, so try it first, without fetching anything.  This used
# to run `make extract apply-slist`, which fetched every distfile just to
# create WRKDIR: 78.5 GB for the 1,659 such ports in December 2026.  For
# the ports compared then, the message was identical either way.
#
# A few ports write the message from the extracted or patched source
# instead, e.g. sysutils/storcli in post-extract, security/yafic in
# post-patch.  Some of those have no SUB_FILES, so there is no apply-slist
# target at all (Mk/bsd.port.mk defines it only when SUB_FILES is set).
# When apply-slist leaves no message, fall back to `make patch` (which also
# extracts, and so fetches the distfile), followed by apply-slist if the
# port has that target.  apply-slist is run by name rather than reaching it
# through `make configure`, which would need the build dependencies; the
# jail has no packages.
#
# TRYBROKEN=yes: a port marked BROKEN still has a message worth showing,
# e.g. mail/exim-sa-exim.  Ports which write the message later still get
# none, e.g. devel/boost-libs in post-install, and so does any port whose
# distfile must be fetched by hand (sysutils/storcli), or which is IGNOREd.
#
MAKEOUTPUT=$(mktemp -t make-pkg-message-in)
STATUS=0

SUB_FILES=$(${MAKE} -V SUB_FILES)

if [ -n "${SUB_FILES}" ]
then
  /bin/mkdir -p $(${MAKE} -V WRKDIR)
  ${MAKE} apply-slist -DNO_DIALOG TRYBROKEN=yes > ${MAKEOUTPUT} 2>&1
  TARGETS="patch apply-slist"
else
  TARGETS="patch"
fi

if [ ! -r $PKGMESSAGE ]
then
  ${MAKE} ${TARGETS} -DNO_DIALOG TRYBROKEN=yes > ${MAKEOUTPUT} 2>&1
  if [ $? -ne 0 ]
  then
    STATUS=1
    echo "make-pkg-message-in.sh: make ${TARGETS} failed for ${PORT}; last lines:" >&2
    tail -n 10 ${MAKEOUTPUT} >&2
  elif [ ! -r $PKGMESSAGE ]
  then
    # e.g. devel/boost-libs, which writes it in post-install
    STATUS=1
    echo "make-pkg-message-in.sh: make ${TARGETS} worked for ${PORT}, but wrote no ${PKGMESSAGE}; the port must write it in a later stage" >&2
  fi
fi

if [ -r $PKGMESSAGE ]
then
  cat $PKGMESSAGE
fi

rm -f ${MAKEOUTPUT}

# clean, and also remove the options files.  The distfiles are kept, so
# running this again for the same port does not fetch again (a4a6348).
# [root@mydev:/usr/ports/x11/nvidia-hybrid-graphics] # make -V OPTIONS_FILE
# /var/db/ports/x11_nvidia-hybrid-graphics/options
#

${MAKE} clean rmconfig-recursive > /dev/null 2>&1

exit ${STATUS}
