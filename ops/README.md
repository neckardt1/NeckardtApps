# Database releases

**One-time setup.** Through a pinned SSH connection to the dedicated release VPS, use the existing VPS owner login (`ubuntu`) and a mode-0700 state directory outside every worktree. Install the trusted runner, Python 3.11+, Git, PostgreSQL 17 clients and Supabase CLI 2.75.0. Prepare the local digest-pinned PostgreSQL 17 rehearsal image, database settings and two read-only checks described below. Pass disposable verification on the same setup before exporting hosted data.

Fetch trusted `origin/main`, confirm the exact reviewed main tip and deployed base, and serialize database deployment writers. Verify backup coverage and the required CI, reviews and approvals under the [PR skill](../.agents/skills/pr/SKILL.md). Run from the trusted operator checkout:

```sh
ops/db-release.py deploy <deployed-sha> <reviewed-main-sha> --apply
```

1. Check the source ledger and dry-run plan, then dump PostgreSQL to a private VPS-local archive and verify its checksum.
2. Restore the archive into a fresh local PostgreSQL instance with networking disabled.
3. Check the restored baseline and apply the exact appended migration locally.
4. Verify the local ledger and smoke check.
5. Recheck the Live Beta ledger and plan, apply the same migration, then verify the live ledger and smoke check.

The runner stops if any step fails. If Live Beta was touched, inspect the ledger and affected objects before retrying. A source restore requires a separate operator decision. After a host crash, check for leftover `neckardt-rehearsal-*` containers. Releases with changes to Edge Functions, Supabase config or historical migrations stop before backup.

## Setup reference

- Set `NECKARDT_APPS_RUNNER_DIR` to the private state directory. Store `root.crt` (the verified CA) and `config.json` there. Configure `host`, `port`, `database`, `user`, `passfile` (absolute path) and `image` (local PostgreSQL image digest). Use the verified session endpoint and point `passfile` at the owner’s existing VPS-local mode-0600 `~/.pgpass`. The runner verifies the TLS certificate and hostname.
- Use the operator's rootless Docker engine with `export DOCKER_HOST="unix:///run/user/$(id -u)/docker.sock"`. An existing restricted system Docker installation can use the default socket. Limit release access to the authorized VPS owner session. Keep the socket, credentials and backups private to that login and out of public PR jobs. The rehearsal image must support the PostgreSQL 17 entrypoint, PostgreSQL as PID 1, and the source roles, locale and extensions. For Live Beta, use the official Supabase PostgreSQL 17.12 image by local digest and set `"supabase_rehearsal": true` in `config.json`.
- Put operator-reviewed queries in `checks/<base-sha>.restore.sql` and `checks/<release-sha>.smoke.sql`. Each must return exactly one boolean. Keep customer values out of query text.
- Keep mode-0600 dumps on the VPS in the mode-0700 state directory. For this dedicated VPS, host-local storage with operator-only access is sufficient. Schedule operator-owned daily cleanup of runner dumps older than seven days under `runner.lock`. Backups cover ordinary database rows, including Auth rows, definitions, ACLs, ownership, sequences and large objects. Check extension-managed data separately. Role definitions, tablespaces, platform secrets, external files and Storage object bytes require separate recovery arrangements.

Run `ops/test-db-release.sh postgres:17` to test with a disposable TLS source and isolated restore. Pass the pending SQL file as a second argument to also verify that the pinned CLI plans that file alone against the pinned baseline. For diagnostics, `backup <deployed-sha>` makes only a backup and `rehearse <deployed-sha> <candidate-sha>` stops after local verification.

Before merge, the deploy operator can run `ops/db-release.py rehearse-candidate <deployed-sha> <candidate-sha>` from the trusted checkout. After exact review and explicit authorization for the selected archive, create a mode-0600 `<candidate-sha>.rehearsal.json` in private state with `base`, `migration` (one SQL filename), `archive` (existing runner archive basename) and `sha256` (verified archive digest). The runner needs the same read-only checks and fetched main. It reads candidate SQL from Git without checking it out and uses the existing archive in isolation.
