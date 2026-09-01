#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fragment="$repo_root/arch/arm64/configs/a60_resukisu_susfs_extended.fragment"
ksu_root="$repo_root/KernelSU"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

require_file() {
	test -f "$1" || fail "missing $1"
}

require_contains() {
	local file=$1
	local needle=$2
	grep -Fq "$needle" "$file" || fail "$file is missing: $needle"
}

require_file "$fragment"
require_file "$ksu_root/kernel/Kconfig"
require_file "$ksu_root/kernel/supercall/dispatch.c"
require_file "$ksu_root/kernel/feature/kernel_umount.c"

for symbol in \
	KSU_SUSFS_HAS_MAGIC_MOUNT \
	KSU_SUSFS_TRY_UMOUNT \
	KSU_SUSFS_AUTO_ADD_SUS_KSU_DEFAULT_MOUNT \
	KSU_SUSFS_AUTO_ADD_SUS_BIND_MOUNT \
	KSU_SUSFS_AUTO_ADD_TRY_UMOUNT_FOR_BIND_MOUNT; do
	grep -q "^config $symbol$" "$ksu_root/kernel/Kconfig" ||
		fail "Kconfig is missing $symbol"
done

for line in \
	CONFIG_KSU=y \
	CONFIG_KSU_SUSFS=y \
	CONFIG_KSU_SUSFS_SUS_PATH=y \
	CONFIG_KSU_SUSFS_SUS_MOUNT=y \
	CONFIG_KSU_SUSFS_SUS_KSTAT=y \
	CONFIG_KSU_SUSFS_HAS_MAGIC_MOUNT=y \
	CONFIG_KSU_SUSFS_TRY_UMOUNT=y \
	CONFIG_KSU_SUSFS_AUTO_ADD_SUS_KSU_DEFAULT_MOUNT=y \
	CONFIG_KSU_SUSFS_AUTO_ADD_SUS_BIND_MOUNT=y \
	CONFIG_KSU_SUSFS_AUTO_ADD_TRY_UMOUNT_FOR_BIND_MOUNT=y \
	CONFIG_KSU_SUSFS_SPOOF_UNAME=y \
	CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y \
	CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG=y \
	CONFIG_KSU_SUSFS_ENABLE_LOG=y \
	'# CONFIG_KSU_MANUAL_HOOK is not set' \
	'# CONFIG_KSU_TRACEPOINT_HOOK is not set' \
	'# CONFIG_KSU_SUSFS_OPEN_REDIRECT is not set' \
	'# CONFIG_KSU_SUSFS_SUS_MAP is not set' \
	'# CONFIG_OVERLAY_FS is not set'; do
	grep -qxF "$line" "$fragment" || fail "fragment is missing: $line"
done

require_contains "$repo_root/kernel/sys.c" 'susfs_spoof_uname'
require_contains "$repo_root/fs/proc/cmdline.c" 'susfs_spoof_cmdline_or_bootconfig'
require_contains "$repo_root/kernel/kallsyms.c" 'CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS'
require_contains "$repo_root/fs/namespace.c" 'susfs_auto_add_sus_ksu_default_mount'
require_contains "$repo_root/fs/namespace.c" 'susfs_auto_add_sus_bind_mount'
require_contains "$repo_root/fs/namespace.c" 'susfs_auto_add_try_umount_for_bind_mount'
require_contains "$repo_root/fs/namespace.c" 'susfs_is_current_ksu_domain'
require_contains "$ksu_root/kernel/supercall/dispatch.c" 'CMD_SUSFS_ADD_TRY_UMOUNT'
require_contains "$ksu_root/kernel/feature/kernel_umount.c" 'susfs_try_umount(new_uid)'

for marker in \
	'SUSFS[init]' \
	'SUSFS[uname]' \
	'SUSFS[cmdline]' \
	'SUSFS[symbols]' \
	'SUSFS[mount]' \
	'SUSFS[try_umount]' \
	'SUSFS[auto_bind]' \
	'SUSFS[auto_default_mount]'; do
	rg -Fq "$marker" "$repo_root/fs/susfs.c" "$repo_root/kernel/sys.c" \
		"$repo_root/fs/proc/cmdline.c" "$repo_root/kernel/kallsyms.c" \
		"$repo_root/fs/namespace.c" || fail "missing log marker: $marker"
done

echo 'PASS: A60 SUSFS extended configuration/call-site contract'
