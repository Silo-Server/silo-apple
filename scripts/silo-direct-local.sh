#!/usr/bin/env bash
# Builds the Silo Direct bundle from the pinned silo-direct commit and installs it as the local Swift package
# iosApp/.silo-direct, which iosApp/project.yml names until silo-direct publishes a release. The folder is
# gitignored: a locally built binary is never committed.
#
# Usage: scripts/silo-direct-local.sh [--force] [SOURCE]
#   SOURCE   a silo-direct checkout or URL to clone from (default: the GitHub repository). The pinned commit is
#            checked out from it whatever its HEAD is.
#   --force  rebuild even when iosApp/.silo-direct already holds the pinned commit.
#
# Needs macOS with Xcode and Go. Go downloads the toolchain silo-direct's go.mod names when the installed one is
# older. The build takes a few minutes and about 1 GB under SILO_DIRECT_WORK (default: a temporary folder,
# removed afterwards).
#
# When silo-direct publishes a release, replace the `SiloDirect` entry in iosApp/project.yml with its URL and
# version, and delete this script and the .gitignore line.
set -euo pipefail

pin=a108008edf44dca9faa3c4a4f96c05e2929efde0

force=0
source=https://github.com/Silo-Server/silo-direct.git
for arg in "$@"; do
	case $arg in
	--force) force=1 ;;
	-*)
		echo "silo-direct-local: unknown option $arg" >&2
		exit 2
		;;
	*) source=$arg ;;
	esac
done

root=$(cd "$(dirname "$0")/.." && pwd)
dest=$root/iosApp/.silo-direct

if [[ $force == 0 && -f $dest/PIN && $(head -n 1 "$dest/PIN") == "$pin" &&
	-f $dest/SiloDirectC.xcframework/ios-arm64/Headers/SiloDirectC/module.modulemap ]]; then
	echo "ok iosApp/.silo-direct already holds $pin"
	exit 0
fi

if [[ -n ${SILO_DIRECT_WORK:-} ]]; then
	mkdir -p "$SILO_DIRECT_WORK"
	work=$(cd "$SILO_DIRECT_WORK" && pwd)
else
	work=$(mktemp -d)
	trap 'rm -rf "$work"' EXIT
fi

rm -rf "$work/src"
git clone --quiet --no-checkout "$source" "$work/src"
git -C "$work/src" checkout --quiet --detach "$pin"

# GOWORK=off: a go.work above the temporary folder must not change what the pinned go.mod resolves.
(cd "$work/src" && GOWORK=off scripts/build-xcframework.sh "$work/out")

rm -rf "$dest"
mkdir -p "$dest"
cp "$work/src/apple/Package.swift" "$dest/Package.swift"
cp -R "$work/src/apple/Sources" "$dest/Sources"
cp -R "$work/out/SiloDirectC.xcframework" "$dest/SiloDirectC.xcframework"

# Xcode copies the headers of every static-library XCFramework an app links into one `include` folder, and LibDovi's
# (linked through AetherEngine) already puts a module.modulemap at the root of it. The bundle ships its own at the root
# too, so the two collide ("Multiple commands produce .../include/module.modulemap"). Until the bundle's packaging nests
# them, nest them here: clang finds a module map in a folder named after its module.
for headers in "$dest"/SiloDirectC.xcframework/*/Headers; do
	mkdir "$headers/SiloDirectC"
	mv "$headers/libsilodirect.h" "$headers/module.modulemap" "$headers/SiloDirectC/"
done

checksum=$(cat "$work/out/checksum.txt")
printf '%s\n%s\n' "$pin" "$checksum" >"$dest/PIN"

echo "ok iosApp/.silo-direct: silo-direct $pin, XCFramework zip checksum $checksum"
