# Independent disproof for Stage 2

Reviewed 6b4d0b0917d0111722cfa81c53bd43e4a6cf8c9e.

**6 survived, 2 disproved, 0 vetoed.** Counts cover the eight audit.json findings. Preserve the full api-surface.before.txt contract, including both flake module aliases, agentsLib, option values, activation behavior and downstream paths. No source, test or workflow changes.

Static review through the GitHub API. Cloud provisioning failed with HTTP 429. No native checks or benchmarks were run.

## 1. Warnings can erase managed settings (survived)

validation.nix:81-105 checks path components but lines 121-169 omit warningsFile from the uniqueness check. With homeDir .probe and warningsFile .probe/settings.json, a valid existing settings.json passes preflight. default.nix:763-779 then removes it before the second parse at 334, which starts from {} at 303-304. An unrelated key is lost even with zero conflicts. The duplicate cases at tests/default.nix:306-322 miss this. Include the log in collision checks across all managed outputs, including extraTargets.

## 2. Backup names collide (survived)

Distinct sibling paths team/a and team__a pass directory checks. default.nix:743-751 forwards both unchanged. share.nix:241-245 maps both to team__a within one backup root. Lines 299-304 copy each note to the same destination before lines 336-338 discard the original. Timestamp suffixes separate runs only. Also protect _shared at 306-308. Preserve existing unambiguous names such as teamA__leaf and the shared history layout asserted at tests/default.nix:1330-1333. Leave old backups intact.

## 3. Nested history bypasses merging (survived)

options.nix:157-161 and validation.nix:94-96 accept logs/history.jsonl. default.nix:749 forwards it. With distinct records under logs in two profiles, share.nix:247-248 sees logs. Lines 273-293 move the first directory and skip existing files on the second copy. Neither reaches the JSONL branch at 305. The dry-run planner also compares a basename at 159. README.md:408 promises a merge and tests/pbt.py:431 uses only history.jsonl. Support nested paths in both modes and preserve exclusions. A basename restriction would break accepted configurations.

## 4. A silent failure passes the dry-run check (survived)

tests/default.nix:1444 enables errexit, but line 1501 runs test as the outer command. A silent exit 1 yields an empty argument and test -z succeeds. The earlier dry run at 1476 covers a different state before unsharing. Capture output in a standalone assignment under errexit and then assert emptiness.

## 5. FIFO observation depends on scheduling (survived)

tests/default.nix:1170-1201 checks for a leak without requiring a reader sighting. A slow start or a delayed scan can miss jq. default.nix:204 runs jq inside a command substitution pipeline, so the direct-child filter can also miss it. Synchronize on the FIFO opening and writing, verify the actual reader among descendants, then release the writer with bounded cleanup. Keep the static checks and final output assertion. Both children normally finish and are waited for. The kill is failure cleanup, so neither sleep is a timeout or cancellation victim. No timing gain assumed.

## 6. Target expansion has two implementations (disproved)

default.nix:59-68 and validation.nix:150-164 already use the same configDirsOf and instancesOf helpers. Both append extras in order. Activation needs strings for settings, links, checks and writes (82-84, 494-533). Validation needs source labels and extra indices for diagnostics (199-204). No divergent target or dead branch found. A new shared representation would add churn.

## 7. Sharing phases repeat the same configuration (survived)

Compared tests/default.nix:1208-1233 with 1237-1267 after removing only the exclude assignment. The bodies match byte for byte, including nested files and both profiles. Factor only the repeated mkHome input. Preserve separate script names, the repeated phase 1 calls and phase 2 transition at 1322-1364, and the phase 1 dry-run consumer at 1548-1591.

## 8. Option types already reject empty strings (disproved)

options.nix:112,204 reject empty strings when forced. Removing validation.nix:232,243 changes what gets forced. In tests/default.nix:452-461 the probe has no homeDir, sharing or extra targets. default.nix:48-50,79-84 therefore runs lib.any over an empty list without reading the key. The type test at 500-515 forces assertion booleans and agentsShare data, not every option or message. An unused type can similarly lack instance consumers of envVar. Keep both checks and validName.

## Supplemental leads

### 10wh.md - Hold for independent timing

Recomputed all ten A/B ratios. Nine exceed 1.5x and the second smallest is 4.8301x. merge.jq only calls drop_items on arrays and lib.nix:23-30 requires a list for without. Array subtraction fits those inputs. The fixed-order 1000 by 500 stress case exceeds the 0-3 removals in tests/pbt.py:98-99. No independent rerun or typical workload timing is available. baseline.json measures smoke runs only.

### ci-wins.md - Reject speculative workflow changes

ci.yml has one Linux matrix entry for master pushes and PRs. ci-macos.yml already limits scheduled and manual runs. The 115 seconds are hypothetical and no savings were measured. No action or lock changes needed.
