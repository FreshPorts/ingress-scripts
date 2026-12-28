# Dependencies which come with a changed option

Some ports need another port only when one of their options is changed from
its default. `mail/exim` needs `databases/postgresql18-client` only with its
`PGSQL` option on. FreshPorts lists such ports under "This port is required
by", as "Only with non-default options" (FreshPorts/freshports#15).

`port_dependencies_options` holds them. Default dependencies are in
`port_dependencies`.

| Part | Role |
|---|---|
| `Jail/scripts/make-option-depends.sh` | asks make for a port's dependencies, once per option, with that option changed |
| `GetOptionDepends()`, `update_option_depends()` in `port.pm` | run that on every refresh of a port, and save the result |
| `port_dependencies_options.pm` | works out what each option adds, and writes only the rows which changed |
| `set-option-depends.pl` | does the same for every port on head, or some of them, without refreshing them; used once per host, to fill the table |

## When the rows go stale

A port's rows are written only when the port is refreshed. Nothing goes back
to check them:

- `compare-index.sh` compares the database with the ports INDEX, which holds
  only default dependencies.
- `recheck-arch-depends.sh` covers only [default dependencies on other
  architectures](arch-depends.md).

So when a default version changes, a port which uses it only through an option
keeps its old rows until something else refreshes it.

This is left alone on purpose. It was measured in December 2026, on every
fifth port in the tree, before writing a job to go through them all:

| Period | Ports whose rows changed | Left stale |
|---|---:|---:|
| 10 September to 7 December 2026 | 71 | 1 |
| 7 to 28 December 2026 | 32 | 1 |

Nearly all of those ports had a commit of their own, which refreshed them. A
job would take about two hours of make for each pass, to correct a few rows.

The exception is a new default for PostgreSQL or MySQL, which many ports use
only through an option: about 100 ports each. After one of those, refresh
those ports by hand, as below.

## After a default version changes

This example is for PostgreSQL moving on from 18. Wait until FreshPorts has
loaded the commit which changes the default.

1. List the ports with rows for the old version. Use the host's own database
   name, and add `-h` and `-U` if it needs them:

   ```sh
   psql -At -c "
     SELECT DISTINCT substr(PORT.pathname, length('/ports/head/') + 1)
       FROM port_dependencies_options PDO
       JOIN ports            P       ON P.id               = PDO.port_id
       JOIN element          E       ON E.id               = P.element_id
       JOIN element_pathname PORT    ON PORT.element_id    = P.element_id
       JOIN ports            D       ON D.id               = PDO.port_id_dependent_upon
       JOIN element_pathname DEPENDS ON DEPENDS.element_id = D.element_id
      WHERE E.status = 'A'
        AND PORT.pathname    LIKE '/ports/head/%'
        AND DEPENDS.pathname LIKE '/ports/head/databases/postgresql18-%'
      ORDER BY 1" -d freshports.org > /tmp/option-depends.txt
   ```

   For MySQL, use `databases/mysql84-%`, or whichever version was the default.

2. Stop commit processing. It uses the same ports tree as the refresh:

   ```sh
   sudo service ingress stop
   sudo service freshports stop
   ```

3. Put the ports tree on head. The last commit loaded may have left it on a
   quarterly branch:

   ```sh
   sudo git -C /jails/freshports/usr/ports fetch
   sudo git -C /jails/freshports/usr/ports checkout origin/main
   ```

4. Refresh the ports, from the directory which holds these scripts. The dry
   run writes nothing:

   ```sh
   sudo -u freshports ./refresh-listed-ports.pl --depends --dryrun /tmp/option-depends.txt
   sudo -u freshports ./refresh-listed-ports.pl --depends /tmp/option-depends.txt
   ```

   The script exits 0 even when ports fail, so read the tally at the end.

5. Start commit processing again. The next commit checks out its own hash, so
   the tree can stay on head:

   ```sh
   sudo service freshports start
   sudo service ingress start
   ```

6. Run the query from step 1 again. The ports still listed should be those
   which ask for the old version by name, and those whose refresh failed.

The pages of the ports involved, and of the ports they depend on, are cleared
from the cache by the triggers on `port_dependencies_options`.
