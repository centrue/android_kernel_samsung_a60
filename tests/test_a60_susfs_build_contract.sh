#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
build_script="$repo_root/tools/build_a60_resukisu_susfs.sh"
fragment="$repo_root/arch/arm64/configs/a60_resukisu_susfs.fragment"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

test -x "$build_script" || fail "missing executable SUSFS build script"
test -f "$fragment" || fail "missing SUSFS config fragment"

for line in \
	'CONFIG_KSU=y' \
	'CONFIG_KSU_SUSFS=y' \
	'CONFIG_KSU_SUSFS_SUS_MOUNT=y' \
	'CONFIG_KSU_SUSFS_SUS_KSTAT=y' \
	'CONFIG_KSU_SUSFS_ENABLE_LOG=y' \
	'# CONFIG_KSU_MANUAL_HOOK is not set' \
	'# CONFIG_KSU_TRACEPOINT_HOOK is not set' \
	'CONFIG_KSU_SUSFS_SUS_PATH=y' \
	'# CONFIG_KSU_SUSFS_SPOOF_UNAME is not set' \
	'# CONFIG_KSU_SUSFS_OPEN_REDIRECT is not set' \
	'# CONFIG_KSU_SUSFS_SUS_MAP is not set'; do
	grep -qxF "$line" "$fragment" || fail "fragment is missing: $line"
done

for line in \
	'--profile suspath-v2.1.0' \
	'a60-resukisu-suspath-v2.1.0' \
	'a6060_bootimg.py' \
	'CONFIG_KSU_SUSFS=y' \
	'CONFIG_KSU_MANUAL_HOOK is not set'; do
	grep -Fq -- "$line" "$build_script" || fail "build script is missing: $line"
done

grep -Fq 'boot.img' "$build_script" || fail 'boot image packaging is missing'
grep -Fq 'tar' "$build_script" || fail 'tar packaging is missing'
if grep -Eq 'avbtool|vbmeta|md5|72744960' "$build_script"; then
	fail 'SUSFS build script contains forbidden AVB/md5/size handling'
fi

echo 'PASS: SUSFS build contract'
