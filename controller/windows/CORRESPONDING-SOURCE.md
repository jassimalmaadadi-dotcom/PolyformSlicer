# Source for Polyform Slicer Companion for Windows

Windows x64 Companion build 124.76 is an unsigned private beta for Polyform Slicer 1.1.4 on iPhone and iPad. Its executable and installer display Companion v0.1 Beta (124.76).

The matching project source archive `Polyform-Slicer-Companion-Windows-124.76-source.tar.gz` and its checksum accompany the private beta. Use the supplied archive. The following URL is reserved for a future release and is unpublished.

`https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-companion.12476/Polyform-Slicer-Companion-Windows-124.76-source.tar.gz`

The source archive includes the Windows controller, GUI, native launcher, pairing C source, NSIS installer script, wheel digest pins and build and test recipes. Follow `controller/windows/README.md` and `controller/windows/INSTALLER.md` in that archive. The builder takes the service hostname as a configuration input. The packaged hostname is stored in `controller/windows/relay-host.txt`.

Original Polyform Slicer code is distributed under GNU AGPL version 3 only. Upstream software retains its own terms. The project license (`LICENSE`), third-party index (`THIRD_PARTY_NOTICES.md`) and [Windows runtime inventory](RUNTIME-NOTICES.md) accompany this build. The matching source archive for its LGPL zeroconf library is included at `notices/zeroconf-0.154.0.tar.gz`. The LGPL adodbapi Python sources are in `runtime/Lib/site-packages/adodbapi`.
