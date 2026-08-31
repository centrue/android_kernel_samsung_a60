#!/usr/bin/env bash
set -u

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
policy_file="$repo_root/fs/crypto/policy.c"
tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

failures=0
fail() {
	printf 'FAIL: %s\n' "$1" >&2
	failures=$((failures + 1))
}

if ! command -v rg >/dev/null 2>&1; then
	printf 'FAIL: prerequisite command not found: rg\n' >&2
	exit 2
fi

if [[ ! -f "$policy_file" ]]; then
	fail "missing fs/crypto/policy.c"
else
	awk '
		/^static bool fscrypt_supported_v1_policy\(/ { in_function = 1 }
		in_function { print }
		in_function && /^}$/ { exit }
	' "$policy_file" >"$tmp_dir/v1-policy.c"

	grep -qF 'FSCRYPT_POLICY_FLAG_IV_INO_LBLK_32' "$tmp_dir/v1-policy.c" ||
		fail 'fscrypt_supported_v1_policy() must accept FSCRYPT_POLICY_FLAG_IV_INO_LBLK_32'
	grep -qF 'Unsupported encryption flags' "$tmp_dir/v1-policy.c" ||
		fail 'fscrypt_supported_v1_policy() must retain the unknown-flag warning'
fi

for hook in \
	fscrypt_update_context \
	fscrypt_do_sha256 \
	siphash_1u64 \
	'EXPORT_SYMBOL(fscrypt_find_storage_type)'; do
	if ! rg -qF --glob '*.[ch]' -- "$hook" "$repo_root/fs" "$repo_root/include" "$repo_root/crypto"; then
		fail "missing source-level hook: $hook"
	fi
done

if (( failures > 0 )); then
	printf '%d fscrypt contract check(s) failed\n' "$failures" >&2
	exit 1
fi

printf 'A6060 fscrypt source contracts: PASS\n'
