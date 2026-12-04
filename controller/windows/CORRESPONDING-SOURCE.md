# Source for PolyformSlicer Companion for Windows

This unsigned Windows x64 Companion is a public beta for PolyformSlicer 1.1.0 (124.69). The app and installer display Companion v0.1 Beta (124.69).

The matching project source is supplied alongside the installer and portable ZIP in `PolyformSlicer-Companion-Windows-124.69-source.tar.gz`. Verify the downloads against the published [SHA-256 checksums](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.0-beta.12469/SHA256SUMS.txt).

The source archive includes the Windows controller, GUI, native launcher, pairing C source, NSIS installer script, wheel digest pins and build and test recipes. Follow `controller/windows/README.md` and `controller/windows/INSTALLER.md` in that archive. The builder takes the service hostname as a configuration input. The packaged hostname is stored in `controller/windows/relay-host.txt`.

Original PolyformSlicer code is distributed under GNU AGPL version 3 only. Upstream software retains its own terms. The [project license](../../LICENSE), [third-party index](../../THIRD_PARTY_NOTICES.md) and [Windows runtime inventory](RUNTIME-NOTICES.md) accompany this build. The matching source archive for its LGPL zeroconf library is included at `notices/zeroconf-0.154.0.tar.gz`. The LGPL adodbapi Python sources are in `runtime/Lib/site-packages/adodbapi`.
