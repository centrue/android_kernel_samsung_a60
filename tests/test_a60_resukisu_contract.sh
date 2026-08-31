#!/usr/bin/env bash
set -u

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
wrapper="$repo_root/tools/build_a60_resukisu.sh"
fragment="$repo_root/arch/arm64/configs/a60_resukisu.fragment"
failures=0

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	failures=$((failures + 1))
}

require_file() {
	[[ -f "$1" ]] || fail "missing file: $2"
}

require_contains() {
	local file=$1
	local pattern=$2
	local description=$3
	grep -qF -- "$pattern" "$file" || fail "$description"
}

require_file "$wrapper" build-wrapper
require_file "$fragment" config-fragment
[[ -L "$repo_root/drivers/kernelsu" ]] || fail 'drivers/kernelsu must be a symlink'
if [[ -L "$repo_root/drivers/kernelsu" ]]; then
	[[ "$(readlink "$repo_root/drivers/kernelsu")" == "../KernelSU/kernel" ]] ||
		fail 'drivers/kernelsu must point to ../KernelSU/kernel'
fi

if [[ -f "$repo_root/drivers/Makefile" ]]; then
	if ! grep -Eq 'obj-\$\(CONFIG_KSU\)[[:space:]]+\+= kernelsu/' "$repo_root/drivers/Makefile"; then
		fail 'drivers/Makefile must build kernelsu when CONFIG_KSU is enabled'
	fi
else
	fail 'missing drivers/Makefile'
fi
if [[ -f "$repo_root/drivers/Kconfig" ]]; then
	require_contains "$repo_root/drivers/Kconfig" 'source "drivers/kernelsu/Kconfig"' \
		'drivers/Kconfig must source the ReSukiSU Kconfig'
else
	fail 'missing drivers/Kconfig'
fi

for required in \
	'ksu_handle_execveat' \
	'ksu_handle_faccessat' \
	'ksu_handle_stat' \
	'ksu_handle_newfstat_ret' \
	'ksu_handle_fstat64_ret' \
	'ksu_handle_sys_reboot'; do
	case "$required" in
		ksu_handle_execveat) file="$repo_root/fs/exec.c" ;;
		ksu_handle_faccessat) file="$repo_root/fs/open.c" ;;
		ksu_handle_stat|ksu_handle_newfstat_ret|ksu_handle_fstat64_ret) file="$repo_root/fs/stat.c" ;;
		ksu_handle_sys_reboot) file="$repo_root/kernel/reboot.c" ;;
	esac
	require_contains "$file" "$required" "$file must contain $required"
done

python3 - "$repo_root/fs/stat.c" <<'PY' || fail 'fstat64 return hook must be inside fstat64, not stat64'
import sys

source = open(sys.argv[1], encoding='utf-8').read()
stat64 = source.split('SYSCALL_DEFINE2(stat64', 1)[1].split('SYSCALL_DEFINE2(lstat64', 1)[0]
fstat64 = source.split('SYSCALL_DEFINE2(fstat64', 1)[1].split('SYSCALL_DEFINE4(fstatat64', 1)[0]
assert 'ksu_handle_fstat64_ret' not in stat64
assert 'ksu_handle_fstat64_ret(&fd, &statbuf);' in fstat64
PY

for expected in \
	'CONFIG_KSU=y' \
	'CONFIG_KSU_MANUAL_HOOK=y' \
	'CONFIG_KSU_MANUAL_HOOK_AUTO_SETUID_HOOK=y' \
	'CONFIG_KSU_MANUAL_HOOK_AUTO_INITRC_HOOK=y' \
	'CONFIG_KSU_MANUAL_HOOK_AUTO_INPUT_HOOK=y' \
	'CONFIG_KSU_MULTI_MANAGER_SUPPORT=y' \
	'# CONFIG_KSU_TRACEPOINT_HOOK is not set' \
	'# CONFIG_KSU_SUSFS is not set'; do
	require_contains "$fragment" "$expected" "A60 fragment must contain $expected"
done

require_contains "$wrapper" '0b5efe9e0102c43ca5c41174d500f5a7080cd0c7' \
	'build wrapper must pin the planned ReSukiSU commit'
require_contains "$wrapper" 'CC="$clang"' \
	'build wrapper must pass the pinned local clang through CC'
require_contains "$wrapper" 'boot_A6060ZCS3CWE1_resukisu.tar' \
	'build wrapper must produce the planned plain Odin tar'
require_contains "$wrapper" 'a6060_bootimg.py' \
	'build wrapper must use the corrected A6060 boot packer'
if grep -qE 'avbtool|add_hash_footer|\.md5' "$wrapper"; then
	fail 'A60 ReSukiSU wrapper must not add AVB or md5 packaging'
fi

if (( failures > 0 )); then
	printf '%d A60 ReSukiSU contract check(s) failed\n' "$failures" >&2
	exit 1
fi

printf 'A60 ReSukiSU contracts: PASS\n'
