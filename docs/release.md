# How to make a release

For the person who sets the tag. GitHub builds, signs and publishes; it cannot start a virtual machine and nobody looks at the
result there. Steps 2 and 3 cover that gap. Do them in this order, on a Mac with Apple silicon.

## 1. Name the version

| File | What to change |
|---|---|
| `project.yml` | `MARKETING_VERSION`, such as `"0.14.4"` |
| `CHANGELOG.md` | A heading `## 0.14.4` with what a person will notice. It becomes the text of the release |

Both go to `main` in a pull request. Then `main` must be green in the workflow `test`:

```sh
gh run list --repo iRavenIO/aviary --workflow test.yml --branch main --limit 1
```

Expected: `completed success` for the commit that you will tag.

## 2. The checks that need a Mac

Run them in a checkout of that commit.

| Command | Expected end |
|---|---|
| `make check-release-network` | Exit code 0. The release build has no network attachment that the sandbox does not know |
| `for f in tests/security/sandbox-*.sh; do "$f" \|\| break; done` | Each ends with `all ... checks passed` |
| `AVIARY_ALLOW_VM=1 make test-integration SCENARIO=build-base` | `passed`. Builds the image that the next ones start from |
| `AVIARY_ALLOW_VM=1 make test-integration SCENARIO=gateway` | `passed`. A run with an allow list, and its records |
| `AVIARY_ALLOW_VM=1 make test-integration SCENARIO=run-apply-undo` | `passed`. Changes are read, applied and undone |
| `AVIARY_ALLOW_VM=1 make test-integration SCENARIO=run-state` | `passed`. Saved state comes back in the next run |
| `AVIARY_ALLOW_VM=1 make test-integration SCENARIO=run-stop` | `passed`. `aviary stop` ends the run and removes its machine |

The scenarios keep their data in `~/Library/Caches/aviary-m1`, not in your own Aviary. They need about 20 GB of free disk. What each
one does is in [its README](../tests/integration/runner/README.md).

## 3. The checks that need a person

With the disk image that GitHub made for the commit (the artifact of the job `Disk image (unsigned)`), or with a build of your
own, on an account of the Mac that never had Aviary. That matters: a fault of the first start does not show on a Mac with data.

- [ ] **First start.** No data and no image. Start a run at once. It says that the image is being built, waits longer than five
  minutes without giving up, and then starts.
- [ ] **Allow list.** In the run, a host on the list answers and another one asks you or is refused. Both are in the network tab.
- [ ] **Review and apply.** Let the agent change a file. The change is shown, your folder is still as it was. Apply it, then undo it.
- [ ] **Resume.** End the run and resume it. The conversation goes on.
- [ ] **Stop.** Stop a run in the middle. It ends within a few seconds and is shown as interrupted.
- [ ] **Update.** Install over the last version, on an account with data. The runs and settings are still there.

Look at each window in light and in dark.

## 4. Set the tag

The tag is the version, without a `v`, on a commit of `main`:

```sh
git fetch origin && git tag 0.14.4 origin/main && git push origin 0.14.4
```

The workflow [`release`](../.github/workflows/release.yml) then

1. refuses a tag that is not on `main`, or that `project.yml` and the changelog do not name;
2. runs the complete test, unless this commit already passed it on `main`;
3. builds, signs, notarises and staples the disk image, and checks it;
4. builds the container images for a cluster, pushes them to `ghcr.io/iravenio`, and packs the chart that names them by digest;
5. attests where all of it was built, and publishes the release.

**Once, after the first push of an image:** GitHub keeps a new package private. An owner of the organisation opens each of the four
(`aviary-system`, `aviary-keeper`, `aviary-base`, `aviary-agents`) under Packages, Package settings, Change visibility.

**Check the images of a version** from outside, for each of the four names:

```sh
docker buildx imagetools inspect ghcr.io/iravenio/aviary-system:0.15.1
gh attestation verify oci://ghcr.io/iravenio/aviary-system:0.15.1 --repo iRavenIO/aviary
```

Expected: the first shows `linux/arm64` and `linux/amd64`, and the second ends with exit code 0.

A published release is never changed. A fault in it is repaired with the next version.

## 5. Check the result from outside

```sh
mkdir -p /tmp/aviary-release && cd /tmp/aviary-release
gh release download 0.14.4 --repo iRavenIO/aviary
shasum -a 256 -c SHA256SUMS
gh attestation verify Aviary-0.14.4.dmg --repo iRavenIO/aviary
```

Expected: `OK` from `shasum`, and exit code 0 from `gh attestation verify`. Then, in the checkout:

```sh
scripts/ci-verify-dmg.sh /tmp/aviary-release/Aviary-0.14.4.dmg 0.14.4
```

Expected: `is signed, assessed, stapled and holds version 0.14.4`. Last, the release is the newest one on
<https://github.com/iRavenIO/aviary/releases/latest>, and the download page gives the same file.
