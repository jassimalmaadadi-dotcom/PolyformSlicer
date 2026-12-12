#!/usr/bin/env bash
# Build the ordinary x64 installer with a reserved hostname for hosted Windows checks.
set -euo pipefail
root=$PWD
stage=$RUNNER_TEMP/companion-inputs
output=$RUNNER_TEMP/companion-package
mkdir -p "$stage/wheels" "$output"
cd "$stage"

fetch() {
    curl --fail --silent --show-error --location --retry 2 "$1" -o "$2"
    echo "$3  $2" | shasum -a 256 --check --status
    tar -xf "$2"
}
fetch 'https://github.com/astral-sh/python-build-standalone/releases/download/20261124/cpython-3.13.18%2B20261124-x86_64-pc-windows-msvc-install_only.tar.gz' python.tar.gz 9c22438c8f107dc88505394a87a61aab3504d33d1ce4e22eb177381e5e9b244f
fetch 'https://github.com/mstorsjo/llvm-mingw/releases/download/20261117/llvm-mingw-20261117-ucrt-ubuntu-22.04-x86_64.tar.xz' mingw.tar.xz e7a15a49a2ea95e9f3d8a9d0cfabe5052a4b10fb4777cc54de5a8c27b64bb701
fetch 'https://github.com/openssl/openssl/releases/download/openssl-3.5.9/openssl-3.5.9.tar.gz' openssl.tar.gz 603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a
# Homebrew Linux x64 bottle; the registry accepts its anonymous read token.
nsis_hash=ffa86d93e3affc4cb033d75d66c7cc4369664850928ccf518c665e6669a0ad6a
curl --fail --silent --show-error --location --retry 2 --header 'Authorization: Bearer QQ==' \
    "https://ghcr.io/v2/homebrew/core/makensis/blobs/sha256:$nsis_hash" -o nsis.tar.gz
echo "$nsis_hash  nsis.tar.gz" | shasum -a 256 --check --status
tar -xf nsis.tar.gz
toolchain="$stage/llvm-mingw-20261117-ucrt-ubuntu-22.04-x86_64/bin"
cd "$stage/openssl-3.5.9"
export PATH="$toolchain:$PATH"
perl Configure mingw64 --cross-compile-prefix=x86_64-w64-mingw32- no-shared no-tests no-apps > "$stage/openssl-configuration.log"
SOURCE_DATE_EPOCH=1704067200 make -j3 build_libs > "$stage/openssl-build.log"
cd "$root"
python -m pip download --only-binary=:all: --platform win_amd64 --python-version 3.13 \
    --implementation cp --abi cp313 -r controller/windows/requirements.txt --dest "$stage/wheels"
curl --fail --silent --show-error --location --retry 2 \
    'https://files.pythonhosted.org/packages/d6/dd/b1eb6a87dc0376289fb78c13231c4702797da49dd0da062c5d46a4cff865/zeroconf-0.154.0.tar.gz' \
    -o "$stage/wheels/zeroconf-0.154.0.tar.gz"
python -I -B controller/windows/build.py --python "$stage/python" --wheels "$stage/wheels" \
    --openssl "$stage/openssl-3.5.9" --toolchain "$toolchain" --icon controller/windows/Resources/CompanionIcon.png \
    --relay-host relay.example.test --output "$output/companion.zip"
python -I -B controller/windows/build_installer.py --zip "$output/companion.zip" \
    --makensis "$stage/makensis/3.13/bin/makensis" --nsis-dir "$stage/makensis/3.13/share/nsis" --output "$output/Setup.exe"
python -I -B scripts/release/check_binary_privacy.py "$output/companion.zip" --forbidden-prefix "$stage"
