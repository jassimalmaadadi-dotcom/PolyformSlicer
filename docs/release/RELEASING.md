# Publishing a Polyform Slicer prerelease

Run the public-source exporter from the curated release inputs. Keep private Git history, device evidence, runtime products and signing material outside the public repository. The snapshot contains the exact allowlisted source files, modes and SHA-256 receipt.

~~~sh
python3 scripts/release/public_source.py export /absolute/new/source-candidate
python3 scripts/release/public_source.py verify /absolute/new/source-candidate
python3 /absolute/new/source-candidate/scripts/release/check_project.py
~~~

1. Check the Apple marketing version and build against the release tag. For 1.1.0 build 124.65 the tag is `v1.1.0-beta.12465`. Check Mac Companion's version separately against its signed app and the Windows source version against its build metadata.
2. Compare the verified snapshot with the candidate commit in a clone of the public repository. Check that its ancestors are already public and that the Git tree matches every snapshot file and mode.
3. Run the project checks and qualify the files named for customer distribution. For Mac, check the signature, notarization, Gatekeeper assessment and installation diagnostic after extracting the customer ZIP. Record clean-machine and physical-device results separately.
4. Create the corresponding source archive from the verified snapshot. Extract it again and verify the receipt. Generate SHA-256 digests for the exact customer downloads.
5. Push the reviewed candidate branch and check hosted results for that commit. After release approval, advance the public branch, tag the verified commit and publish the reviewed release assets. Download each published file and compare its digest with the local release copy.

[Release notes](RELEASE_NOTES.md) · [Known limitations](KNOWN_LIMITATIONS.md)
