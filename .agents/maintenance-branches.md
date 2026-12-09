# Maintenance Branches

`dev` carries the next minor line (currently 0.2.0). Every shipped minor line `X.Y` keeps a `release/X.Y` branch
(today `release/0.1`) for hotfixes and micro-releases `X.Y.Z`. Tags `vX.Y.Z` live on that branch, so `v0.1.1` is
reachable from `release/0.1` and not from `dev`.

## What Goes Where

| Change | Lands on | Then |
| --- | --- | --- |
| Bug fix, security fix, platform-compatibility fix (a new OS release, a vendor ROM) | `dev` first | cherry-pick to every supported `release/X.Y` |
| Small self-contained improvement the user asked for in the patch line | `dev` first | cherry-pick, only when the owner of the release says so |
| New feature, redesign, schema or protocol change, dependency or Flutter upgrade | `dev` only | never backported |
| Release prepare commit, notes, summary of a patch release | `release/X.Y` | port notes and summary back to `dev` |

Supported lines: the latest released minor line only, unless the user names another. A fix that needs a feature to
exist is not a backport; ask before widening it.

## Fix Order

1. Fix on `dev`, one Conventional Commit per issue, owned tests included. The `dev` commit is the reference.
2. Cherry-pick onto `release/X.Y` with `git cherry-pick -x <hash>` in a worktree of that branch, one commit per fix.
   `-x` records the source hash, which is how a later audit finds what a patch line still misses.
3. A fix that does not apply cleanly is re-implemented against the branch's code, not forced: the line may differ in
   files `dev` has since rewritten. Say so in the body: `Backport of <hash>; <what differs>`.
4. Run the checks that cover the touched area on the release branch itself, never from the `dev` result. Tests that
   do not exist on the line are ported with the fix.
5. A fix made only on `release/X.Y` (the code no longer exists on `dev`) says so in its commit body.

Fixes target issues: put the issue number in the commit body (`Fixes #N`) and milestone the issue `vX.Y.Z`. Keep the
milestone of the line (`v0.1.2`) apart from the `dev` milestone (`v0.2.0`); a fix in both lines belongs to the patch
milestone and is mentioned in the next minor's notes only when the user can still observe a difference.

## Releasing From A Maintenance Branch

Everything in `.agents/skills/release/SKILL.md` applies with the branch changed:

- Run `tool/release.sh prepare stable` and `tool/release.sh tag --push` on `release/X.Y`, in a clean worktree, never on
  `dev`. The notes range starts at the previous tag of the same line (`v0.1.1`), which is reachable there.
- The patch version is bumped on the branch only. `dev` keeps its own version; never merge `release/X.Y` into `dev`.
- After the tag, port the authored files to `dev` in one commit `docs(release): add vX.Y.Z notes`:
  `release_notes/<tag>.md`, `release_summaries/<tag>.json` and the regenerated `CHANGELOG.md`
  (`dart run tool/changelog.dart changelog`). Without it `dev` cannot render its own history of the line.
  Never port the `pubspec.yaml` bump.
- Release-branch-only commits (`chore(release)`, notes corrections, CI fixes for the branch) are ported to `dev`
  when `dev` has the same file; otherwise they stay on the branch.
- The `nix-pin` job commits `nix/release.nix` to the default branch. After a patch tag, check that this pins the
  newest stable tag and that the commit does not drag a downgrade into the `dev` pin; fix by hand with
  `dart run tool/nix_release.dart bump --version <tag>` if it did.
- The updater reads the latest stable release, so a patch of an older line must never be published as `latest`
  once a newer minor is stable: publish it with `--latest=false` and say so to the user first.

## Keeping The Lines In Step

- `git cherry -v release/X.Y dev` and the `(cherry picked from commit ...)` lines show what a line misses; run the
  first before preparing a patch release and list the gap to the user.
- A release branch is not rebased and not squashed once pushed. The `dev` rule of one commit per feature still holds
  for each backported fix.
- When a minor line stops being supported, archive its branch (keep the tag) and delete it from the supported list
  here.
- Pushes and pull requests targeting `dev` or `release/X.Y` run the full checks in the public repository. Get a green
  result on the target line itself before tagging; the pre-push hook only analyzes code (see [Verify](commands.md#verify)).
- For installable packages without a tag or release, run `build` on the target line with `build_packages=true`.
  A failed check does not cancel packaging, but those artifacts are for testing, not for publication.
