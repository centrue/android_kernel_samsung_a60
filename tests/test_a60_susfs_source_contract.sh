#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

require_file() {
	test -f "$repo_root/$1" || fail "missing $1"
}

require_contains() {
	local file=$1
	local text=$2
	grep -Fq "$text" "$repo_root/$file" || fail "$file is missing: $text"
}

require_file fs/susfs.c
require_file include/linux/susfs.h
require_file include/linux/susfs_def.h
require_contains fs/Makefile 'obj-$(CONFIG_KSU_SUSFS) += susfs.o'
require_contains fs/susfs.c 'susfs_extra_works'
require_contains fs/susfs.c 'susfs_get_enabled_features'
require_contains fs/susfs.c 'susfs_show_version'
require_contains fs/susfs.c 'susfs_show_variant'
require_contains include/linux/susfs_def.h '#define SUSFS_MAGIC 0xFAFAFAFA'
require_contains include/linux/namei.h 'extern int filename_lookup'
require_contains fs/namespace.c 'CL_ZYGOTE_COPY_MNT_NS'
require_contains fs/namespace.c 'susfs_last_fake_mnt_id'

if grep -Eq 'TODO|IMPLEMENT_ME|return[[:space:]]+0;[[:space:]]*/\*[[:space:]]*stub' "$repo_root/fs/susfs.c"; then
	fail 'susfs.c contains an explicit stub marker'
fi

echo 'PASS: SUSFS source/API contract'
