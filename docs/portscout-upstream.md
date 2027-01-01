# Newer upstream versions, from portscout

Portscout looks for newer upstream versions of every port. FreshPorts fetches
its results once a day and keeps the ones which apply in `port_upstream`, for
the port page (FreshPorts/freshports#626).

Fetching and loading are separate. Fetching can take many tries, so it runs
from periodic, where nothing waits for it. Loading writes to the database and
clears cached pages, so it is an *idle job*: it runs between commits, and gives
way when one arrives.

| Part | Role |
|---|---|
| `daily/236.fp_portscout_upstream` (freshports-periodics) | runs `portscout_upstream.sh` once a day |
| `portscout_upstream.sh` | fetches the file, then raises `PORTSCOUTUPSTREAMFLAG` and `JOBWAITINGFLAG` |
| `job-waiting.pl` | runs the load once no commit is waiting |
| `portscout_upstream_load.sh` | runs `portscout_upstream.pl`, and raises the flags again if it gave way |
| `portscout_upstream.pl` | compares the file with the database, and saves what differs, 100 ports at a time |

```mermaid
flowchart TD
    subgraph PERIODIC["periodic daily, as freshports"]
        A["portscout_upstream.sh<br/>fetch .portscout.json.new, up to 60 tries"] --> FL["raise portscout_upstream<br/>and job_waiting"]
    end

    subgraph DAEMON["freshports.sh (daemon-freshports): one thing at a time"]
        B["Load next commit<br/>in incoming"] --> C["job-waiting.pl<br/>regular jobs first"]
        C --> Q{"portscout_upstream flag up:<br/>commits in incoming?"}
        Q -- "yes: leave flag, raise job_waiting" --> B
        Q -- no --> L["portscout_upstream_load.sh<br/>removes its own flag first"]
        L --> D["portscout_upstream.pl<br/>compare the file with ports_active<br/>and port_upstream"]
        D --> Y{"Commit waiting,<br/>or OFFLINE?"}
        Y -- "no, changes left" --> T["One transaction, 100 ports:<br/>port_upstream, cache_clearing_ports,<br/>NOTIFY port_updated"]
        T --> Y
        Y -- "yes: print 'yielding:', exit 0,<br/>raise own flag + job_waiting" --> B
        Y -- "no changes left" --> S["Keep the file as portscout.json"]
        D -- "file refused, or an error" --> X["Log an error, flag stays down;<br/>tomorrow's run tries again"]
    end

    FL -.-> B
```

The same check is made while comparing, before each run of `pkg version -t`.

## The table: port_upstream

One row for each port with a newer version upstream, and none for the rest. The
rules for which ports get a row are at the top of `portscout_upstream.pl`.

| Column | Meaning | Shown on the port page |
|---|---|---|
| `port_id` | the port; at most one row each | |
| `port_version` | `ports.version` when the row was written | no, but see below |
| `newver` | the newer version found upstream | yes |
| `newurl` | the newer distfile | no |
| `maintainer` | the maintainer, in lower case | in the link to their portscout page |
| `discovered` | when portscout first found `newver` | yes, the day only, in UTC |
| `checked` | when portscout last looked upstream | no |

The website (`LoadUpstream()` in `classes/ports.php`) uses a row only while
`port_version` is still the port's version. Once a commit changes the version,
the row is no longer shown, without waiting for the next load to remove it. A
commit which changes only `PORTREVISION` does not affect it.

A change to `port_version`, `newver`, `maintainer` or `discovered` clears the
port's cached pages. A change to only `newurl` or `checked` does not, so those
two must not be shown. `checked` changes on nearly every row every day, which is
most of what a load writes.

## Carrying on after giving way

Nothing records where a run stopped. Each run compares the file with
`port_upstream` again, so what was saved no longer differs and only the rest is
left. It also reads `ports_active` again, and so sees the versions which the
commits brought in.

## Why it is not run straight from periodic

It was, until January 2027. On 2026-12-31 it ran while a commit to four PHP
ports (1ed5624fc039) was being loaded. Both insert into `cache_clearing_ports`,
each waited for a row the other held, and PostgreSQL ended the commit's
transaction: `deadlock detected`. The commit was in the database but none of
its ports were refreshed.

## To run it now

As the freshports user, to fetch and then load:

    cd /usr/local/libexec/freshports && ./portscout_upstream.sh

To load the last file again without fetching:

    touch /var/db/freshports/signals/portscout_upstream /var/db/freshports/signals/job_waiting
