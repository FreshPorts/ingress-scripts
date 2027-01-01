# Refreshing ports whose dependencies have gone stale

A change to `DEFAULT_VERSIONS` (for example, the default PostgreSQL or Python
version) changes the dependencies of thousands of ports without a commit to
any of them. Commit processing never revisits those ports, so FreshPorts goes
on showing their old dependencies (FreshPorts/freshports#47, #596).

These scripts find such ports each night and refresh them. They do the work
a batch at a time, between commits, and give way as soon as a new commit is
waiting. Commit processing always comes first.

The scripts involved, all in this repository:

| Script | Role |
|---|---|
| `compare-index-daily.sh` | cron, nightly: runs `compare-index.sh`, raises the flag |
| `compare-index.sh` | builds the INDEX in the index jail and compares it with the database |
| `job-waiting.pl` | runs the job for each flag it finds; `refresh-stale-depends.sh` is an *idle job* |
| `find-missing-depends.sh` | lists ports committed before a port they depend on |
| `refresh-stale-depends.sh` | picks a batch, runs it, records what was tried, raises its flag again if ports are left |
| `refresh-listed-ports.pl` | refreshes the listed ports one at a time; `--yield-to` stops it between ports |

## The whole flow

Commits come in from the FreeBSD repositories through the ingress side
(`ingress.sh` from daemon-ingress; `check_git.sh` and `git-delta.sh` from
git_proc_commit), running as the ingress user, and are loaded by
`freshports.sh` from daemon-freshports, running as the freshports user. The
`incoming` queue is where one hands over to the other. Everything else in
this document runs as freshports; the two jail steps go through `sudo jexec`.
The stale-dependency refresh only runs when that queue is empty.

```mermaid
flowchart TD
    subgraph FREEBSD["FreeBSD git repos"]
        R1[("src")]
        R2[("doc")]
        R3[("ports")]
    end

    subgraph INGRESS["ingress user"]
        I1["ingress.sh (daemon-ingress)<br/>runs job-waiting.pl as ingress"] --> I2["check_git.sh<br/>runs git-delta.sh"]
        I2 --> I3["git-delta.sh<br/>git fetch into /var/db/ingress/repos<br/>one XML file per new commit"]
    end
    R1 & R2 & R3 -- fetch --> I3
    I3 -- writes --> Q0[("/var/db/ingress/message-queues/incoming<br/>handed from ingress to freshports")]

    subgraph FPUSER["freshports user"]
        A["compare-index-daily.sh / compare-index.sh<br/>cron.d, nightly: writes detail file, raises flag"]
        B["freshports.sh (daemon-freshports)<br/>loads next file in incoming"] --> C["check_for_jobs<br/>removes job_waiting, then runs job-waiting.pl"]
        C --> D["job-waiting.pl<br/>regular jobs, looped until no flags"]
        D --> Q{"Idle job flag up:<br/>commits in incoming?"}
        Q -- "yes: leave flag, raise job_waiting" --> B
        Q -- no --> E["refresh-stale-depends.sh<br/>removes its own flag first"]
        E --> F["Choose batch<br/>not tried recently, up to MAX (200)"]
        F --> K["sudo git-checkout.sh<br/>jail ports tree to the newest<br/>loaded commit on origin/main<br/>fails: stop, nightly run tries again"]
        K --> G["refresh-listed-ports.pl --yield-to incoming<br/>before each port: commit or OFFLINE? stop, exit 0"]
        G --> P{"Any port failed?<br/>dry-run ports-mgmt/pkg"}
        P -- "it fails too: record only<br/>the ports refreshed" --> S
        P -- "none failed, or it works" --> H["Update history<br/>ports started"]
        H --> R{"UNTIL_DONE=1, exit 0, ports left,<br/>and started > 0 or yielded?"}
        R -- "yes: raise own flag + job_waiting" --> B
        R -- no --> S["Stop; nightly run tries again"]
        A -.-> E
        PF["portscout_upstream.sh<br/>periodic, daily: fetches, raises flag"]
        Q -- no --> PL["portscout_upstream_load.sh<br/>batches of 100, see portscout-upstream.md"]
        PL -- "commit waiting: raise own flag + job_waiting" --> B
        PF -.-> PL
    end
    Q0 --> B

    subgraph FPJAIL["freshports jail (/jails/freshports)"]
        J1[("ports tree /usr/ports<br/>git working copy")]
    end
    subgraph IDXJAIL["index jail (/jails/index)"]
        X1[("ports tree /usr/ports<br/>own copy, kept in step")]
    end
    R3 -. "git checkout per commit" .-> J1
    K -- "fetch, checkout newest loaded commit" --> J1
    R3 -. "checkout at last processed commit" .-> X1

    A -- "sudo jexec index make index" --> X1
    G -- "RefreshFromFiles: sudo jexec freshports make" --> J1
```

### Finding the stale ports

`compare-index-daily.sh` runs from cron each night. `compare-index.sh` checks
out the commit FreshPorts last processed in the index jail's ports tree, runs
`make index` there (the index jail has perl; the freshports jail does not),
and compares the result with the database. Ports whose dependencies in the
database differ from the INDEX go to `stale-depends-detail.txt` in
`SPOOLINGDIR`: the port, a tab, and its stale dependencies. If that file is
not empty, `compare-index-daily.sh` raises `REFRESHSTALEDEPENDSFLAG` and
`JOBWAITINGFLAG`.

### Finding missing dependencies

The opposite case: a dependency which FreshPorts should have and does not.
When a new port is committed before a port it depends on, the dependency is
not in the database yet. FreshPorts records a sanity test failure and does not
save the dependency, and `compare-index.sh` does not notice.

`find-missing-depends.sh`, also run by `compare-index-daily.sh`, reads those
failures. It lists a port in `missing-depends-detail.txt` when the failure is
from the port's latest commit, the dependency exists now, and it is still not
saved. `refresh-stale-depends.sh` reads that list along with the others.

### Running between commits

`freshports.sh` loads the files in `incoming` one at a time, oldest first.
After each file, and every few seconds when there are none, it calls
`check_for_jobs`. If `job_waiting` exists, `check_for_jobs` removes it and
then runs `job-waiting.pl`. The order matters: a flag raised while
`job-waiting.pl` is running survives, and the next pass runs it again.

`job-waiting.pl` has two tables of jobs:

- **Regular jobs** (`%Jobs_freshports`) run in a loop until none of their
  flags is left. After five passes it reports that it "seems to be looping".
- **Idle jobs** (`%JobsIdle_freshports`: `refresh-stale-depends.sh`,
  `refresh-generated-pkg-messages.sh`, and two with their own pages,
  [`recheck-arch-depends.sh`](arch-depends.md) and
  [`portscout_upstream_load.sh`](portscout-upstream.md)) run after that loop, at most once each per run,
  and only when `incoming` is empty. If commits are waiting, the flag is left
  up and `job_waiting` is raised again, so the job runs once `freshports.sh`
  has loaded them. Because idle jobs sit outside the loop, a job that raises
  its own flag again does not trip the looping error.

### One batch

`refresh-stale-depends.sh`:

1. Removes its own flag first, so a flag raised while it runs is kept.
2. Picks the ports from the detail files that were not tried within
   `REFRESH_STALE_DEPENDS_RETRY_DAYS`. A port counts as tried when the history
   has each of its reasons (stale or missing dependencies, Mk/Uses commits)
   for it, looked up one at a time, so a list of reasons which only got shorter does
   not make the port new again. The first `REFRESH_STALE_DEPENDS_MAX` of them
   form the batch.
3. Checks the freshports jail's ports tree out at `origin/main`, with
   `sudo git-checkout.sh`, the script and sudo entry commit processing uses.
   This step is in `checkout-loaded-head.sh`, which `refresh-from-index.sh`
   uses too.
   Without this the refresh reads the tree as the last commit loaded left
   it. If that commit was on a quarterly branch, the batch would be given
   the quarterly branch's dependencies on head, and then not be tried again
   for `REFRESH_STALE_DEPENDS_RETRY_DAYS`. If the checkout fails, the run
   stops and does not raise its flag again; the nightly run tries again.
   Leaving the tree on head is harmless: the next commit loaded checks out
   its own hash.

   The fetch can bring in commits which are not in the database yet. The
   script then goes back to the newest commit on `origin/main` which is,
   and logs a second `checking … out at <hash>`. Otherwise a port could come
   to depend on a port only those commits add, and lose that dependency with
   nothing recording it. If the database cannot be asked, or has none of the
   last 1000 commits, the run stops, as when the checkout fails.
4. Runs `refresh-listed-ports.pl --depends --yield-to incoming` on the batch.
5. If any port failed, tries `ports-mgmt/pkg` in the same way, with
   `--dryrun`, to find out whether any port can be refreshed at all.
   `refresh-listed-ports.pl` exits 0 however many ports fail, so with the
   freshports jail stopped, or one of its scripts missing, a whole batch
   fails and looks like a normal run. If `ports-mgmt/pkg` fails too, only the
   ports which were refreshed are recorded as tried, an error is logged, and
   the run stops without raising its flag again. The nightly run tries again.
6. Records in `stale-depends-history.txt` every port that
   `refresh-listed-ports.pl` started on, and drops entries older than the
   retry period.
7. Raises its own flag and `JOBWAITINGFLAG` again only when all of these hold:
   - `REFRESH_STALE_DEPENDS_UNTIL_DONE` is 1
   - `refresh-listed-ports.pl` exited 0
   - untried ports are left
   - at least one port was started, or it stopped to let a commit through

   That condition stops a fault, such as the database being down, from
   rerunning the job every few seconds. The nightly run tries again.

### The per-port loop

```mermaid
flowchart TD
    A["Read next line<br/>skip blanks and comments"] --> Y{"--yield-to:<br/>DIR not empty, or OFFLINE?"}
    Y -- "yes: print 'yielding:'" --> F
    Y -- no --> B["Print working on 'port'<br/>(marks port as started)"]
    B --> V["Not category/port?<br/>warn, count failed, skip"]
    V --> C["Look up port in database<br/>not found: warn, skip"]
    C --> D["RefreshFromFiles<br/>reads Makefiles on disk"]
    D --> E["Save and commit<br/>one transaction per port"]
    E -- next --> A
    A -- done --> F["End of list<br/>log tally, exit 0"]
```

The yield check comes before the `working on` line, so a port skipped by a
yield is not recorded as tried. A yield is not a failure: the ports already
done are kept, and the exit status is 0. A commit waits at most for the port
in hand, about a second.

The `working on` line comes before any check on the port, so ports that are
malformed, not found, or fail to refresh are recorded as tried like the rest
(unless `ports-mgmt/pkg` fails too: see step 5 above).
They wait `REFRESH_STALE_DEPENDS_RETRY_DAYS` instead of filling every batch.

## Settings

In `config_defaults.sh`; override them in the host's config.

| Setting | Default | Meaning |
|---|---|---|
| `REFRESH_STALE_DEPENDS_MAX` | 200 | ports per batch; 0 refreshes nothing |
| `REFRESH_STALE_DEPENDS_UNTIL_DONE` | 1 | 1: carry on between commits until every stale port is tried; 0: one batch a night |
| `REFRESH_STALE_DEPENDS_RETRY_DAYS` | 30 | how long before an unchanged port is tried again |
| `REFRESHSTALEDEPENDSFLAG` | `${BASEDIR}/signals/refresh_stale_depends` | the job's flag |

## Known limits

- **The history depends on how the script is called.** `refresh-stale-depends.sh`
  finds the ports that were started, and whether it yielded, by matching
  `${SCRIPTDIR}/refresh-listed-ports.pl working on '` and
  `${SCRIPTDIR}/refresh-listed-ports.pl yielding:` against the output.
  Those lines start with `refresh-listed-ports.pl`'s `$0`. If the call path
  changes (a double slash, a relative path, a wrapper), nothing matches. The
  re-flag condition then stops it carrying on, so it cannot run away, but
  the history records nothing and the same ports fill every nightly batch.
- **A killed run can lose buffered output.** Ports whose `working on` lines
  were not yet written are not recorded, and are tried again next time.
- **An unreadable `incoming` counts as empty.** `job-waiting.pl` warns and runs
  the idle job anyway, which can hold commits up for one batch.
  `refresh-listed-ports.pl` warns once about an unreadable `--yield-to`
  directory and carries on without yielding.
- **Ports that never clear** (where the refresh and `make index` disagree)
  are tried once per `REFRESH_STALE_DEPENDS_RETRY_DAYS`, not every batch.

## Log messages

The routine messages are ignored by the logcheck rules in the Ansible
`logcheck` role (`sets/FreshPorts-Scripts/local-FreshPorts-Ingress`). These
are the messages that come from running between commits:

- `job-waiting.pl`: `… exists, but commits are waiting in …: refresh-stale-depends.sh runs once they are loaded`
- `refresh-stale-depends.sh`: `checking /jails/freshports/usr/ports out at origin/main`, and the same with a commit's hash
- `refresh-stale-depends.sh`: `N ports done; M left, for the next batch`
- `refresh-stale-depends.sh`: `gave way to commits after N ports; M left, to do once the commits are loaded`

The `could not raise …`, `FATAL: could not check … out at …` and
`FATAL: N ports failed, and so did ports-mgmt/pkg …` messages are errors and
are not ignored. Nor is `N ports failed; trying ports-mgmt/pkg …`, which
comes with any failed port.
