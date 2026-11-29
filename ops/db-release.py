#!/usr/bin/env python3
"""Private operator entry point for NeckardtApps database releases."""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
from urllib.parse import quote
from uuid import uuid4

MIGRATIONS = "apps/backend/supabase/migrations"
CLI_VERSION = "2.75.0"
DOCKER = ["docker", "--host=unix:///var/run/docker.sock"]
SANDBOX_URL = "postgresql://postgres@127.0.0.1:5432/rehearsal"
LEDGER = """select json_build_array(version, name, statements)
from supabase_migrations.schema_migrations order by version"""


class Stop(Exception):
    pass


def require(ok, message):
    if not ok:
        raise Stop(message)


def run(stage, args, *, env=None, stdin=None, output=subprocess.PIPE, cwd=None):
    # Child diagnostics can contain SQL, connection details or restored records.
    result = subprocess.run(args, stdin=stdin or subprocess.DEVNULL, stdout=output,
                            stderr=subprocess.PIPE, env=env, cwd=cwd)
    require(result.returncode == 0, f"{stage} failed (exit {result.returncode})")
    return result.stdout or b""


def git(*args):
    return run("Git release lookup", ["git", *args])


def migration_files(sha):
    names = git("ls-tree", "--name-only", sha + ":" + MIGRATIONS).decode().splitlines()
    files = {}
    for name in names:
        require(re.fullmatch(r"[0-9]{14}_[a-z0-9_]+\.sql", name), "Unexpected migration filename")
        require(all(old[:14] != name[:14] for old in files), "Duplicate migration version")
        files[name] = git("cat-file", "blob", f"{sha}:{MIGRATIONS}/{name}")
    return files


def matches_sql(sql, statements):
    if not isinstance(statements, list) or not statements:
        return False
    rest = sql.strip()
    for i, statement in enumerate(statements):
        if not isinstance(statement, str) or not statement.strip():
            return False
        token = statement.strip()
        if not rest.startswith(token):
            return False
        rest = rest[len(token):].lstrip()
        if not token.endswith(";"):
            if rest.startswith(";"):
                rest = rest[1:].lstrip()
            elif i < len(statements) - 1:
                return False
    return not rest


def query(label, prefix, url, sql, env=None):
    return run(label, [*prefix, "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1",
                       "-d", url, "-c", sql], env=env).decode().strip()


def ledger(label, prefix, url, files, env=None):
    rows = query(label + " ledger read", prefix, url, LEDGER, env).splitlines()
    require(len(rows) == len(files), label + " migration ledger count differs from Git")
    for row, (filename, sql) in zip(rows, files.items()):
        version, name, statements = json.loads(row)
        require(filename == f"{version}_{name}.sql" and matches_sql(sql.decode(), statements),
                label + " migration ledger differs from Git at " + filename)


def push(label, cmd, url, pending, env=None, *, apply=False):
    args = [*cmd, "db", "push", "--db-url", url, "--yes"]
    if apply:
        run(label + " migration apply", args, env=env)
        return
    result = subprocess.run([*args, "--dry-run"], stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env)
    require(result.returncode == 0, label + " CLI dry run failed")
    lines = result.stdout.decode().splitlines()
    planned = [s.strip()[2:] for s in lines if s.strip().startswith("• ")]
    require(planned == pending and (planned or "Remote database is up to date." in lines),
            label + " CLI dry run differs from exact release")


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def backup(state, base, url, env):
    # Publish only after pg_dump finishes and the archive can be read.
    with tempfile.TemporaryDirectory(dir=state) as stage:
        dump = Path(stage) / "database.dump"
        run("Source pg_dump", ["pg_dump", "--no-password", "--format=custom",
                              "--file", dump, "--dbname", url], env=env)
        run("Archive read", ["pg_restore", "--file=/dev/null", dump])
        digest = sha256(dump)
        dest = state / f"{base}-{uuid4().hex}.dump"
        dump.rename(dest)
        print(f"Backup {dest.name} sha256 {digest}", flush=True)
        return dest, digest


@contextmanager
def sandbox(image):
    require(re.fullmatch(r"(?:[\w./:-]+@)?sha256:[0-9a-f]{64}", image),
            "Rehearsal needs a locally available, digest-pinned PostgreSQL image")
    name = "neckardt-rehearsal-" + uuid4().hex
    run("Create isolated Rehearsal", [*DOCKER, "create", "--pull=never", "--name", name,
        "--network=none", "--log-driver=none", "--tmpfs", "/var/lib/postgresql/data",
        "-e", "PGDATA=/var/lib/postgresql/data", "-e", "POSTGRES_HOST_AUTH_METHOD=trust", image])
    prefix = [*DOCKER, "exec", "-i", "--user", "postgres", name]
    try:
        run("Start Rehearsal", [*DOCKER, "start", name])
        # The official entrypoint starts a temporary server during initialization.
        run("Wait for Rehearsal", [*prefix, "sh", "-ec",
            'i=0; until [ "$(cat /proc/1/comm)" = postgres ] && pg_isready -q; '
            'do i=$((i+1)); [ "$i" -lt 90 ]; sleep 1; done'])
        run("Create empty Rehearsal database", [*prefix, "createdb", "-T", "template0", "rehearsal"])
        yield name, prefix
    finally:
        run("Remove isolated Rehearsal", [*DOCKER, "rm", "-fv", name])


def check_sql(label, prefix, url, check, env=None):
    if prefix:
        prefix = [*prefix, "env", "PGOPTIONS=-c default_transaction_read_only=on"]
    else:
        env = {**env, "PGOPTIONS": "-c default_transaction_read_only=on"}
    require(query(label, prefix, url, check, env) == "t", label + " did not return true")


def release(args):
    repo = Path(git("rev-parse", "--show-toplevel").decode().strip())
    state = Path(os.environ["NECKARDT_APPS_RUNNER_DIR"]).resolve(strict=True)
    require(state.is_dir() and state.stat().st_uid == os.getuid() and
            state.stat().st_mode & 0o077 == 0 and not state.is_relative_to(repo),
            "Use an operator-owned private directory outside the checkout")
    with (state / "runner.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        execute(args, state)


def execute(args, state):
    base = args.base
    head = getattr(args, "release", base)
    for sha in (base, head):
        require(re.fullmatch("[0-9a-f]{40}", sha), "Supply full lowercase commit SHAs")
    git("merge-base", "--is-ancestor", base, head)
    git("merge-base", "--is-ancestor", head, "refs/remotes/origin/main")
    if args.command == "deploy":
        require(git("rev-parse", "refs/remotes/origin/main").decode().strip() == head,
                "Deploy requires the exact fetched main tip")

    before, after = migration_files(base), migration_files(head)
    require(list(after.items())[:len(before)] == list(before.items()), "Historical migrations changed")
    changed = git("diff", "--name-only", base, head, "--", "apps/backend/supabase").decode().splitlines()
    pending = list(after)[len(before):]
    require(set(changed) == {f"{MIGRATIONS}/{name}" for name in pending},
            "Release contains Supabase changes outside appended SQL migrations")

    cfg = json.loads((state / "config.json").read_text())
    host = cfg["host"]
    require(re.fullmatch(r"[a-zA-Z0-9.-]+", host), "Expected a single DNS host")
    url = "postgresql://{}@{}:{}/{}".format(quote(cfg["user"], safe=""), host,
                                           int(cfg["port"]), quote(cfg["database"], safe=""))
    env = {k: os.environ[k] for k in ("HOME", "PATH", "LANG") if k in os.environ}
    env.update(PGSSLMODE="verify-full", PGSSLROOTCERT=str(state / "root.crt"),
               PGCONNECT_TIMEOUT="10", PGPASSFILE=cfg["passfile"], NO_COLOR="1")
    print(f"{args.command} base {base} release {head}", flush=True)
    ledger("Source", [], url, before, env)
    require(query("Source backup coverage", [], url,
                  "select not pg_is_in_recovery() and not exists (select from pg_foreign_table)", env) == "t",
            "Backup requires a primary database without foreign tables")
    if args.command == "backup":
        backup(state, base, url, env)
        return

    cli = shutil.which("supabase")
    require(cli and run("CLI version", [cli, "--version"], env=env).decode().strip() == CLI_VERSION,
            "Install the documented Supabase CLI version")
    restore_check = (state / "checks" / (base + ".restore.sql")).read_text()
    smoke = (state / "checks" / (head + ".smoke.sql")).read_text()
    with tempfile.TemporaryDirectory(dir=state) as stage:
        project = Path(stage) / "project"
        migrations = project / "supabase/migrations"
        migrations.mkdir(parents=True)
        for name, sql in after.items():
            (migrations / name).write_bytes(sql)
        source_cli = [cli, "--workdir", str(project)]
        push("Source", source_cli, url, pending, env)
        dump, digest = backup(state, base, url, env)
        with sandbox(cfg["image"]) as (name, prefix):
            require(sha256(dump) == digest, "Backup checksum changed before restore")
            with dump.open("rb") as stream:
                run("Rehearsal restore", [*prefix, "pg_restore", "--exit-on-error",
                    "--single-transaction", "--dbname=rehearsal"], stdin=stream)
            ledger("Restored", prefix, "rehearsal", before)
            check_sql("Restored data check", prefix, "rehearsal", restore_check)
            run("Copy CLI", [*DOCKER, "cp", cli, name + ":/tmp/supabase"])
            run("Set CLI execute mode", [*DOCKER, "exec", name, "chmod", "0555", "/tmp/supabase"])
            # Transfer only Git blobs to the container.
            run("Create Rehearsal migration directory", [*prefix, "mkdir", "-p", "/tmp/project/supabase/migrations"])
            for filename in after:
                with (migrations / filename).open("rb") as stream:
                    run("Copy migration", [*prefix, "sh", "-c", 'cat > "$1"', "copy",
                        "/tmp/project/supabase/migrations/" + filename], stdin=stream)
            rehearsal_cli = [*prefix, "env", "PGSSLMODE=disable", "NO_COLOR=1",
                             "/tmp/supabase", "--workdir", "/tmp/project"]
            push("Rehearsal", rehearsal_cli, SANDBOX_URL, pending)
            push("Rehearsal", rehearsal_cli, SANDBOX_URL, pending, apply=True)
            ledger("Rehearsal", prefix, "rehearsal", after)
            check_sql("Rehearsal release smoke", prefix, "rehearsal", smoke)
        print("Rehearsal restored, migrated and smoke-tested.", flush=True)

        if args.command == "deploy" and args.apply:
            ledger("Pre-apply source", [], url, before, env)
            push("Pre-apply source", source_cli, url, pending, env)
            print("Applying rehearsed migrations to source: " + ", ".join(pending), flush=True)
            try:
                push("Source", source_cli, url, pending, env, apply=True)
                ledger("Post-apply source", [], url, after, env)
                check_sql("Source release smoke", [], url, smoke, env)
            except Stop as failure:
                # Report only known Git versions. A missing ledger row cannot rule out partial SQL.
                try:
                    applied = query("Post-failure source inspection", [], url,
                                    "select version from supabase_migrations.schema_migrations", env).splitlines()
                except Stop:
                    raise Stop(f"{failure}; source ledger unavailable, apply outcome uncertain") from None
                print("Recorded release files: " + ", ".join(n for n in pending if n[:14] in applied),
                      file=sys.stderr)
                raise
            print("Source release ledger and smoke verified.")
        else:
            print("Source dry run passed. Source migrations applied: 0.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for command in ("backup", "rehearse", "deploy"):
        sub = commands.add_parser(command)
        sub.add_argument("base", help="deployed Git commit")
        if command != "backup":
            sub.add_argument("release", help="exact candidate Git commit")
        if command == "deploy":
            sub.add_argument("--apply", action="store_true", help="apply after a fresh successful rehearsal")
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit("Stopped: terminated; inspect current state."))
    try:
        release(parser.parse_args())
    except Stop as error:
        sys.exit(f"Stopped: {error}.")
    except BlockingIOError:
        sys.exit("Stopped: another operator run holds the lock.")
    except (OSError, ValueError, KeyError, TypeError):
        sys.exit("Stopped: check operator files, tool availability and permissions.")


if __name__ == "__main__":
    main()
