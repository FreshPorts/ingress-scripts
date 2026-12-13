#!/bin/sh

# moved away from a chroot to a proper jail

JAILBASE=$1

/bin/cp  -p scripts/*.sh           ${JAILBASE}
/bin/cp  -p scripts/vars.sh.sample ${JAILBASE}
/bin/cp -rp files/etc              ${JAILBASE}

# The jail fetches distfiles: make-pkg-message-in.sh runs `make extract` to
# build pkg-messages generated from pkg-message.in and the like.  The jail
# shares this host's IPv4 address (ip4=inherit) but has no resolver of its
# own, and without one every fetch fails with "Transient resolver failure"
# and those ports get no pkg-message.  Use this host's resolver.  It is a
# copy, so after changing /etc/resolv.conf here, run this script again.
# See https://github.com/FreshPorts/ingress-scripts/issues/6
/bin/cp -p /etc/resolv.conf        ${JAILBASE}/etc/

echo This entry is required in scripts/config.sh:
echo FRESHPORTS_JAIL_BASE_DIR=\"${JAILBASE}\"

echo This entry is required in /usr/local/etc/freshports/config.pm
echo \$FreshPorts::Config::JailBaseDir = '${JAILBASE}';
