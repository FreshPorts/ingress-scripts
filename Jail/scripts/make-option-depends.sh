#!/bin/sh
#
# This extracts the dependencies of a port, first with its options as they
# are by default, then again for each option with that one option changed.
#
# expected usage: sudo /usr/sbin/jexec JAIL /make-option-depends.sh REPO_PATH PORTDIR
#
# where JAIL      - name of the jail
#       REPO_PATH - path to the ports repository, usually /usr/ports
#       PORTDIR   - sysutils/bacula-server
#
# A port without options produces no output.  Otherwise, each line has four
# tab-separated fields:
#
#   OPTION   the option which was changed, or - for the defaults
#   CHANGE   on:     it is off by default and was enabled
#            off:    it is on by default and was disabled
#            -       for the defaults
#            failed  make could not evaluate the port like that
#   TYPE     BUILD, RUN, LIB, etc.  Empty when failed.
#   DEPENDS  the value of TYPE_DEPENDS.  Types without a value are left out.
#
# The port is evaluated again for each option, instead of reading the values
# of OPTION_LIB_DEPENDS and so on, because dependencies also come from
# OPTION_USES, OPTION_USE, and .if ${PORT_OPTIONS:MOPTION}.
#

. ./vars.sh

REPO_PATH=$1
PORT=$2

# PKG_DEPENDS, which every port has, is left out, as it is in make-port.sh
TYPES="BUILD RUN LIB FETCH EXTRACT PATCH TEST BUILD_RUN"

cd "${REPO_PATH}/${PORT}" || exit 1

#
# print one line for each type of dependency
#
# $1 - OPTION
# $2 - CHANGE
# $3 - the make variable to set, if any
#
depends() {
  RESULTS=`${MAKE} ${VFLAGS} -f ${REPO_PATH}/${PORT}/Makefile PORTSDIR=${REPO_PATH} ${3:+"$3"}`
  if [ $? != 0 ]
  then
    return 1
  fi

  # make prints one line for each -V, in the order given
  set -- "$1" "$2" ${TYPES}
  OPTION=$1
  CHANGE=$2
  shift 2

  while IFS= read -r LINE
  do
    # more lines than variables: do not guess which is which
    if [ $# = 0 ]
    then
      return 1
    fi

    if [ -n "${LINE}" ]
    then
      printf '%s\t%s\t%s\t%s\n' "${OPTION}" "${CHANGE}" "$1" "${LINE}"
    fi
    shift
  done <<END
${RESULTS}
END

  return 0
}

OPTIONS=`${MAKE} -V COMPLETE_OPTIONS_LIST -f ${REPO_PATH}/${PORT}/Makefile PORTSDIR=${REPO_PATH}` || exit 1

# an option can be listed more than once
OPTIONS=`for option in ${OPTIONS}; do echo ${option}; done | sort -u`

if [ -z "${OPTIONS}" ]
then
  exit 0
fi

ENABLED=`${MAKE} -V PORT_OPTIONS -f ${REPO_PATH}/${PORT}/Makefile PORTSDIR=${REPO_PATH}` || exit 1
ENABLED=" "`echo ${ENABLED}`" "

VFLAGS=""
for type in ${TYPES}
do
  VFLAGS="${VFLAGS} -V ${type}_DEPENDS"
done

# nothing to compare with if this fails
depends - - || exit 1

for option in ${OPTIONS}
do
  case "${ENABLED}" in
    *" ${option} "*) change=off; setting="OPTIONS_UNSET_FORCE=${option}";;
    *)               change=on;  setting="OPTIONS_SET_FORCE=${option}";;
  esac

  # one option which cannot be changed does not lose us the others
  depends "${option}" ${change} "${setting}" || printf '%s\t%s\t\t\n' "${option}" failed
done

exit 0
