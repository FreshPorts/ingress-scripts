#!/bin/sh

# Ideally, we'd use a symlink, but once we chroot, the symlink target is outside the chroot

# this line should match what you find in the port: JAIL_SCRIPTS in freshports/p5-freshports-ingress-scripts/Makefile
SCRIPTS="cat-descr.sh make-arch-depends.sh make-category-comment.sh make-flavors-package-names.sh make-generate-plist.sh make-master-port-test.sh make-master-sites-all.sh make-option-depends.sh make-pkg-message-in.sh make-port.sh make-showconfig.sh realpath.sh vars.sh.sample"

SCRIPT_DIR="/usr/local/libexec/freshports/Jail/scripts"
PORTS_JAIL="/jails/freshports"

# without this, a wrong path would copy everything into whatever directory this was run from
cd ${PORTS_JAIL} || exit 1
for script in ${SCRIPTS}
do
  /bin/cp ${SCRIPT_DIR}/${script} .
  chown root:wheel ${script}
done

/bin/cp -i ${SCRIPT_DIR}/../files/etc/make.conf ${PORTS_JAIL}/etc/
/bin/cp -r ${SCRIPT_DIR}/../files/usr           ${PORTS_JAIL}
