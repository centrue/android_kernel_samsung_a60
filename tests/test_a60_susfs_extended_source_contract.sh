#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

require_contains() {
	local file=$1
	local needle=$2
	grep -Fq "$needle" "$repo_root/$file" || fail "$file is missing: $needle"
}

header="$repo_root/include/linux/susfs.h"
susfs="$repo_root/fs/susfs.c"
namespace="$repo_root/fs/namespace.c"
kallsyms="$repo_root/kernel/kallsyms.c"
dispatch="$repo_root/KernelSU/kernel/supercall/dispatch.c"

for file in "$header" "$susfs" "$namespace" "$kallsyms" "$dispatch"; do
	test -f "$file" || fail "missing $file"
done

# The current ReSukiSU userspace includes an errno field in the uname and
# cmdline structures. The kernel ABI must copy that field in both directions.
require_contains include/linux/susfs.h 'struct st_susfs_uname'
require_contains include/linux/susfs.h 'char        release[__NEW_UTS_LEN+1];'
require_contains include/linux/susfs.h 'struct st_susfs_spoof_cmdline_or_bootconfig'
require_contains include/linux/susfs.h 'fake_cmdline_or_bootconfig[SUSFS_FAKE_CMDLINE_OR_BOOTCONFIG_SIZE]'
require_contains fs/susfs.c 'copy_to_user'
require_contains fs/susfs.c 'susfs_set_uname(void __user **'
require_contains fs/susfs.c 'susfs_set_cmdline_or_bootconfig(void __user **'

# The output-only symbol filter must live in s_show(), not in the kernel's
# symbol lookup API.
require_contains kernel/kallsyms.c 'static int s_show(struct seq_file *m, void *p)'
require_contains kernel/kallsyms.c 'ksu_'
require_contains kernel/kallsyms.c 'susfs_'
require_contains kernel/kallsyms.c 'return 0;'

# Automatic mount handling must be domain-gated and RKP-safe.
require_contains fs/namespace.c 'if (susfs_is_current_ksu_domain())'
require_contains fs/namespace.c 'unlock_mount(mp);'
require_contains fs/namespace.c 'SUSFS_MNT_ID_BACKUP(m) ((m)->susfs_mnt_id_backup)'
if grep -qF 'susfs_mnt_id_backup' "$repo_root/include/linux/mount.h"; then
	fail 'susfs_mnt_id_backup must not be added to protected struct vfsmount'
fi

# TRY_UMOUNT must be wired through the existing supercall ABI and setuid path.
require_contains KernelSU/kernel/supercall/dispatch.c 'case CMD_SUSFS_ADD_TRY_UMOUNT:'
require_contains KernelSU/kernel/feature/kernel_umount.c 'susfs_try_umount(new_uid)'

for feature in \
	'SPOOF_UNAME' \
	'HIDE_KSU_SUSFS_SYMBOLS' \
	'SPOOF_CMDLINE_OR_BOOTCONFIG' \
	'TRY_UMOUNT' \
	'AUTO_ADD_SUS_KSU_DEFAULT_MOUNT' \
	'AUTO_ADD_SUS_BIND_MOUNT' \
	'AUTO_ADD_TRY_UMOUNT_FOR_BIND_MOUNT'; do
	require_contains fs/susfs.c "$feature"
done

echo 'PASS: A60 SUSFS extended source/ABI/RKP contract'
