#!/usr/bin/env bash
set -u

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
policy_file="$repo_root/fs/crypto/policy.c"
crypto_file="$repo_root/fs/crypto/crypto.c"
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
		in_function {
			print
			opens = gsub(/\{/, "{")
			closes = gsub(/\}/, "}")
			if (opens)
				started = 1
			depth += opens - closes
			if (started && depth == 0)
				exit
		}
	' "$policy_file" >"$tmp_dir/v1-policy.c"

	grep -qF 'FSCRYPT_POLICY_FLAG_IV_INO_LBLK_32' "$tmp_dir/v1-policy.c" ||
		fail 'fscrypt_supported_v1_policy() must accept FSCRYPT_POLICY_FLAG_IV_INO_LBLK_32'
	grep -qF 'Unsupported encryption flags' "$tmp_dir/v1-policy.c" ||
		fail 'fscrypt_supported_v1_policy() must retain the unknown-flag warning'
	grep -qF 'policy->contents_encryption_mode != FSCRYPT_MODE_PRIVATE' "$tmp_dir/v1-policy.c" ||
		fail 'v1 IV_INO_LBLK_32 must be restricted to private policies with initialized hashed inodes'

	awk '
		/^bool fscrypt_policies_equal\(/ { in_function = 1 }
		in_function {
			print
			opens = gsub(/\{/, "{")
			closes = gsub(/\}/, "}")
			if (opens)
				started = 1
			depth += opens - closes
			if (started && depth == 0)
				exit
		}
	' "$policy_file" >"$tmp_dir/policies-equal.c"
	grep -qF 'fscrypt_policy_contents_mode(policy1) == FSCRYPT_MODE_PRIVATE' "$tmp_dir/policies-equal.c" ||
		fail 'fscrypt_policies_equal() must special-case private policies'
	grep -qF '~FSCRYPT_POLICY_FLAG_IV_INO_LBLK_32' "$tmp_dir/policies-equal.c" ||
		fail 'private policy comparison must mask IV_INO_LBLK_32'
	grep -qF 'policy1->version == FSCRYPT_POLICY_V1' "$tmp_dir/policies-equal.c" ||
		fail 'private policy comparison must mask IV_INO_LBLK_32 only for v1 policies'

	awk '
		/^static (int|void) fscrypt_update_context\(/ { in_function = 1 }
		in_function {
			print
			opens = gsub(/\{/, "{")
			closes = gsub(/\}/, "}")
			if (opens)
				started = 1
			depth += opens - closes
			if (started && depth == 0)
				exit
		}
	' "$policy_file" >"$tmp_dir/update-context.c"
	grep -qF 'fscrypt_find_storage_type(&boot)' "$tmp_dir/update-context.c" ||
		fail 'fscrypt_update_context() must use fscrypt_find_storage_type()'
	grep -qF 'strcmp(boot, SDHCI)' "$tmp_dir/update-context.c" ||
		fail 'fscrypt_update_context() must identify SDHCI storage'
	grep -qF 'ctx->v1.flags |= FSCRYPT_POLICY_FLAG_IV_INO_LBLK_32' "$tmp_dir/update-context.c" ||
		fail 'fscrypt_update_context() must add IV_INO_LBLK_32 for SDHCI'
	if grep -qF 'return -EINVAL' "$tmp_dir/update-context.c"; then
		fail 'fscrypt_update_context() must not fail unresolved or non-SDHCI storage'
	fi

	awk '
		/^int fscrypt_inherit_context\(/ { in_function = 1 }
		in_function {
			print
			opens = gsub(/\{/, "{")
			closes = gsub(/\}/, "}")
			if (opens)
				started = 1
			depth += opens - closes
			if (started && depth == 0)
				exit
		}
	' "$policy_file" >"$tmp_dir/inherit-context.c"
	grep -qF 'fscrypt_update_context(&ctx)' "$tmp_dir/inherit-context.c" ||
		fail 'fscrypt_inherit_context() must update private contexts'
	if grep -qF 'res = fscrypt_update_context(&ctx)' "$tmp_dir/inherit-context.c"; then
		fail 'fscrypt_inherit_context() must not fail on unresolved storage'
	fi
fi

for hook in \
	fscrypt_do_sha256 \
	siphash_1u64 \
	'EXPORT_SYMBOL(fscrypt_find_storage_type)'; do
	if ! rg -qF --glob '*.[ch]' -- "$hook" "$repo_root/fs" "$repo_root/include" "$repo_root/crypto"; then
		fail "missing source-level hook: $hook"
	fi
done

if [[ ! -f "$crypto_file" ]]; then
	fail 'missing fs/crypto/crypto.c'
else
	awk '
		/^void fscrypt_generate_iv\(/ { in_function = 1 }
		in_function {
			print
			opens = gsub(/\{/, "{")
			closes = gsub(/\}/, "}")
			if (opens)
				started = 1
			depth += opens - closes
			if (started && depth == 0)
				exit
		}
	' "$crypto_file" >"$tmp_dir/generate-iv.c"
	private_line=$(grep -nF 'FSCRYPT_MODE_PRIVATE' "$tmp_dir/generate-iv.c" | head -n1 | cut -d: -f1 || true)
	generic_64_line=$(grep -nF 'flags & FSCRYPT_POLICY_FLAG_IV_INO_LBLK_64' "$tmp_dir/generate-iv.c" | head -n1 | cut -d: -f1 || true)
	if [[ -z "$private_line" || -z "$generic_64_line" || "$private_line" -ge "$generic_64_line" ]]; then
		fail 'fscrypt_generate_iv() must handle private inline crypto before generic IV flags'
	fi
	grep -qF 'strcmp(ci->ci_inode->i_sb->s_type->name, "f2fs")' "$tmp_dir/generate-iv.c" ||
		fail 'private IV generation must retain the F2FS path'
	grep -qF 'ci->ci_hashed_ino + lblk_num' "$tmp_dir/generate-iv.c" ||
		fail 'private F2FS IV_INO_LBLK_32 must use ci_hashed_ino plus lblk_num'
	f2fs_line=$(grep -nF 'strcmp(ci->ci_inode->i_sb->s_type->name, "f2fs")' "$tmp_dir/generate-iv.c" | head -n1 | cut -d: -f1 || true)
	private_32_line=$(grep -nF 'if (flags & FSCRYPT_POLICY_FLAG_IV_INO_LBLK_32)' "$tmp_dir/generate-iv.c" | head -n1 | cut -d: -f1 || true)
	hashed_ino_line=$(grep -nF 'ci->ci_hashed_ino + lblk_num' "$tmp_dir/generate-iv.c" | head -n1 | cut -d: -f1 || true)
	if [[ -z "$f2fs_line" || -z "$private_32_line" || -z "$hashed_ino_line" ||
	      "$f2fs_line" -ge "$private_32_line" || "$f2fs_line" -ge "$hashed_ino_line" ]]; then
		fail 'private F2FS IV_INO_LBLK_32 must be handled in the private branch'
	fi
	grep -qF '!(fscrypt_policy_contents_mode(&ci->ci_policy) ==' "$tmp_dir/generate-iv.c" ||
		fail 'generic IV_INO_LBLK_32 must exclude private policies'
fi

if (( failures > 0 )); then
	printf '%d fscrypt contract check(s) failed\n' "$failures" >&2
	exit 1
fi

printf 'A6060 fscrypt source contracts: PASS\n'
