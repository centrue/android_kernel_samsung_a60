#!/usr/bin/env bash
set -u

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
wrapper="$repo_root/build_a6060_fscrypt.sh"
tmp_dir=$(mktemp -d)
artifact_dir="$tmp_dir/artifacts"
missing_stock_boot="$tmp_dir/stock-boot.img"
mkdir -p "$artifact_dir"
trap 'rm -rf "$tmp_dir"' EXIT

failures=0
fail() {
	printf 'FAIL: %s\n' "$1" >&2
	failures=$((failures + 1))
}

help_output=''
help_status=0
help_output=$(cd "$repo_root" && "$wrapper" --help 2>&1) || help_status=$?

(( help_status == 0 )) || fail "./build_a6060_fscrypt.sh --help exited with status $help_status"
for option in --clean --build --package; do
	grep -qF -- "$option" <<<"$help_output" ||
		fail "--help must document $option"
done

before=$(find "$tmp_dir" -type f ! -path "$artifact_dir/*" -printf '%P\n' | sort)
build_status=0
(
	cd "$repo_root" || exit 1
	"$wrapper" --build --stock-boot "$missing_stock_boot" --artifact-dir "$artifact_dir"
) >/dev/null 2>&1 || build_status=$?

(( build_status != 0 )) ||
	fail 'a build with a missing stock boot path must exit nonzero'
after=$(find "$tmp_dir" -type f ! -path "$artifact_dir/*" -printf '%P\n' | sort)
[[ "$before" == "$after" ]] ||
	fail 'the missing-input build must not create artifacts outside the selected artifact directory'

if (( failures > 0 )); then
	printf '%d build contract check(s) failed\n' "$failures" >&2
	exit 1
fi

printf 'A6060 build wrapper contracts: PASS\n'
