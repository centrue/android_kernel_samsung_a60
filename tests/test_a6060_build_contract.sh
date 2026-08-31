#!/usr/bin/env bash
set -u

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
wrapper="$repo_root/build_a6060_fscrypt.sh"
patcher="$repo_root/tools/a6060_bootimg.py"
tmp_dir=$(mktemp -d)
artifact_dir="$tmp_dir/artifacts"
missing_stock_boot="$tmp_dir/stock-boot.img"
synthetic_boot="$tmp_dir/synthetic-boot.img"
synthetic_kernel="$tmp_dir/synthetic-kernel.bin"
patched_boot="$tmp_dir/patched-boot.img"
mkdir -p "$artifact_dir"
trap 'rm -rf "$tmp_dir"' EXIT

failures=0
fail() {
	printf 'FAIL: %s\n' "$1" >&2
	failures=$((failures + 1))
}

repo_files() {
	find "$repo_root" -path "$repo_root/.git" -prune -o -type f -print |
		LC_ALL=C sort
}

help_output=''
help_status=0
help_output=$(cd "$repo_root" && "$wrapper" --help 2>&1) || help_status=$?

(( help_status == 0 )) || fail "./build_a6060_fscrypt.sh --help exited with status $help_status"
for option in --clean --build --package; do
	grep -qF -- "$option" <<<"$help_output" ||
		fail "--help must document $option"
done

grep -q 'CC="\$clang"' "$wrapper" ||
	fail 'the build must pass the pinned local clang through CC'

clean_status=0
(
	cd "$repo_root" || exit 1
	"$wrapper" --clean --out-dir "$tmp_dir/out" --artifact-dir "$artifact_dir"
) >/dev/null 2>&1 || clean_status=$?
(( clean_status == 0 )) ||
	fail "--clean should exit zero after cleaning selected paths (status $clean_status)"

before=$(repo_files)
build_status=0
(
	cd "$repo_root" || exit 1
	"$wrapper" --build --stock-boot "$missing_stock_boot" --artifact-dir "$artifact_dir"
) >/dev/null 2>&1 || build_status=$?

(( build_status != 0 )) ||
	fail 'a build with a missing stock boot path must exit nonzero'
after=$(repo_files)
[[ "$before" == "$after" ]] ||
	fail 'the missing-input build must not create files anywhere outside the selected artifact directory'

python3 - "$synthetic_boot" "$synthetic_kernel" <<'PY'
import struct
import sys

boot_path, kernel_path = sys.argv[1:]
image_size = 67_108_864
kernel_file_offset = 0x1000
old_kernel_size = 12_288
header = bytearray(image_size)
header[:8] = b'ANDROID!'
struct.pack_into('<10I', header, 8,
                 old_kernel_size, 0x8000, 0, 0, 0, 0,
                 0x01e00000, 4096, 1, 0x12345678)
header[64:64 + len(b'synthetic-a6060-cmdline')] = b'synthetic-a6060-cmdline'
header[0x200000:0x200008] = b'KEEP-ME!'
header[0x8000:0x8008] = b'LOADADDR'
header[kernel_file_offset:kernel_file_offset + old_kernel_size] = b'A' * old_kernel_size
with open(boot_path, 'wb') as stream:
    stream.write(header)
with open(kernel_path, 'wb') as stream:
    stream.write(b'B' * 4_097)
PY

patch_status=0
python3 "$patcher" \
	--input "$synthetic_boot" \
	--kernel "$synthetic_kernel" \
	--output "$patched_boot" >/dev/null 2>&1 || patch_status=$?
(( patch_status == 0 )) ||
	fail 'boot patcher must replace a valid synthetic A6060 boot image'

if (( patch_status == 0 )); then
	python3 - "$patched_boot" <<'PY' || fail 'boot patcher output failed the header/payload audit'
import struct
import sys

boot_path = sys.argv[1]
with open(boot_path, 'rb') as stream:
    image = stream.read()
assert len(image) == 67_108_864
assert image[:8] == b'ANDROID!'
fields = struct.unpack_from('<10I', image, 8)
assert fields[0] == 4_097
assert fields[1:] == (0x8000, 0, 0, 0, 0, 0x01e00000, 4096, 1, 0x12345678)
assert image[0x1000:0x1000 + 4_097] == b'B' * 4_097
assert image[0x1000 + 4_097:0x1000 + 12_288] == b'\0' * (12_288 - 4_097)
assert image[0x8000:0x8008] == b'LOADADDR'
assert image[0x200000:0x200008] == b'KEEP-ME!'
assert image[64:64 + len(b'synthetic-a6060-cmdline')] == b'synthetic-a6060-cmdline'
PY
fi

package_status=0
"$wrapper" --package \
	--stock-boot "$synthetic_boot" \
	--kernel-image "$synthetic_kernel" \
	--artifact-dir "$artifact_dir" >/dev/null 2>&1 || package_status=$?
(( package_status == 0 )) ||
	fail 'wrapper --package must create a plain boot tar from valid inputs'
[[ -f "$artifact_dir/boot.img" ]] ||
	fail 'wrapper --package must write boot.img under the selected artifact directory'
[[ -f "$artifact_dir/boot_A6060ZCS3CWE1_fscrypt.tar" ]] ||
	fail 'wrapper --package must write the plain Odin tar under the selected artifact directory'
if [[ -f "$artifact_dir/boot_A6060ZCS3CWE1_fscrypt.tar" ]]; then
	[[ "$(tar -C "$artifact_dir" -tf "$artifact_dir/boot_A6060ZCS3CWE1_fscrypt.tar")" == 'boot.img' ]] ||
		fail 'plain Odin tar must contain exactly boot.img'
fi

if (( failures > 0 )); then
	printf '%d build contract check(s) failed\n' "$failures" >&2
	exit 1
fi

printf 'A6060 build wrapper contracts: PASS\n'
