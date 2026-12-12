# Source for Polyform Slicer Companion for Windows

Windows x64 Companion build 124.74 is an unsigned preview for Polyform Slicer 1.1.3 on iPhone and iPad. Its executable and installer display Companion v0.1 Beta (124.74).

The matching project source archive is [Polyform-Slicer-Companion-Windows-124.74-source.tar.gz](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.3-companion.12474/Polyform-Slicer-Companion-Windows-124.74-source.tar.gz). The [release page](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/tag/v1.1.3-companion.12474) provides the archive checksum, application downloads and source tag.

The source archive includes the Windows controller, GUI, native launcher, pairing C source, NSIS installer script, wheel digest pins and build and test recipes. Follow `controller/windows/README.md` and `controller/windows/INSTALLER.md` in that archive. The builder takes the service hostname as a configuration input. The packaged hostname is stored in `controller/windows/relay-host.txt`.

Original Polyform Slicer code is distributed under GNU AGPL version 3 only. Upstream software retains its own terms. The [project license](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/blob/v1.1.3-companion.12474/LICENSE), [third-party index](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/blob/v1.1.3-companion.12474/THIRD_PARTY_NOTICES.md) and [Windows runtime inventory](RUNTIME-NOTICES.md) accompany this build. The matching source archive for its LGPL zeroconf library is included at `notices/zeroconf-0.154.0.tar.gz`. The LGPL adodbapi Python sources are in `runtime/Lib/site-packages/adodbapi`.
