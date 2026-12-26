# Stage 1 audit

Full review of 15 Nix, jq and Python files including examples and both test files (5,404 lines), plus the Makefile and both workflows. All eight findings await independent review. No whole test that always passes, redundant wrapper, purely repetitive comment or dead legacy path identified.

Nix is unavailable. Native flakiness is unknown. Ten independent jq smoke runs passed all six operations and retained an unrelated null. The baseline records process wall times. Run each Python block from the repository root.

## 1. Warnings can erase managed settings

Bug in `default.nix:774-779, validation.nix:85,121-169`

Set warningsFile to .probe/settings.json with homeDir .probe and a merge target settings.json. The path passes relative validation and is absent from duplicate target checks. After preflight, activation removes the log before merge reads the target again. Unmanaged keys disappear. Reserve the log path in target validation.

## 2. Backup names collide

Bug in `share.nix:244-245,303`

Both team/a and team__a map to team__a. With note in discard and different contents in each profile, the second backup overwrites the first. The isolated reproduction below leaves only the second value. Use a reversible encoding and reserve _shared for shared history.

## 3. Nested history bypasses merging

Bug in `share.nix:247,305, validation.nix:95-100`

history.file accepts logs/history.jsonl. The loop compares only top-level basenames, so logs follows directory reconciliation and competing history files never reach the JSONL merge. Validate a basename or implement nested merging.

## 4. A silent failure passes the dry-run check

Test gap in `tests/default.nix:1501`

test -z checks stdout and masks the substitution exit status. A command that exits 1 with empty stdout passes. Assign output first under errexit, then check emptiness.

## 5. FIFO observation depends on scheduling

Fixed sleep in `tests/default.nix:1183-1186`

The writer waits 0.2 s and the observer waits 0.08 s concurrently. The scan can miss the reader without failing. Use readiness and release signals and require observation. The writer exits normally and is not a cancellation victim.

## 6. Target expansion has two implementations

Duplicate logic in `default.nix:59-68, validation.nix:150-164`

Both select config or instance directories and append extra targets. Share a target enumerator carrying source labels so validation covers exactly the paths activation writes.

## 7. Sharing phases repeat the same configuration

Duplicate fixture in `tests/default.nix:1207-1268`

Only share.exclude differs. Parameterize the fixture by exclusions while keeping both activation phases and their assertions.

## 8. Option types already reject empty strings

Redundant validation in `validation.nix:232,243, options.nix`

envVar uses strMatching with a mandatory initial character and mcp.key uses nonEmptyStr. Empty values fail type checking before these predicates can reject them. Keep the separate type name check.

## Merge smoke check

```python
import json, subprocess, time
ops = [dict(op=k,path=[k],**args) for k,args in [
    ("delete",{}),("force",dict(value=False)),("set_if_absent",dict(value=1)),
    ("migrate",dict(**{"from":0,"to":2})),("union",dict(items=[1,2,2])),
    ("without",dict(items=[2]))]]
cmd = ["jq","-c","--arg","target","test","--arg","label","test","--argjson","ops",json.dumps([ops]),"-f","merge.jq"]
data = b'{"delete":1,"migrate":0,"union":[1],"without":[2,3],"extra":null}'
for _ in range(10):
    start = time.perf_counter_ns()
    out = subprocess.check_output(cmd,input=data)
    print(time.perf_counter_ns()-start)
    assert json.loads(out)==dict(result=dict(force=False,set_if_absent=1,migrate=2,union=[1,2],without=[3],extra=None),warnings=[])
```

## Backup collision reproduction

```python
import tempfile, subprocess, os, json, textwrap
from pathlib import Path
body=Path("share.nix").read_text().split("text = ''\n")[1].split("\n    '';")[0]
body=textwrap.dedent(body).replace('${lib.escapeShellArg "${builtins.storeDir}/"}','/nix/store/').replace("'''","''").replace("''${","${")
with tempfile.TemporaryDirectory() as root:
    home=Path(root)
    dirs=["team/a","team__a"]
    for d in dirs:
        (home/d).mkdir(parents=True)
        (home/d/"note").write_text(d)
    spec=dict(reconcile=True,backupKeep=None,sharedDir="shared",profileDirs=dirs,unshareDirs=[],exclude=[],keepFirst=[],forceLinks=[],discard=["note"],history=dict(file="history.jsonl",sortKey=".timestamp"))
    cfg=home/"spec.json"
    cfg.write_text(json.dumps(spec))
    subprocess.run(["bash","-euo","pipefail","-c",body,"share",str(cfg)],env=dict(os.environ,HOME=root),check=True)
    notes=[p.read_text() for p in home.glob("shared.backup-*/*/note")]
    print(notes)
    assert notes==["team__a"]
```

The probe runs the embedded Bash body with local coreutils and jq, substitutes the store prefix and decodes Nix string escapes. Its assertion confirms the collision.
