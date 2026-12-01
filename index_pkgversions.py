#!/usr/local/bin/python3

# Compile a list of packages from a ports INDEX file, one tab separated line
# per INDEX entry:
#
#   accessibility/accerciser<tab>accerciser-3.48.0<tab>accerciser
#
# that is, the origin, PKGNAME with its version, and the package name on its
# own.
#
# Every entry is emitted.  A flavored port appears in the INDEX once per
# flavor, all under the one origin, and which of them is the default is not
# something the INDEX tells us.  Keeping them all lets the comparison ask
# whether the version FreshPorts holds is among them, rather than guessing.
#
# The INDEX is pipe separated.  We want the first two fields:
#
#   field 1  PKGNAME, e.g. mysql80-client-8.0.36
#   field 2  the port directory, e.g. /usr/ports/databases/mysql80-client
#
# PKGNAME is ${PKGNAMEPREFIX}${PORTNAME}${PKGNAMESUFFIX}-${PKGVERSION} and
# PKGVERSION itself never contains a hyphen, so the last hyphen separates the
# package name from the version.  PKGVERSION carries the revision and epoch
# when set: 1.2.3_4,5
#
# With -d DEPENDS, a second file is written as well: one tab separated line
# per port and port it depends upon, both as origins:
#
#   archivers/R-cran-zip<tab>lang/gcc14
#
# compare-index.sh uses it to find ports whose dependencies FreshPorts has
# let go stale (FreshPorts/freshports#47).  The dependencies are read from
#
#   field 8   build dependencies
#   field 9   run dependencies
#   field 11  extract dependencies
#   field 12  patch dependencies
#   field 13  fetch dependencies
#
# all of them space separated PKGNAMEs, which are turned into origins through
# fields 1 and 2 of the INDEX itself.  Test dependencies are not in the INDEX.
#
# These lists are not what the port's Makefile says.  make index expands
# them: a library dependency appears among both the build and the run
# dependencies, and the dependencies of a dependency are listed too.  So
# what this gives is everything a port needs, directly or not, and the
# question it can answer is whether a port still needs something at all --
# not whether it names it directly.
#
# usage: index_pkgversions.py [-i INDEX] [-o OUTPUT] [-d DEPENDS] [--json] [--quiet]

import argparse
import bz2
import gzip
import json
import os
import sys

DEFAULT_INDEX = '/usr/ports/INDEX-15'

# the INDEX fields holding dependencies, counted from 0: build, run, extract,
# patch, fetch.  Field 10 (index 9) between them is WWW.
DEPENDS_FIELDS = (7, 8, 10, 11, 12)


def open_index(pathname):
    # the distributed INDEX is often compressed, so take it either way.
    #
    # errors='replace' because COMMENT is free text and has been known to
    # carry bytes which are not valid UTF-8.  We only read fields 1 and 2
    # and the dependency fields, all of which are ASCII, so nothing we care
    # about is damaged by this.
    if pathname == '-':
        return sys.stdin

    if pathname.endswith('.bz2'):
        return bz2.open(pathname, 'rt', encoding='utf-8', errors='replace')

    if pathname.endswith('.gz'):
        return gzip.open(pathname, 'rt', encoding='utf-8', errors='replace')

    return open(pathname, 'r', encoding='utf-8', errors='replace')


def parse_line(line):
    # returns ((origin, pkgname, name), [dependency PKGNAMEs]),
    # or raises ValueError

    fields = line.split('|')
    if len(fields) < 2:
        raise ValueError('fewer than 2 fields')

    pkgname, directory = fields[0].strip(), fields[1].strip()

    if not pkgname or not directory:
        raise ValueError('empty PKGNAME or port directory')

    name, separator, pkgversion = pkgname.rpartition('-')
    if not separator or not name or not pkgversion:
        raise ValueError("no version in PKGNAME '%s'" % pkgname)

    # /usr/ports/databases/mysql80-client -> databases/mysql80-client
    parts = os.path.normpath(directory).split('/')
    if len(parts) < 2:
        raise ValueError("no category in port directory '%s'" % directory)

    origin = '/'.join(parts[-2:])

    # an INDEX line has 13 fields.  A shorter one simply has no dependencies
    # to give: that loses nothing the version comparison needs.
    depends = []
    for field in DEPENDS_FIELDS:
        if field < len(fields):
            depends.extend(fields[field].split())

    return (origin, pkgname, name), depends


def parse_index(f, warn):
    # returns ([(origin, pkgname, name)], [(origin, [dependency PKGNAMEs])],
    #          malformed)

    rows = []
    depends = []
    malformed = 0

    for number, line in enumerate(f, start=1):
        line = line.strip()
        if not line:
            continue

        try:
            row, row_depends = parse_line(line)
        except ValueError as problem:
            malformed += 1
            warn('line %d: %s' % (number, problem))
            continue

        rows.append(row)
        depends.append((row[0], row_depends))

    return rows, depends, malformed


def depends_origins(rows, depends, warn):
    # returns a sorted list of (origin, origin it depends upon), each pair once
    #
    # A PKGNAME is unique within an INDEX, so it maps to exactly one origin.
    # A dependency naming a PKGNAME which is not in the INDEX is reported and
    # skipped: it cannot be turned into an origin, and leaving it out can only
    # make a port look staler, so it is said out loud rather than hidden.

    origin_of = {pkgname: origin for origin, pkgname, _ in rows}

    pairs = set()
    unknown = set()

    for origin, pkgnames in depends:
        for pkgname in pkgnames:
            dependency = origin_of.get(pkgname)
            if dependency is None:
                unknown.add(pkgname)
            else:
                pairs.add((origin, dependency))

    for pkgname in sorted(unknown):
        warn("dependency '%s' is not a PKGNAME in the INDEX" % pkgname)

    return sorted(pairs)


def main():
    parser = argparse.ArgumentParser(
        description='Compile PKGNAME, package name and origin from a ports INDEX.')
    parser.add_argument('-i', '--index', default=DEFAULT_INDEX,
                        help="INDEX to read, '-' for stdin (default: %s)" % DEFAULT_INDEX)
    parser.add_argument('-o', '--output', default='-',
                        help="where to write, '-' for stdout (default: stdout)")
    parser.add_argument('-d', '--depends',
                        help='also write origin and dependency origin pairs here')
    parser.add_argument('--json', action='store_true',
                        help='write a JSON array instead of tab separated lines')
    parser.add_argument('--quiet', action='store_true',
                        help='do not report malformed lines or the summary')
    args = parser.parse_args()

    def warn(message):
        if not args.quiet:
            print('%s: %s' % (os.path.basename(sys.argv[0]), message),
                  file=sys.stderr)

    try:
        f = open_index(args.index)
    except OSError as problem:
        print('%s: %s' % (os.path.basename(sys.argv[0]), problem), file=sys.stderr)
        return 1

    try:
        rows, depends, malformed = parse_index(f, warn)
    finally:
        if f is not sys.stdin:
            f.close()

    # by origin first, the key the database is compared on, then by package
    # so that a port's flavors come out in a stable order
    rows.sort()

    out = sys.stdout if args.output == '-' else open(args.output, 'w', encoding='utf-8')
    try:
        if args.json:
            json.dump([{'origin': origin, 'pkgname': pkgname, 'package_name': name}
                       for origin, pkgname, name in rows],
                      out, indent=2)
            out.write('\n')
        else:
            for origin, pkgname, name in rows:
                out.write('%s\t%s\t%s\n' % (origin, pkgname, name))
    finally:
        if out is not sys.stdout:
            out.close()

    origins = len(set(origin for origin, _, _ in rows))
    warn('%d rows, %d origins, %d malformed lines' %
         (len(rows), origins, malformed))

    # always tab separated, whatever --json says: this file is only ever
    # loaded by compare-index.sh
    if args.depends:
        pairs = depends_origins(rows, depends, warn)

        with open(args.depends, 'w', encoding='utf-8') as out:
            for origin, dependency in pairs:
                out.write('%s\t%s\n' % (origin, dependency))

        warn('%d dependency pairs' % len(pairs))

    # nothing parsed at all means the file was not an INDEX
    return 0 if rows else 1


if __name__ == '__main__':
    sys.exit(main())
