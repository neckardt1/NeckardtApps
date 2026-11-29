# Database release runner

Run `ops/db-release.py` from the trusted operator checkout. The runner handles appended SQL migrations. Releases that change Edge Functions, Supabase config or historical migrations stop before backup. Pages and Edge Functions retain their existing release procedures.

## Operator setup

Use a dedicated Linux service account with a private backup directory on encrypted storage, Python 3.11+, Git, PostgreSQL 17 clients, Supabase CLI 2.75.0 and a local Docker engine. Keep the service account, its Docker socket, backups and database credentials inaccessible to general agents and public PR jobs. The operator installs and reviews the runner separately from any candidate checkout. Fetch the trusted origin's main ref immediately before a release. Serialize all database deployment writers, including connector deployments, for the duration of the run.

Set `NECKARDT_APPS_RUNNER_DIR` to an operator-owned directory with mode 0700 outside every worktree. Put the database CA in `root.crt`. Put the connection settings in `config.json` using the following shape. Substitute private settings on the operator host only.

```json
{
  "host": "db.example.invalid",
  "port": 5432,
  "database": "postgres",
  "user": "database-operator",
  "passfile": "/private/operator/.pgpass",
  "image": "postgres@sha256:<locally available image digest>"
}
```

Use the verified session endpoint and a mode-0600 password file owned by the account. The database clients read it. The runner forces TLS certificate and hostname verification. The image must use the PostgreSQL 17 entrypoint convention, run PostgreSQL as PID 1, and supply matching roles, locale, extensions and database binaries. Rehearsal creates an empty database from template0 and restores ownership and grants. It stops on missing prerequisites. A stock image suffices for the synthetic test.

Write two operator-reviewed, read-only SQL queries in the private directory. Each must return exactly one boolean. `checks/<base-sha>.restore.sql` checks restored data invariants for the affected tables. `checks/<release-sha>.smoke.sql` verifies the changed behavior after migration in Rehearsal and again after a source apply. For example, check a known aggregate and its associated constraint or privileges. Keep customer values out of the query text.

## Commands

```sh
ops/db-release.py backup <deployed-sha>
ops/db-release.py rehearse <deployed-sha> <candidate-sha>
ops/db-release.py deploy <deployed-sha> <reviewed-main-sha>
ops/db-release.py deploy <deployed-sha> <reviewed-main-sha> --apply
```

Every run checks the source ledger against the deployed commit.

For the NeckardtApps project's verified direct or session-pooler endpoint, the runner pins two historical prefixes through version `20261128214746`. The 25 Git files at migration tree `7874fb45ab7db6d985b1cde4e15b8fb2904eca6e` and the 31 hosted rows have separately reviewed identities.

The Git pin covers names, modes and blobs. The hosted pin covers ordered versions, names and statement arrays. Historical hosted filenames are represented in the temporary CLI project by SQL that raises an error if executed. The runner rechecks the ledger at restore and apply. A changed prefix stops the release before the affected step. Every later migration must match Git by version, name and SQL, and every dry run must propose exactly the new files. Other endpoints use the full Git ledger. See the constants in the trusted runner for both digests. An operator lock prevents overlapping runs in the same private directory.

Backup uses a consistent whole-database, custom-format dump. It reads the archive end to end before publishing the file and its SHA-256 in the run output. The archive includes ordinary local table rows, definitions, ownership, ACLs, sequence state and large objects. PostgreSQL selectively dumps extension-owned table data according to the extension’s configuration. Verify affected extension data coverage separately. Role definitions, tablespaces, platform secrets, external files and Storage object bytes need separate recovery arrangements. The runner rejects foreign tables and standbys. Retain these private archives under the operator's backup policy. The existing private Drive row snapshots have a separate format and retention policy.

Rehearsal requires a release from the trusted main history. It checks the CLI dry run against the exact appended Git filenames, takes a fresh backup, checks its checksum and restores it into a new network-isolated PostgreSQL container. The container receives only the archive stream, verified migration plan, CLI binary and private checks. The operator's home and backup directory are never mounted. Rehearsal checks the baseline data, applies the exact candidate blobs, compares the resulting ledger and runs the release smoke query. It removes the container and volumes on exit. After a host crash or forced kill the operator must check for a leftover `neckardt-rehearsal-*` container before continuing.

Deploy defaults to a dry run. The operator checks required CI, reviews, backup scope and any destructive-change approval per the [PR skill](../.agents/skills/pr/SKILL.md) before selecting `--apply`. Apply requires the exact local `origin/main` tip and repeats the fresh backup and rehearsal. Immediately before writing it rechecks the source ledger and dry run. A failure stops further steps. If a write was attempted, the runner reports which candidate files have ledger entries when it can read the source. Inspect actual objects and data before deciding on recovery, including when an interrupted migration has no ledger row. A source restore is a separate operator decision.

## Disposable verification

Put the documented CLI and PostgreSQL clients on PATH, pull a PostgreSQL 17 image and run the following command from the repository. The test creates a synthetic TLS source on a temporary loopback port, calls all three operator commands, verifies source writes occur only during explicit apply, and exercises failure paths. Its temporary database, private files and containers are removed on exit.

```sh
ops/test-db-release.sh postgres:17
```

To verify a specific pending migration, supply its SQL file as a second argument. The test checks the pinned CLI plans that file alone and stops before backup or execution of that candidate.
