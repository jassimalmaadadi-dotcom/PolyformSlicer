# Preparing and publishing v0.1 Beta

The source to publish is a verified export with new local history. The historical development repository contains private material. Keep its branches, refs, logs, credentials, remote settings and Git objects out of the public repository.

## Local qualification checklist

- [ ] Confirm `VERSION`, Apple and Companion metadata, release notes and proposed tag `v0.1.0-beta` agree.
- [ ] Resolve actionable dependency advisories against the exact source and binary inventories. Check retained notices, corresponding source, statically linked components, trust anchors, branding and resource permissions.
- [ ] Verify every required input is in the source or can be obtained from a documented, immutable public source. Run clean builds for each platform that will be claimed as supported.
- [ ] Run simulator, native, Companion, relay and release-tool checks. Compare representative G-code and geometry. Record skipped tests, known failures and real-device work separately.
- [ ] Create a fresh source snapshot outside existing Git ancestry. The destination must be a new directory.
- [ ] Verify its receipt, inspect its file list and scan the materialized bytes. Test a fresh clone/archive of precisely those bytes.
- [ ] For each attached binary, verify source provenance, signatures, package integrity, installation, uninstall/upgrade, and actual version and startup behavior. Keep fixture-only hosts or owner-only signatures out of customer downloads.
- [ ] Obtain explicit owner approval for the exact source commit, tag, public repository destination, release notes and each proposed asset.

~~~sh
python3 scripts/release/public_source.py export /absolute/new/source-candidate
python3 scripts/release/public_source.py verify /absolute/new/source-candidate
~~~

Run the local binary privacy check on each packaged ZIP or IPA. Pass the build machine’s private source and staging prefixes if they differ from the current working directory. Inspect signing identities separately. For a self-extracting installer, verify its payload against the checked ZIP and scan package-specific metadata separately.

~~~sh
python3 scripts/release/check_binary_privacy.py "$CANDIDATE_ZIP" --forbidden-prefix "$PRIVATE_BUILD_ROOT"
~~~

## Publication after approval

1. Create the approved empty GitHub repository and enable private vulnerability reporting. Review branch protection and Actions permissions before the first push.
2. In a separate copy of the verified snapshot, initialize a new Git repository with `git init -b main`. Inspect `git status --short --untracked-files=all`, add the reviewed files and commit. Use the intended public author identity. Compare the new commit’s tracked contents with the source receipt. Confirm that it has no parents and contains no private history.
3. Add the owner-approved remote URL to this new repository. Inspect it and push only `main`. Never use a mirror push or push all refs from the development repository.
4. Wait for CI on the exact public commit. If any required job fails, fix it and repeat review on the changed commit.
5. Create the annotated tag with `git tag -a v0.1.0-beta -m "Polyform Slicer v0.1 Beta"` at that verified commit. Push that tag by name. Use a signed tag when the release operator has its authorized signing key.
6. Create a **draft prerelease** named **v0.1 Beta** using the release notes. Attach only the qualified artifacts and a SHA-256 checksum list. Inspect the GitHub-generated source archive and the download checksums before making the prerelease public.

The release operator can use these commands after the checks and approval above. Set `APPROVED_GIT_URL` to the repository URL reviewed with the owner.

~~~sh
git remote add origin "$APPROVED_GIT_URL"
git push -u origin main
# Wait for CI on main and check the release commit before tagging.
git tag -a v0.1.0-beta -m "Polyform Slicer v0.1 Beta"
git push origin v0.1.0-beta
gh release create v0.1.0-beta --draft --prerelease --verify-tag \
  --title "v0.1 Beta" --notes-file docs/release/RELEASE_NOTES.md
~~~

The separate publication action is `gh release edit v0.1.0-beta --draft=false --prerelease` from the reviewed clean repository. Run it only after the operator has checked the draft, its exact assets and checksums, and the owner has authorized publication.

No build, test, source export, or CI workflow in this preparation authorizes publication. [Release notes](RELEASE_NOTES.md) · [Known limitations](KNOWN_LIMITATIONS.md)
