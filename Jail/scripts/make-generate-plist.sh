#!/bin/sh
#
# This lists the files installed by a given port.
#
# sudo /usr/sbin/jexec JAIL /make-generate-plist.sh REPO_PATH PORT
#
# where JAIL      - name of the jail
#       REPO_PATH - path to the SVN repository, usually /usr/ports
#       PORT      - sysutils/bacula-server
#

. ./vars.sh

REPO_PATH=$1
PORT=$2

cd ${REPO_PATH}/${PORT}

${MAKE} generate-plist PORTSDIR=${REPO_PATH} OPTIONSFILE=${LOCALBASE} -f ${REPO_PATH}/${PORT}/Makefile > /dev/null
if [ $? == 0 ]
then
  # generate-plist leaves out the files listed in PORTDOCS, PORTEXAMPLES, and
  # PORTDATA.  Three other targets append them to the same file.  A port has
  # one of these targets only if it sets the matching variable, and the DOCS or
  # EXAMPLES option is on, so ask make which exist.
  #
  # Nothing has been built, so a wildcard, such as PORTDOCS=*, adds nothing.
  # See https://github.com/FreshPorts/freshports/issues/77
  TARGETS=`${MAKE} -V '${.ALLTARGETS:Madd-plist-docs}' -V '${.ALLTARGETS:Madd-plist-examples}' -V '${.ALLTARGETS:Madd-plist-data}' PORTSDIR=${REPO_PATH} OPTIONSFILE=${LOCALBASE} -f ${REPO_PATH}/${PORT}/Makefile`

  # one at a time: if one fails, the others still run, and the list is still used
  for target in ${TARGETS}
  do
    ${MAKE} ${target} PORTSDIR=${REPO_PATH} OPTIONSFILE=${LOCALBASE} -f ${REPO_PATH}/${PORT}/Makefile > /dev/null
  done

  # Ask make where the list is.  It is in work/ only when a port has no flavors.
  # Otherwise it is in a directory named after the flavor, such as work-py312.
  # No flavor is specified here, so this is the list for the default flavor.
  PLIST=`${MAKE} -V TMPPLIST PORTSDIR=${REPO_PATH} OPTIONSFILE=${LOCALBASE} -f ${REPO_PATH}/${PORT}/Makefile`

  cat ${PLIST}
  ${MAKE} clean > /dev/null
fi