# Traces — agent workflow

Project notes (architecture, build, conventions) are in `CLAUDE.md`. Read it first.

## When a change is done

1. **Build and check it** (build order and tests are in `CLAUDE.md`).
2. **Commit it** on the current branch, with a short message saying what changed. Don't push, except as part of the Mac release.
3. **Release the Mac app**: signed, notarized and published as a new GitHub release. See below.

## Release the Mac app

The user wants every finished change released for the Mac, without being asked each time. This is standing permission to push
`main` and publish the release:

```bash
git status --short   # must be empty: the script only warns, and would ship uncommitted changes
SKIP_IOS=1 scripts/deploy.sh "What changed, in a line or two for users"
```

It has SelfStore build `Traces-Mac`, sign it with Developer ID and notarize it, publishes `Traces.dmg` and `Traces.zip` as a
GitHub release, then commits and pushes `docs/latest.json`, which the website and the app's updater read. Without `SKIP_IOS=1`
it also builds the iPhone app and commits its `.ipa`. If `engine/` or `crates/` changed, run `make engine` / `make core` first
(or add `FULL=1`): the script reuses the ones already built.

- Release from `main` only. On another branch, finish and commit there, then ask the user about merging; release after the merge.
- Other agents may be working in this checkout. If `git status` shows changes that aren't yours, don't commit, stash or
  discard them, and don't release over them: say the release is waiting on them.
- Skip it, and say so, when nothing in the Mac app changed (docs, website or iPhone-only work), when SelfStore isn't running,
  or when the build or checks fail. Never publish an ad hoc or un-notarized build.
- One release per finished task, not per commit. It takes several minutes: run it in the background and wait for it.
- Don't set `ALLOW_UNNOTARIZED=1`.
- When it's done, give the user the version, build number and release link.
