#!/usr/bin/env python3
"""Fixed-seed property-based tests for nix-agents runtime scripts."""

import json
import os
import random
import shutil
import stat
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path


SEED = int(os.environ.get("NIX_AGENTS_PBT_SEED", "20261222"))
MERGE_JSON = os.environ["AGENTS_MERGE_JSON"]
MERGE_TOML = os.environ["AGENTS_MERGE_TOML"]
RESOLVE_TOKENS = os.environ["AGENTS_RESOLVE_TOKENS"]
SHARE_BIN = os.environ["AGENTS_SHARE"]


def fail(prop: str, trial: int, counterexample: object, detail: str) -> None:
    sys.stderr.write(
        f"PBT FAILURE in {prop} (seed={SEED}, trial={trial}): {detail}\n"
        f"Minimal counterexample:\n{json.dumps(counterexample, indent=2, sort_keys=True)}\n"
    )
    sys.exit(1)


def shrink_list(items: list, predicate) -> list:
    current = list(items)
    changed = True
    while changed and len(current) > 1:
        changed = False
        for i in range(len(current)):
            candidate = current[:i] + current[i + 1 :]
            if candidate and predicate(candidate):
                current = candidate
                changed = True
                break
    return current


def random_scalar(rng: random.Random, allow_null: bool = True):
    choices = ["str", "int", "bool"]
    if allow_null:
        choices.append("null")
    kind = rng.choice(choices)
    if kind == "str":
        return rng.choice(["alpha", "beta", "", "with spaces", 'quote"val', "a__b"])
    if kind == "int":
        return rng.randint(-50, 50)
    if kind == "bool":
        return rng.choice([True, False])
    return None


def random_value(rng: random.Random, depth: int = 0, allow_null: bool = True):
    if depth >= 2 or rng.random() < 0.65:
        return random_scalar(rng, allow_null=allow_null)
    if rng.random() < 0.4:
        # TOML arrays must be homogeneous in strict TOML 1.0 encoders, so keep typed lists for TOML.
        if not allow_null:
            return [rng.randint(0, 10) for _ in range(rng.randint(0, 3))]
        return [random_scalar(rng, allow_null=allow_null) for _ in range(rng.randint(0, 3))]
    keys = rng.sample(["x", "y", "z", "sub"], k=rng.randint(0, 3))
    return {k: random_value(rng, depth + 1, allow_null=allow_null) for k in keys}


def random_ops(rng: random.Random, limit: int, allow_null: bool = True) -> list[dict]:
    # The module flattens one attribute set, so no operation path equals or contains another.
    ops: list[dict] = []
    for _ in range(rng.randint(1, limit)):
        op = random_op(rng, allow_null)
        path = op["path"]
        if all(path[: len(o["path"])] != o["path"][: len(path)] for o in ops):
            ops.append(op)
    return ops


def random_op(rng: random.Random, allow_null: bool = True) -> dict:
    top = rng.choice(["m1", "m2", "m3"])
    if rng.random() < 0.45:
        path = [top]
    else:
        path = [top, rng.choice(["a", "b", "c"])]
    kind = rng.choice(["force", "delete", "set_if_absent", "migrate", "union", "without"])
    if not allow_null and kind == "delete":
        kind = "force"
    if kind == "force":
        val = {} if (allow_null and rng.random() < 0.2) else random_value(rng, 1, allow_null)
        return {"op": "force", "path": path, "value": val}
    if kind == "delete":
        return {"op": "delete", "path": path}
    if kind == "set_if_absent":
        return {"op": kind, "path": path, "value": random_value(rng, 1, allow_null)}
    if kind in ("union", "without"):
        return {"op": kind, "path": path, "items": [rng.randint(0, 5) for _ in range(rng.randint(0, 3))]}
    from_val = None if allow_null and rng.random() < 0.5 else random_scalar(rng, allow_null)
    to_val = random_scalar(rng, allow_null=allow_null)
    return {"op": "migrate", "path": path, "from": from_val, "to": to_val}


def run_merge_case(
    fmt: str,
    initial_doc: dict,
    ops: list[dict],
    initial_mode: int,
) -> tuple[bool, str]:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        target = root / (f"config.{fmt}")
        ops_file = root / "ops.json"
        warn_file = root / "warnings.log"
        ops_file.write_text(json.dumps(ops), encoding="utf-8")

        if fmt == "json":
            target.write_text(json.dumps(initial_doc), encoding="utf-8")
            script = MERGE_JSON
        else:
            # Bootstrap initial TOML through an initial force merge on an empty file.
            init_ops = root / "init-ops.json"
            init_ops.write_text(
                json.dumps([{"op": "force", "path": [k], "value": v} for k, v in initial_doc.items()]),
                encoding="utf-8",
            )
            script = MERGE_TOML
            res0 = subprocess.run(
                [script, str(target), str(init_ops), "pbt", str(warn_file), "0", ""],
                capture_output=True,
                text=True,
                env={**os.environ, "HOME": tmp},
            )
            if res0.returncode != 0:
                return False, f"initial TOML write failed: {res0.stderr}"
            if not target.exists():
                target.write_text("", encoding="utf-8")

        os.chmod(target, initial_mode)

        before = snapshot_tree(root)
        dry = subprocess.run(
            [script, str(target), str(ops_file), "pbt", str(warn_file), "0", ""],
            capture_output=True,
            text=True,
            env={**os.environ, "HOME": tmp, "DRY_RUN": "1"},
        )
        if dry.returncode != 0:
            return False, f"dry run failed: {dry.stderr}"
        if snapshot_tree(root) != before:
            return False, "dry run changed files"

        res1 = subprocess.run(
            [script, str(target), str(ops_file), "pbt", str(warn_file), "0", ""],
            capture_output=True,
            text=True,
            env={**os.environ, "HOME": tmp},
        )
        if res1.returncode != 0:
            return False, f"first merge failed: {res1.stderr}"

        st1 = target.stat()
        mode1 = stat.S_IMODE(st1.st_mode)
        if mode1 != initial_mode:
            return False, f"expected mode {oct(initial_mode)}, got {oct(mode1)}"

        doc1 = (
            json.loads(target.read_text(encoding="utf-8"))
            if fmt == "json"
            else tomllib.loads(target.read_text(encoding="utf-8"))
        )

        # Disjoint unmanaged keys must remain untouched.
        touched_tops = {op["path"][0] for op in ops}
        for key, val in initial_doc.items():
            if key not in touched_tops:
                if key not in doc1 or doc1[key] != val:
                    return False, f"unmanaged key {key!r} changed from {val!r} to {doc1.get(key)!r}"

        res2 = subprocess.run(
            [script, str(target), str(ops_file), "pbt", str(warn_file), "0", ""],
            capture_output=True,
            text=True,
            env={**os.environ, "HOME": tmp},
        )
        if res2.returncode != 0:
            return False, f"second merge failed: {res2.stderr}"

        st2 = target.stat()
        doc2 = (
            json.loads(target.read_text(encoding="utf-8"))
            if fmt == "json"
            else tomllib.loads(target.read_text(encoding="utf-8"))
        )
        if doc2 != doc1:
            return False, f"non-idempotent merge: run1={doc1!r}, run2={doc2!r}"
        if (st2.st_ino, st2.st_mtime_ns) != (st1.st_ino, st1.st_mtime_ns):
            return False, "unchanged second merge rewrote target inode or mtime"

    return True, ""


def test_merge_properties(rng: random.Random) -> None:
    for trial in range(12):
        doc = {
            f"unmanaged_{i}": random_value(rng, 0, allow_null=True)
            for i in range(rng.randint(1, 3))
        }
        for k in rng.sample(["m1", "m2", "m3"], k=rng.randint(0, 3)):
            doc[k] = random_value(rng, 0, allow_null=True)
        ops = random_ops(rng, 8, allow_null=True)
        mode = rng.choice([0o600, 0o644])
        ok, err = run_merge_case("json", doc, ops, mode)
        if not ok:
            shrunk = shrink_list(ops, lambda cand: not run_merge_case("json", doc, cand, mode)[0])
            _, shrunk_err = run_merge_case("json", doc, shrunk, mode)
            fail("json-merge", trial, {"doc": doc, "ops": shrunk, "mode": oct(mode)}, shrunk_err or err)

    for trial in range(10):
        doc = {
            f"unmanaged_{i}": random_value(rng, 0, allow_null=False)
            for i in range(rng.randint(1, 2))
        }
        for k in rng.sample(["m1", "m2", "m3"], k=rng.randint(0, 2)):
            doc[k] = random_value(rng, 0, allow_null=False)
        ops = random_ops(rng, 6, allow_null=False)
        mode = rng.choice([0o600, 0o644])
        ok, err = run_merge_case("toml", doc, ops, mode)
        if not ok:
            shrunk = shrink_list(ops, lambda cand: not run_merge_case("toml", doc, cand, mode)[0])
            _, shrunk_err = run_merge_case("toml", doc, shrunk, mode)
            fail("toml-merge", trial, {"doc": doc, "ops": shrunk, "mode": oct(mode)}, shrunk_err or err)


def test_token_properties(rng: random.Random) -> None:
    alphabet = ['a', 'Z', '0', '_', '-', '"', '\\', '$', "'", "__"]
    ws_Pool = ["", " ", "\n", " \t\r\n"]

    for trial in range(15):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp) / "home dir"
            home.mkdir()
            trap_file = home / "unlisted_secret"
            trap_secret = "ORACLE_TRAP_SECRET_DO_NOT_READ"
            trap_file.write_text(trap_secret, encoding="utf-8")

            specs = []
            servers = {}
            expected_tokens: dict[str, str | None] = {}

            dir_variants = [
                ("~/.config/sub dir", home / ".config/sub dir"),
                ("~/tok__dir/nested__one", home / "tok__dir/nested__one"),
                (str(home / "abs'dir $lit"), home / "abs'dir $lit"),
            ]

            count = rng.randint(1, 3)
            for idx in range(count):
                raw_dir, real_dir = dir_variants[idx]
                real_dir.mkdir(parents=True, exist_ok=True)
                fname = f"key__{idx} file"
                raw_path = f"{raw_dir}/{fname}"
                real_path = real_dir / fname
                placeholder = f"__NIX_AGENTS_BEARER_TOKEN_FILE__:{raw_path}__"
                specs.append({"path": raw_path, "placeholder": placeholder})

                state = rng.choice(["valid", "valid", "empty", "missing"])
                srv_name = f"srv_{idx}"
                extra_headers = {"X-Keep": "1"} if rng.random() < 0.5 else {}
                servers[srv_name] = {
                    "url": f"https://example.com/{idx}",
                    "headers": {
                        **extra_headers,
                        "Authorization": f"Bearer {placeholder}",
                    },
                }

                if state == "valid":
                    core = "".join(rng.choice(alphabet) for _ in range(rng.randint(4, 18)))
                    raw_content = rng.choice(ws_Pool) + core + rng.choice(ws_Pool)
                    real_path.write_text(raw_content, encoding="utf-8")
                    expected_tokens[srv_name] = core
                elif state == "empty":
                    real_path.write_text("  \t\r\n ", encoding="utf-8")
                    expected_tokens[srv_name] = None
                else:
                    expected_tokens[srv_name] = None

            # Sort specs longest path first, matching default.nix tokenSpecsFor.
            specs.sort(key=lambda s: len(s["path"]), reverse=True)
            token_map = Path(tmp) / "tokens.json"
            token_map.write_text(json.dumps(specs), encoding="utf-8")

            payload = {
                "unmanaged_probe": f"Bearer __NIX_AGENTS_BEARER_TOKEN_FILE__:{trap_file}__",
                "empty_obj": {},
                "mcpServers": servers,
            }

            res = subprocess.run(
                [RESOLVE_TOKENS, str(token_map)],
                input=json.dumps(payload),
                capture_output=True,
                text=True,
                env={**os.environ, "HOME": str(home)},
            )
            if res.returncode != 0:
                fail("token-resolve", trial, {"specs": specs, "expected": expected_tokens}, res.stderr)

            if trap_secret in res.stdout:
                fail("token-resolve", trial, {"specs": specs}, "unlisted token file was read (oracle leak)")

            out = json.loads(res.stdout)
            if out.get("empty_obj") != {}:
                fail("token-resolve", trial, {"out": out}, "empty_obj was not preserved")

            for srv_name, exp in expected_tokens.items():
                got_srv = out["mcpServers"][srv_name]
                got_headers = got_srv.get("headers", {})
                if exp is not None:
                    if got_headers.get("Authorization") != f"Bearer {exp}":
                        fail(
                            "token-resolve",
                            trial,
                            {"server": srv_name, "expected": exp, "got": got_headers},
                            "resolved token mismatch",
                        )
                else:
                    if "Authorization" in got_headers:
                        fail(
                            "token-resolve",
                            trial,
                            {"server": srv_name, "got": got_headers},
                            "unresolved Authorization header was not removed",
                        )
                    for s in specs:
                        if s["placeholder"] in json.dumps(got_srv):
                            fail("token-resolve", trial, {"server": srv_name}, "placeholder leaked")


def snapshot_tree(root: Path) -> dict[str, dict]:
    snap: dict[str, dict] = {}
    if not root.exists() and not root.is_symlink():
        return snap
    entries = [root] + sorted(root.rglob("*"), key=lambda p: str(p))
    for p in entries:
        rel = "." if p == root else str(p.relative_to(root))
        if p.is_symlink():
            snap[rel] = {"type": "symlink", "target": os.readlink(p)}
        elif p.is_dir():
            snap[rel] = {"type": "dir", "mode": stat.S_IMODE(p.lstat().st_mode)}
        elif p.is_file():
            snap[rel] = {
                "type": "file",
                "mode": stat.S_IMODE(p.lstat().st_mode),
                "data": p.read_bytes().decode("utf-8", errors="replace"),
            }
    return snap


def test_share_fixed_point(rng: random.Random) -> None:
    for trial in range(20):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            outside = home / "outside"
            outside.mkdir()
            ext_target = outside / "external-note.md"
            ext_target.write_text("external", encoding="utf-8")

            shared_rel = ".agents/.probe"
            profile_rels = [".agents/.probe.one", ".agents/.probe.two"]
            shared = home / shared_rel
            shared.mkdir(parents=True)
            for rel in profile_rels:
                (home / rel).mkdir(parents=True)

            # Populate shared and profile dirs with random mix of files, dirs, history, symlinks.
            if rng.random() < 0.6:
                (shared / "history.jsonl").write_text(
                    '{"timestamp": 5, "msg": "shared"}',
                    encoding="utf-8",
                )

            for idx, rel in enumerate(profile_rels):
                p = home / rel
                if rng.random() < 0.7:
                    lines = [
                        json.dumps({"timestamp": idx * 10 + 1, "msg": f"p{idx}"}),
                        "CORRUPTED_JSONL_LINE{{{",
                        "[1, 2]",
                    ]
                    (p / "history.jsonl").write_text("\n".join(lines), encoding="utf-8")
                if rng.random() < 0.7:
                    f = p / "note.txt"
                    f.write_text(f"note-{idx}", encoding="utf-8")
                    os.chmod(f, rng.choice([0o600, 0o644]))
                    mtime = 1_700_000_000 + rng.randint(0, 1000)
                    os.utime(f, (mtime, mtime))
                if rng.random() < 0.6:
                    (p / "state.sqlite").write_text(f"db-{idx}", encoding="utf-8")
                if rng.random() < 0.6:
                    (p / "discard.json").write_text(f"drop-{idx}", encoding="utf-8")
                if rng.random() < 0.7:
                    sub = p / "sessions"
                    sub.mkdir()
                    (sub / "common.txt").write_text(f"from-{idx}", encoding="utf-8")
                    (sub / f"only-{idx}.txt").write_text("ok", encoding="utf-8")
                if rng.random() < 0.7:
                    priv = p / "auth.json"
                    if rng.random() < 0.4:
                        shared_auth = shared / "legacy-auth.json"
                        shared_auth.write_text("secret-auth", encoding="utf-8")
                        os.chmod(shared_auth, 0o600)
                        os.symlink(shared_auth, priv)
                    else:
                        priv.write_text(f"auth-{idx}", encoding="utf-8")
                        os.chmod(priv, 0o600)
                if idx == 0:
                    os.symlink(ext_target, p / "external-link.md")

            spec = {
                "reconcile": True,
                "backupKeep": None,
                "unshareDirs": [],
                "sharedDir": shared_rel,
                "profileDirs": profile_rels,
                "exclude": ["auth.json"],
                "forceLinks": ["settings.json", "config/mcp.json"],
                "discard": ["discard.json"],
                "history": {"file": "history.jsonl", "sortKey": ".timestamp"},
                "keepFirst": ["*.sqlite"],
            }
            cfg_path = home / "share-spec.json"
            cfg_path.write_text(json.dumps(spec), encoding="utf-8")

            env = {**os.environ, "HOME": str(home)}
            merges_history = any((home / rel / "history.jsonl").exists() for rel in profile_rels)
            before = snapshot_tree(home)
            dry = subprocess.run(
                [SHARE_BIN, str(cfg_path)], capture_output=True, text=True, env={**env, "DRY_RUN": "1"}
            )
            if dry.returncode != 0:
                fail("share-dry-run", trial, {"spec": spec}, f"dry run failed: {dry.stderr}")
            if snapshot_tree(home) != before:
                fail("share-dry-run", trial, {"spec": spec}, "dry run changed files")

            r1 = subprocess.run([SHARE_BIN, str(cfg_path)], capture_output=True, text=True, env=env)
            if r1.returncode != 0:
                fail("share-fixed-point", trial, {"spec": spec}, f"run 1 failed: {r1.stderr}")

            backups1 = sorted(str(p.name) for p in (home / ".agents").glob(".probe.backup-*"))
            for bname in backups1:
                bmode = stat.S_IMODE((home / ".agents" / bname).lstat().st_mode)
                if bmode != 0o700:
                    fail("share-fixed-point", trial, {"backup": bname, "mode": oct(bmode)}, "backup not 0700")

            # Merging an instance history tightens the mode; a history only the shared
            # directory has stays untouched.
            if merges_history:
                hmode = stat.S_IMODE((shared / "history.jsonl").lstat().st_mode)
                if hmode != 0o600:
                    fail("share-fixed-point", trial, {"history_mode": oct(hmode)}, "history.jsonl not 0600")

            ext_link = home / profile_rels[0] / "external-link.md"
            if not ext_link.is_symlink() or Path(os.readlink(ext_link)) != ext_target:
                fail("share-fixed-point", trial, {}, "external symlink was overwritten")

            snap1 = {
                rel: snapshot_tree(home / rel)
                for rel in [shared_rel, *profile_rels]
            }

            r2 = subprocess.run([SHARE_BIN, str(cfg_path)], capture_output=True, text=True, env=env)
            if r2.returncode != 0:
                fail("share-fixed-point", trial, {"spec": spec}, f"run 2 failed: {r2.stderr}")

            dry2 = subprocess.run(
                [SHARE_BIN, str(cfg_path)], capture_output=True, text=True, env={**env, "DRY_RUN": "1"}
            )
            if dry2.returncode != 0 or dry2.stdout:
                fail("share-dry-run", trial, {"stdout": dry2.stdout}, "dry run after reconciling reports changes")

            backups2 = sorted(str(p.name) for p in (home / ".agents").glob(".probe.backup-*"))
            snap2 = {
                rel: snapshot_tree(home / rel)
                for rel in [shared_rel, *profile_rels]
            }

            if backups2 != backups1:
                fail(
                    "share-fixed-point",
                    trial,
                    {"backups1": backups1, "backups2": backups2},
                    "second run created additional backup directories",
                )
            if snap2 != snap1:
                fail(
                    "share-fixed-point",
                    trial,
                    {"snap1": snap1, "snap2": snap2},
                    "tree state changed on second run (not a fixed point)",
                )


def main() -> None:
    rng = random.Random(SEED)
    test_merge_properties(rng)
    test_token_properties(rng)
    test_share_fixed_point(rng)
    print(f"pbt ok (seed={SEED})")


if __name__ == "__main__":
    main()
