# Newer upstream versions, from portscout

Portscout looks for newer upstream versions of every port. FreshPorts fetches
its results once a day and keeps the ones which apply in `port_upstream`, for
the port page (FreshPorts/freshports#626).

Fetching and loading are separate. Fetching can take many tries, so it has its
own cron job, where nothing waits for it. Loading writes to the database and
clears cached pages, so it is an *idle job*: it runs between commits, and gives
way when one arrives.

| Part | Role |
|---|---|
| `/usr/local/etc/cron.d/freshports-portscout` (from Ansible) | runs `portscout_upstream.sh` once a day, at 03:17 UTC |
| `portscout_upstream.sh` | fetches the file, then raises `PORTSCOUTUPSTREAMFLAG` and `JOBWAITINGFLAG` |
| `job-waiting.pl` | runs the load once no commit is waiting |
| `portscout_upstream_load.sh` | runs `portscout_upstream.pl`, and raises the flags again if it gave way; pings watchgoose when the load is done |
| `portscout_upstream.pl` | compares the file with the database, and saves what differs, 100 ports at a time |

```mermaid
flowchart TD
    subgraph CRON["cron.d, daily, as freshports"]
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

### One port, from start to finish

When portscout says there is a newer version upstream, we record that in
`port_upstream`. Ports with nothing newer have no row. An example, for a port at
version 2.4:

| Event | Row in `port_upstream` | Port page | Cache needs clearing? |
|---|---|---|---|
| Nothing newer upstream | none | no note | no |
| portscout finds 2.5, and we load its file | inserted: `port_version` 2.4, `newver` 2.5 | "upstream: 2.5" | yes, by the load |
| Next day, still 2.5 | refreshed: only `checked` changes | same | no, nothing shown has changed |
| 2.6 comes out | updated: `newver` 2.6 | "upstream: 2.6" | yes, by the load |
| A commit updates the port to 2.6 | not touched, still 2.4 and 2.6 | no note | yes, by the commit |
| Next load | deleted | no note | yes, by the load |

Comparing portscout's new data with `port_upstream` is what takes the time,
mostly in running `pkg version -t` once for each port not already compared.
Each row which is added or removed, or changes in a way the page shows, means
that port's cache must be cleared, by adding the port to `cache_clearing_ports`.
Loading a commit adds ports to that table too. Running the load and the commits
one at a time, never together, is what avoids the deadlock described below.

## Carrying on after giving way

Processing about 4200 rows (on average) takes about 6 minutes. In order to not
delay commit processing, the load process postpones itself when it sees a commit
is ready to process.

Nothing records where a run stopped. Each run compares the file with
`port_upstream` again, so what was saved no longer differs and only the rest is
left. It also reads `ports_active` again, and so sees the versions which the
commits brought in.

### How long a commit waits

FreshPorts checks for new commits every three minutes, but the load does not
wait for that. It looks in the queue, `incoming`, as it works. If a commit is
already there, the load does not start. Otherwise, the wait depends on what the
load is doing when the commit arrives:

| The load is | Looks for commits | The commit waits for |
|---|---|---|
| reading the file, `ports_active` and `port_upstream` | not until it is done | the rest of the reading, a few seconds |
| comparing | before each run of `pkg version -t` | one run, under 0.1 seconds |
| saving | before each batch | the batch of 100 in hand |
| pinging watchgoose, at the very end | no | the ping: 3 tries of 10 seconds at worst |

For example, the load starts at 00:00 and a commit arrives right away. The load
finishes reading, sees the commit before its first comparison, and stops, a few
seconds after it started. The commit is loaded, with any others waiting, and
then the load starts again from the top.

Stopping while saving keeps the batches already saved. Stopping while comparing
keeps nothing, so the comparing must fit between two commits. Ports whose
versions have not changed since the last load are not compared again, which
leaves about 350 to 850 on a normal day: 70 seconds or so at most. If
`port_upstream` is empty, all 4,350 or so are compared. That could take 6
minutes, and the load keeps starting again until there is a gap that long.

These figures are estimates, from the logs of the version before this one,
November and December 2026.

## Why it is not run from periodic

Fetching and loading both were, until January 2027. On 2026-12-31 the load ran
while a commit to four PHP ports (1ed5624fc039) was being loaded. Both insert into `cache_clearing_ports`,
each waited for a row the other held, and PostgreSQL ended the commit's
transaction: `deadlock detected`. The commit was in the database but none of
its ports were refreshed.

The fetch left periodic for another reason: periodic runs its scripts one at a
time, so those after it waited for up to 60 tries. Keep
`fp_portscout_upstream_enable="NO"` in `periodic.conf.local`, or it is fetched
twice.

## To run it now

As the freshports user, to fetch and then load:

    cd /usr/local/libexec/freshports && ./portscout_upstream.sh

To load the last file again without fetching:

    touch /var/db/freshports/signals/portscout_upstream /var/db/freshports/signals/job_waiting
