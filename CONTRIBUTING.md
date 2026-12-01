# Contributing

Start with a reproducible issue or a small change with a clear user outcome. For import or slicing problems, include the platform, version, settings change, observed result and expected result. Attach only a model you are entitled to share. A small synthetic model is usually enough.

1. Build the affected component using the pinned inputs. Keep private keys, deployment hosts and local build folders out of source control.
2. Run the offline checks in the build guide. For changes to slicing, compare representative G-code or explain changes in geometry, layers and toolpaths. For changes to pairing, include failure, cancellation and restart cases.
3. Keep the iPad landscape workspace and the iPhone’s device-only flow. Use a synthetic printer for UI tests. An ordinary test run must not start a print, heat, home, move or open a live camera.
4. In the pull request, describe the behavior changed, tests run, and remaining hardware or OS checks. Preserve upstream notices with any imported source.

Contributions of original code are submitted under this project’s AGPLv3 terms. Identify third-party material and its license in the change. [Build and test guide](docs/release/BUILD.md) · [License](LICENSE)
