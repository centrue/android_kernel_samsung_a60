#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

require_hook() {
	local file=$1
	local symbol=$2
	grep -Fq "$symbol" "$repo_root/$file" || fail "$file is missing $symbol"
	if grep -Fq 'CONFIG_KSU_MANUAL_HOOK' "$repo_root/$file"; then
		fail "$file still contains a Manual Hook guard"
	fi
}

require_hook kernel/sys.c ksu_handle_setresuid
require_hook fs/exec.c ksu_handle_execveat
require_hook fs/open.c ksu_handle_faccessat
require_hook fs/read_write.c ksu_handle_sys_read
require_hook fs/stat.c ksu_handle_stat
require_hook kernel/reboot.c ksu_handle_sys_reboot
require_hook drivers/input/input.c ksu_handle_input_handle_event

grep -Fq 'struct filename **filename_ptr' "$repo_root/fs/open.c" || fail 'fs/open.c must use the current filename ABI'
grep -Fq 'struct filename **filename_ptr' "$repo_root/fs/stat.c" || fail 'fs/stat.c must use the current filename ABI'
grep -Fq 'filename_lookup(dfd, filename_kernel' "$repo_root/fs/open.c" || fail 'faccessat must lookup the adapted filename'
grep -Fq 'filename_lookup(dfd, filename_kernel' "$repo_root/fs/stat.c" || fail 'stat must lookup the adapted filename'

for forbidden in ksu_vfs_read_hook ksu_input_hook ksu_execveat_hook ksu_init_rc_hook; do
	if rg -Fq "$forbidden" "$repo_root/kernel/sys.c" "$repo_root/fs/exec.c" \
		"$repo_root/fs/open.c" "$repo_root/fs/read_write.c" "$repo_root/fs/stat.c" \
		"$repo_root/kernel/reboot.c" "$repo_root/drivers/input/input.c"; then
		fail "incompatible hook name present: $forbidden"
	fi
done

echo 'PASS: SUSFS Inline Hook contract'
