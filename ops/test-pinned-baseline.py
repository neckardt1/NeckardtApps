"""Exercise the pinned release path inside test-db-release.sh's disposable Git and TLS fixture."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import time
from unittest.mock import patch


def shell(*args, data=None):
    return subprocess.check_output(args, input=data, text=True).strip()


def rejected(action, message):
    try:
        action()
    except runner.Stop as error:
        assert message in str(error), error
    else:
        raise AssertionError(f"Expected rejection: {message}")


sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("db_release", Path(__file__).with_name("db-release.py"))
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)

# Neither a real PostgreSQL message nor a forged code may disclose fixture tokens.
for stderr, expected in (
    (b"ERROR:  42501: fake-secret with row details", "; SQLSTATE 42501"),
    (b"ERROR:  TOKEN: fake-secret", ""),
    (b'pg_restore: error: ERROR: role "fake-secret" does not exist', "; missing role or extension"),
):
    result = subprocess.CompletedProcess([], 1, b"fake-secret", stderr)
    assert runner.failure("Fixture stage", result) == f"Fixture stage failed (exit 1{expected})"

box, base = sys.argv[1:3]
db = [*runner.docker_command(), "exec", "-i", "-u", "postgres", box, "psql", "-XqAtv", "ON_ERROR_STOP=1"]
state = Path(os.environ["NECKARDT_APPS_RUNNER_DIR"])
cfg = json.loads((state / "config.json").read_text())
assert cfg["host"] == "127.0.0.1" and cfg["user"] == "postgres"
assert not runner.uses_live_baseline(cfg)
direct = dict(cfg, host=f"db.{runner.LIVE_PROJECT}.supabase.co", port=5432)
assert runner.uses_live_baseline(direct)
pooler = dict(direct, host="example.pooler.supabase.com", user="operator." + runner.LIVE_PROJECT)
assert runner.uses_live_baseline(pooler)
assert not runner.uses_live_baseline(dict(pooler, user="operator.other"))
rejected(lambda: runner.uses_live_baseline(dict(pooler, port=6543)), "session endpoint")

history = "supabase_migrations.schema_migrations"
rows = [("20260101000001", "initial", ["select 1", "select 2"]),
        ("20260102000001", "fixture_hosted_only", ["select 3"])]
shell(*db, data=f"""truncate {history};
    insert into {history} values ('20260101000001','initial',array['select 1','select 2']),
    ('20260102000001','fixture_hosted_only',array['select 3']);""")
digest = hashlib.sha256()
for version, name, statements in rows:
    statement_hash = hashlib.sha256(json.dumps(statements).encode()).hexdigest()
    digest.update(f"{version}\t{name}\t{statement_hash}\n".encode())
tree = runner.git("ls-tree", "-z", f"{base}:{runner.MIGRATIONS}")
migrations = Path(runner.MIGRATIONS)
candidate = "20261129120000_fixture_note.sql"
(migrations / candidate).write_text("alter table public.fixture add column note text;\n")
source = Path(runner.FUNCTIONS) / "drill/index.ts"
source.write_text("export const value = 1;\n")
shell("git", "add", str(migrations / candidate), str(source))
shell("git", "commit", "-qm", "append fixture migration")
head = shell("git", "rev-parse", "HEAD")
shell("git", "update-ref", "refs/remotes/origin/main", head)
(state / "checks" / f"{base}.restore.sql").write_text("select count(*)=3 from public.fixture;")
(state / "checks" / f"{head}.smoke.sql").write_text("select count(note)=0 from public.fixture;")
receipt = state / f"{head}.edge.json"
evidence = dict(tree=shell("git", "rev-parse", f"{head}:{runner.FUNCTIONS}/drill"), version=1,
                ezbr_sha256="a" * 64, verify_jwt=True, passed_smoke="synthetic old-schema smoke")
record = dict(project=runner.LIVE_PROJECT, base=base, release=head, migration=candidate,
              apply_before=int(time.time()) + 3600, functions={"drill": evidence})
receipt.write_text(json.dumps(record))
args = argparse.Namespace(command="deploy", base=base, release=head, apply=False)

# Only this test process substitutes synthetic digests and selects its loopback fixture.
with patch.object(runner, "uses_live_baseline", lambda config: config == cfg), \
     patch.object(runner, "BASELINE_GIT_SHA256", hashlib.sha256(tree).hexdigest()), \
     patch.object(runner, "BASELINE_LEDGER_SHA256", digest.hexdigest()):
    def deploy():
        runner.release(args)

    def drift(change, undo, reason="differs from the pinned baseline"):
        backups = set(state.glob("*.dump"))
        shell(*db, data=change)
        try:
            rejected(deploy, reason)
            assert set(state.glob("*.dump")) == backups
        finally:
            shell(*db, data=undo)

    drift(f"update {history} set statements=array['select 1, select 2'] where name='initial'",
          f"update {history} set statements=array['select 1','select 2'] where name='initial'")
    drift(f"delete from {history} where name='fixture_hosted_only'",
          f"insert into {history} values ('20260102000001','fixture_hosted_only',array['select 3'])")
    drift(f"insert into {history} values ('20261129000000','unexpected',array['select 4'])",
          f"delete from {history} where name='unexpected'", "ledger count differs from Git")

    (migrations / "20260101000000_initial.sql").write_text("select 5;\n")
    shell("git", "commit", "-qam", "drift in synthetic Git prefix")
    bad = shell("git", "rev-parse", "HEAD")
    rejected(lambda: runner.verify_git_baseline(bad), "Git migration history")
    # The deploy commands still resolve their immutable base and head from the fixture main ref.

    # Exercise the runner's real staging and CLI dry run for a candidate supplied by the
    # operator. Stop at the very next step so those bytes can never be applied.
    if len(sys.argv) == 4:
        plan_file = Path(sys.argv[3])
        shell("git", "switch", "-q", "--detach", base)
        (migrations / plan_file.name).write_bytes(plan_file.read_bytes())
        shell("git", "add", str(migrations / plan_file.name))
        shell("git", "commit", "-qm", "candidate for planning only")
        plan_head = shell("git", "rev-parse", "HEAD")
        shell("git", "update-ref", "refs/remotes/origin/main", plan_head)
        (state / "checks" / f"{plan_head}.smoke.sql").write_text("select false;")
        args.release = plan_head
        with patch.object(runner, "backup", side_effect=runner.Stop("verified plan")) as checkpoint:
            rejected(deploy, "verified plan")
            checkpoint.assert_called_once()
        print(f"Dry run planned only {plan_file.name}; no candidate apply.", flush=True)
        args.release = head
        shell("git", "update-ref", "refs/remotes/origin/main", head)
        shell("git", "switch", "-q", "--detach", head)

    marker = subprocess.run(db, input=runner.HISTORY_MARKER, capture_output=True)
    assert marker.returncode != 0 and b"Historical migration must never execute" in marker.stderr
    deploy()
    assert shell(*db, data=f"select count(*) from {history}") == "2"
    args.apply = True
    # A different, individually valid receipt after rehearsal must stop the actual source apply.
    original_rehearse = runner.rehearse
    def change_deployment(*params):
        original_rehearse(*params)
        evidence["version"] += 1
        receipt.write_text(json.dumps(record))
    with patch.object(runner, "rehearse", change_deployment):
        rejected(deploy, "Edge evidence changed during rehearsal")
    # Also stop a stale fetched release at the same gate, without repeating the restore for this case.
    with patch.object(runner, "rehearse", lambda *_: shell("git", "update-ref", "refs/remotes/origin/main", base)):
        rejected(deploy, "exact fetched main tip")
    shell("git", "update-ref", "refs/remotes/origin/main", head)
    assert shell(*db, data=f"select count(*) from {history}") == "2"
    deploy()
    assert shell(*db, data=f"select string_agg(name,',' order by version) from {history}") == \
        "initial,fixture_hosted_only,fixture_note"

    args.base = head
    args.apply = False
    drift(f"update {history} set statements=array['select 1'] where name='fixture_note'",
          f"update {history} set statements=array['alter table public.fixture add column note text'] "
          "where name='fixture_note'", "migration ledger differs from Git at " + candidate)

print("Pinned baseline accepted the fixture and rejected historical and unexpected changes.")
