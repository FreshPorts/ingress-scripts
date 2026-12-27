# Dependencies which differ on another architecture

FreshPorts reads each port's dependencies on amd64. Some ports need something
else on another architecture: on aarch64, `security/hashcat` also needs
`devel/sse2neon`, and `devel/libvirt` does not need `sysutils/dmidecode`
(FreshPorts/freshports#752).

`port_dependencies_arch` holds only what differs from amd64. For each port,
dependency, type and arch, `present` is true when only that arch has the
dependency, and false when only amd64 has it. Most ports have no rows. Only
default dependencies are covered, not those which come with changed options.

| Part | Role |
|---|---|
| `Jail/scripts/make-arch-depends.sh` | asks make for a port's dependencies on amd64 and on each other arch |
| `GetArchDepends()`, `update_arch_depends()` in `port.pm` | run that on every refresh of a port, and save the result |
| `port_dependencies_arch.pm` | works out what differs, and writes only the rows which changed |
| `set-arch-depends.pl` | does the same for every port on head, or some of them, without refreshing them |
| `recheck-arch-depends.sh` | an idle job: runs `set-arch-depends.pl` a slice at a time, between commits |

## Why every port is looked at again

Most of the differences come from `Mk/`, such as a compiler or a default
version chosen by arch. A commit there changes ports without touching them, so
nothing refreshes them. `recheck-arch-depends.sh` therefore goes through every
port, and starts again every `RECHECK_ARCH_DEPENDS_DAYS` days. The first pass
on a host is also what fills the table.

The first pass, on dvl in December 2026, took 66 minutes, spread over the
gaps between commits.

## How a pass works

1. `compare-index-daily.sh` raises `RECHECKARCHDEPENDSFLAG` each night, and
   `job-waiting.pl` runs `recheck-arch-depends.sh` once no commit is waiting.
2. The script exits if the last pass started less than
   `RECHECK_ARCH_DEPENDS_DAYS` ago and finished.
3. It puts the jail's ports tree on head, and runs `set-arch-depends.pl` for
   the next `RECHECK_ARCH_DEPENDS_MAX` ports. That stops early if a commit
   arrives.
4. It writes where to carry on from to
   `${SPOOLINGDIR}/arch-depends-pass.txt`, and raises its flag again if ports
   are left.

If 20 ports in a row have no answer from make, it stops, logs an error, and
tries again from the same place the next night.

| Setting | Default | Meaning |
|---|---|---|
| `$FreshPorts::Config::DependencyArches` (`config_defaults.pm`) | `['aarch64']` | the arches to compare with amd64; `[]` turns this off |
| `RECHECK_ARCH_DEPENDS_MAX` | 500 | ports per slice; 0 turns the re-check off |
| `RECHECK_ARCH_DEPENDS_DAYS` | 7 | how often a new pass starts |

To start a pass now, as the freshports user:

    rm -f /var/db/freshports/cache/spooling/arch-depends-pass.txt
    touch /var/db/freshports/signals/recheck_arch_depends /var/db/freshports/signals/job_waiting

After adding an arch to `DependencyArches`, do that to fill in its rows. After
taking one out, delete its rows from `port_dependencies_arch` by hand.
