#!/bin/sh
#
# Run hourly by periodic/hourly/120.fp_test_master_port_make.
#
# test-master-port.sh runs make on the freshports jail's ports tree.  Commit
# processing runs git checkout on that same tree, and a make run during a
# checkout can find files missing.  So instead of running the test now, raise
# its flag: fp-daemon runs job-waiting.pl between commits, and job-waiting.pl
# runs test-master-port.sh.

# pull in the configuration...
. /usr/local/etc/freshports/config.sh

if [ $OFFLINE = 1 ]
then
	exit 0
fi

# Both flags always have a value: config_defaults.sh sets any config.sh leaves
# out.  The job's own flag first, so job-waiting.pl finds it when JOBWAITINGFLAG
# wakes it.
touch $TESTMASTERPORTFLAG
touch $JOBWAITINGFLAG
