#!/bin/sh

# This script runs make -V MASTER_PORT inside the freshports jail, on its
# ports tree, and mails if the answer is not the one we expect.
# See also test-master-port.pl, which checks the value in the database.
#
# Commit processing runs git checkout on that same tree, once per commit.
# A make run during a checkout can find files missing (GitHub
# dlangille/freshports#21), so this script is not run straight from periodic.
# periodic/hourly/120.fp_test_master_port_make raises TESTMASTERPORTFLAG and
# JOBWAITINGFLAG; fp-daemon then runs job-waiting.pl between commits, and
# job-waiting.pl runs this script.  job-waiting.pl keeps rerunning a job
# while its flag exists, so every way out of here removes the flag.

if [ ! -f config.sh ]
then
	echo "config.sh not found by $0"
	exit 1
fi

. config.sh

# config.sh files written before this flag existed do not set it.
# Same path as $FreshPorts::Config::TestMasterPortFlag in config.pm.
TESTMASTERPORTFLAG=${TESTMASTERPORTFLAG:-${BASEDIR}/signals/test_master_port}

if [ $OFFLINE = 1 ]
then
	rm -f ${TESTMASTERPORTFLAG}
	exit 0
fi

MASTER='sysutils/bacula15-server'

# this always tests against head
COMMAND="/usr/local/bin/sudo /usr/sbin/jexec ${FRESHPORTS_JAIL_NAME} ${FRESHPORTS_JAIL_MASTER_PORT_SCRIPT} ${PORTSDIR} sysutils/bacula15-client"
MASTER_PORT=$(${COMMAND})

if [ "${MASTER_PORT}X" != "${MASTER}X" ]
then
	echo "make -V MASTER_PORT on sysutils/bacula15-client does not give '${MASTER}'\nInstead, it gives '${MASTER_PORT}'." | mail -s "FAILED: MASTER_PORT" ${ADMINEMAIL}
fi

rm -f ${TESTMASTERPORTFLAG}
