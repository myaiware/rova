# Releasing

A release is a `vMAJOR.MINOR.PATCH` tag on main. Pushing the tag runs the [release workflow](../.github/workflows/release.yml): it builds `Rova_<version>_aarch64.dmg` with the client libraries inside, checks it and puts it in a draft release with the MySQL source and the notes that [`scripts/release_notes.sh`](../scripts/release_notes.sh) writes

## Release notes

The notes open with `docs/releases/<version>.md` when the release has one, a few lines written by hand on what is new. Then come the pull requests since the previous tag under What's Changed, oldest first, one line each as GitHub writes its generated notes, for example `* feat: open tables in tabs of their own by @untilu29 in https://github.com/myaiware/rova/pull/11`. Then the disk image with its SHA-256, the client libraries the app carries and the link to the full changelog

A squash merge makes the pull request title the subject, so write the title for someone who uses Rova: what changed, without a full stop, for example `feat: open tables in tabs of their own`

## Steps

1. Open a pull request `chore: release X.Y.Z` that sets `project(Rova VERSION X.Y.Z ...)` in CMakeLists.txt, updates the README where the release changes it and adds `docs/releases/X.Y.Z.md` when the release deserves a summary. The notes leave this commit out
2. Preview the notes with `scripts/release_notes.sh vX.Y.Z`, which covers HEAD until the tag exists. A manual run of the release workflow on this branch shows them in its summary too
3. Merge the pull request, wait until CI passes on main, then tag the merge commit with an annotated tag like v0.1.0 and push only the tag:

   ```sh
   git switch main && git pull --ff-only
   git tag -a vX.Y.Z -m "Rova X.Y.Z"
   git push origin vX.Y.Z
   ```

4. The workflow stops when the tag does not match the version in CMakeLists.txt. Otherwise it creates the draft release `Rova vX.Y.Z` with the notes, the disk image and `mysql-<version>.tar.gz`
5. Read the draft on GitHub, open the image from it once, then publish the release. Rerunning the workflow while the release is a draft replaces the image and writes the notes again, which drops edits made on GitHub. It never changes a published release: a fix goes out as a new patch release
