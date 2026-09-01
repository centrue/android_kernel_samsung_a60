#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
vfsmount="$repo_root/include/linux/mount.h"
mount="$repo_root/fs/mount.h"
namespace="$repo_root/fs/namespace.c"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

test -f "$vfsmount" || fail "missing include/linux/mount.h"
test -f "$mount" || fail "missing fs/mount.h"
test -f "$namespace" || fail "missing fs/namespace.c"

# RKP protects the separately allocated vfsmount. SUSFS bookkeeping must stay
# in the ordinary mount object when CONFIG_RKP_NS_PROT is enabled.
if grep -qF 'susfs_mnt_id_backup' "$vfsmount"; then
	fail 'susfs_mnt_id_backup must not be added to protected struct vfsmount'
fi
grep -qF 'susfs_mnt_id_backup' "$mount" ||
	fail 'struct mount must contain susfs_mnt_id_backup'
grep -qF '#define SUSFS_MNT_ID_BACKUP(m) ((m)->susfs_mnt_id_backup)' "$namespace" ||
	fail 'namespace code must access SUSFS backup state through struct mount'
if grep -qF 'SUSFS_MNT_ID_BACKUP(mnt) = 0;' "$namespace"; then
	fail 'namespace code must not write SUSFS state through protected vfsmount initialization'
fi

echo 'PASS: SUSFS RKP mount layout contract'
