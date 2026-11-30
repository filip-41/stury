# test runner

`stury-test` (`test/runner`, run by `make check|lint|test|gate`) builds a list of jobs, skips the ones whose stamp
matches, and runs the rest in a pool of slots.

## Deep-stack tests

A test named `*_in_one_mib` runs on a one-MiB stack and is built on its own: at `-o:none` and `-o:speed`, with only that
test selected. A single-module `-o:speed` build takes minutes and several GiB for a large test package, so keep these
tests in a package of their own, `<dir>/test/deep`, next to `<dir>/test`. The runner treats it as a test package (host
tests, deadlines, vet) and builds only its small import closure for the deep jobs. A `*_in_one_mib` test left in
`<dir>/test` still works and makes that whole package build at `-o:speed`.

A `speed` deep job takes `DEEP_SPEED_SLOTS` slots (`targets.py`), so a runner builds one at a time.

## x86 tiers

`TIER_SPECS` in `targets.py` lists the packages with tiered kernels. Each runs under every tier (`t0`, `t1`, `auto`) at
`minimal` and `speed`. `x86_test_names` limits those runs to the tests that reach a tiered kernel, `package.proc` per
name. A package that sets none runs its whole suite per tier. `test_tier_names.py` fails when a listed name no longer
exists.

## Sanitizers

`--needs-threads` keeps the test packages whose import closure uses `core:thread`, `core:sync*`, `stury:host` or a
`Runner`. `--changed-since REF` keeps the packages whose closure holds a file changed since `REF` (a change under
`test/runner/` keeps all). Given both, the selection is their union: pull requests run TSan on that union, the nightly
run on every package.

## Shards

`test` and `gate` take `--shard K/N`. Jobs are sorted by cost and each goes to the least loaded shard, so shard K
holds the same jobs on every machine. Costs come from `test/runner/costs.json`, else the estimate of the job's kind.
`stury-test costs` rewrites the file from the local timings (`.git/stury-stamps/seconds.json`). In `ci.yml`, raise N and
add the K entries to the `shard` key of the matrix where a leg's jobs grow.

## Stamps

A stamp is the empty file `<job>.<key>.stamp` in `.git/stury-stamps`, so worktrees at different sources hold their own
stamps of one job side by side, and worktrees at the same sources share them. A key hashes the transitive sources,
loaded files, compiler and runner; each file is read and hashed once per run, however many jobs reach it. After a run
the store drops stamps that last passed over 30 days ago, all but the newest 8 per job, and stamps of the old
one-file-per-job layout.
