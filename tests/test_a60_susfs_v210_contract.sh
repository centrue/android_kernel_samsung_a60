#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
header="$repo_root/include/linux/susfs.h"
config="$repo_root/arch/arm64/configs/a60_resukisu_susfs.fragment"
susfs="$repo_root/fs/susfs.c"
namei="$repo_root/fs/namei.c"
readdir="$repo_root/fs/readdir.c"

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
	grep -qF "$needle" "$file" || fail "$file must contain: $needle"
}

for file in "$header" "$config" "$susfs" "$namei" "$readdir"; do
	require_file "$file"
done

# ReSukiSU userspace uses the v2.1.0 pathname + errno ABI. The old A60
# v1.5.5 inode-number ABI must not remain when SUS_PATH is enabled.
require_contains "$header" '#define SUSFS_VERSION "v2.1.0"'
require_contains "$header" 'char                                    target_pathname[SUSFS_MAX_LEN_PATHNAME];'
require_contains "$header" 'int                                     err;'
require_contains "$header" 'void susfs_add_sus_path(void __user **user_info);'
require_contains "$header" 'void susfs_add_sus_path_loop(void __user **user_info);'

require_contains "$config" 'CONFIG_KSU_SUSFS_SUS_PATH=y'
require_contains "$config" 'CONFIG_KSU_SUSFS_SUS_MOUNT=y'
require_contains "$config" 'CONFIG_KSU_SUSFS_SUS_KSTAT=y'
require_contains "$config" 'CONFIG_KSU_SUSFS_ENABLE_LOG=y'
require_contains "$config" '# CONFIG_KSU_MANUAL_HOOK is not set'
require_contains "$config" '# CONFIG_KSU_TRACEPOINT_HOOK is not set'

# SUS_PATH must be consumed by both pathname lookup and every 4.14 directory
# emitter; merely compiling fs/susfs.c is not sufficient.
require_contains "$namei" 'susfs_is_inode_sus_path'
require_contains "$readdir" 'susfs_is_inode_sus_path'
require_contains "$readdir" 'susfs_get_data_path'
require_contains "$susfs" 'void susfs_add_sus_path_loop(void __user **user_info)'

echo 'PASS: A60 SUSFS v2.1.0 core contract'
