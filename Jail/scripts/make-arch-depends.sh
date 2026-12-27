#!/bin/sh
#
# This extracts the default dependencies of a port on amd64, and again on
# each of the other architectures named.
#
# expected usage: sudo /usr/sbin/jexec JAIL /make-arch-depends.sh REPO_PATH PORTDIR ARCH...
#
# where JAIL      - name of the jail
#       REPO_PATH - path to the ports repository, usually /usr/ports
#       PORTDIR   - sysutils/bacula-server
#       ARCH      - aarch64, i386, etc, as in ARCH in a port's Makefile
#
# Each line has three tab-separated fields:
#
#   ARCH     amd64, then each ARCH given
#   TYPE     ok:     make evaluated the port for this arch.  Always printed,
#                    before the dependencies, so an arch on which the port has
#                    none can be told from one which was not tried.
#            failed: make could not
#            BUILD, RUN, LIB, etc: a type of dependency
#            IGNORE: the port cannot be built on this arch, as it is
#   DEPENDS  the value of TYPE_DEPENDS, or of IGNORE.  Types without a value
#            are left out.
#
# amd64 is evaluated here, instead of being compared with what FreshPorts has
# already, so that both sides describe the same tree.  Otherwise, a dependency
# which has changed since the port was last refreshed would look like a
# difference between architectures.
#
# ARCH on the command line is enough: bsd.port.mk asks uname only when ARCH
# is not set.
#

. ./vars.sh

if [ $# -lt 3 ]
then
  echo "usage: $0 REPO_PATH PORTDIR ARCH..." >&2
  exit 1
fi

REPO_PATH=$1
PORT=$2
shift 2

# PKG_DEPENDS, which every port has, is left out, as it is in make-port.sh
TYPES="BUILD RUN LIB FETCH EXTRACT PATCH TEST BUILD_RUN"

cd "${REPO_PATH}/${PORT}" || exit 1

VFLAGS=""
for type in ${TYPES}
do
  VFLAGS="${VFLAGS} -V ${type}_DEPENDS"
done

VFLAGS="${VFLAGS} -V IGNORE"
TYPES="${TYPES} IGNORE"

#
# print the lines for one arch
#
depends() {
  arch=$1

  RESULTS=`${MAKE} ARCH=${arch} MACHINE_ARCH=${arch} ${VFLAGS} -f ${REPO_PATH}/${PORT}/Makefile PORTSDIR=${REPO_PATH}` || return 1

  # make prints one line for each -V, in the order given.  Any other number
  # of lines: do not guess which is which.
  if [ `echo "${RESULTS}" | wc -l` -gt 9 ]
  then
    return 1
  fi

  printf '%s\tok\t\n' "${arch}"

  set -- ${TYPES}
  while IFS= read -r LINE
  do
    if [ -n "${LINE}" ]
    then
      printf '%s\t%s\t%s\n' "${arch}" "$1" "${LINE}"
    fi
    shift
  done <<END
${RESULTS}
END

  return 0
}

# nothing to compare with if this fails
depends amd64 || exit 1

for ARCH in "$@"
do
  # one arch which cannot be evaluated does not lose us the others
  depends "${ARCH}" || printf '%s\tfailed\t\n' "${ARCH}"
done

exit 0
