#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
common_git_dir=$(git -C "$repo_root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
[[ -n "$common_git_dir" ]] || { printf 'error: run from a git checkout\n' >&2; exit 2; }
kernel_root=$(cd "$(dirname "$common_git_dir")" && pwd)
project_root=$(cd "$kernel_root/.." && pwd)

out_dir=${A60_SUSFS_EXTENDED_OUT_DIR:-$repo_root/out-a60-resukisu-susfs-extended}
artifact_dir=${A60_SUSFS_EXTENDED_ARTIFACT_DIR:-$kernel_root/out/a60-resukisu-susfs-extended}
fragment=${A60_SUSFS_EXTENDED_FRAGMENT:-$repo_root/arch/arm64/configs/a60_resukisu_susfs_extended.fragment}
stock_boot=${A60_STOCK_BOOT:-$project_root/a6060_work/boot.img}
config_file=${A60_CONFIG:-$project_root/a6060_work/config_extracted}
stock_dtb=${A60_DTB:-$project_root/artifacts/a6060-oldkernel-first/stock-sm6150.dtb}
stock_rtic_dtb=${A60_RTIC_DTB:-$project_root/artifacts/a6060-oldkernel-first/stock-rtic.dtb}
cross_compile=${A60_CROSS_COMPILE:-$project_root/PLATFORM/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9/bin/aarch64-linux-android-}
clang=${A60_CLANG:-$project_root/android_kernel_samsung_sm6150/toolchain/llvm-arm-toolchain-ship/10.0/bin/clang}
jobs=${A60_JOBS:-$(nproc)}
kernel_image=${A60_SUSFS_EXTENDED_KERNEL_IMAGE:-$artifact_dir/Image.gz-dtb}
kernel_image_override=0
[[ -n "${A60_SUSFS_EXTENDED_KERNEL_IMAGE:-}" ]] && kernel_image_override=1

usage() {
	cat <<'EOF'
Usage: tools/build_a60_resukisu_susfs_extended.sh [options]

Build the A6060 SUSFS extended profile with the existing local Clang 10/GCC
4.9 environment and create a plain Odin tar containing only boot.img.

Options:
  --clean                  remove only this build's dedicated output directory
  --build                  configure and build Image.gz
  --package                create boot.img and the plain Odin tar
  --artifact-dir PATH      override artifact directory
  --out-dir PATH           override dedicated kernel output directory
  --stock-boot PATH        override stock A6060 boot.img
  --config PATH            override extracted stock config
  --dtb PATH               override stock SM6150 DTB
  --rtic-dtb PATH          override stock RTIC DTB
  --kernel-image PATH      use a supplied Image.gz-dtb for --package
  --jobs N                 parallel make jobs
  --help                   show this help
EOF
}

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
require_file() { [[ -f "$1" ]] || die "required file not found: $1"; }
require_executable() { [[ -x "$1" ]] || die "required executable not found: $1"; }

safe_clean_path() {
	local candidate
	candidate=$(cd "$(dirname "$1")" 2>/dev/null && pwd)/$(basename "$1") || return 1
	[[ -n "$candidate" && "$candidate" != / && "$candidate" != "$repo_root" &&
		"$candidate" != "$kernel_root" && "$candidate" != "$project_root" ]]
}

clean_outputs() {
	safe_clean_path "$out_dir" || die "refusing to clean unsafe output path: $out_dir"
	rm -rf -- "$out_dir"
}

preflight() {
	require_file "$fragment"
	require_file "$stock_boot"
	require_file "$config_file"
	require_file "$stock_dtb"
	require_file "$stock_rtic_dtb"
	require_file "$repo_root/scripts/config"
	require_executable "${cross_compile}gcc"
	require_executable "${cross_compile}ld"
	require_executable "${cross_compile}objcopy"
	require_executable "$clang"
	[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || die "--jobs must be positive: $jobs"
	[[ -f "$repo_root/KernelSU/kernel/Kbuild" ]] || die 'ReSukiSU submodule is missing'
	git -C "$repo_root/KernelSU" diff --quiet || die 'KernelSU has uncommitted compatibility changes; commit them first'
	[[ -L "$repo_root/drivers/kernelsu" ]] || die 'drivers/kernelsu must be a symlink'
	require_file "$repo_root/fs/susfs.c"
	require_file "$repo_root/include/linux/susfs.h"
	require_file "$repo_root/include/linux/susfs_def.h"
}

run_logged() {
	local log_file=$1
	shift
	set +e
	"$@" 2>&1 | tee "$log_file"
	local command_status=${PIPESTATUS[0]}
	set -e
	return "$command_status"
}

apply_fragment() {
	local line symbol value
	while IFS= read -r line || [[ -n "$line" ]]; do
		[[ -z "$line" ]] && continue
		case "$line" in
			CONFIG_*=y)
				symbol=${line#CONFIG_}
			symbol=${symbol%=y}
			"$repo_root/scripts/config" --file "$out_dir/.config" -e "$symbol"
				;;
			CONFIG_*=m)
				symbol=${line#CONFIG_}
				symbol=${symbol%=m}
			"$repo_root/scripts/config" --file "$out_dir/.config" -m "$symbol"
				;;
			CONFIG_*=n)
				symbol=${line#CONFIG_}
				symbol=${symbol%=n}
			"$repo_root/scripts/config" --file "$out_dir/.config" -d "$symbol"
				;;
			'# CONFIG_'*' is not set')
				symbol=${line#\# CONFIG_}
				symbol=${symbol% is not set}
			"$repo_root/scripts/config" --file "$out_dir/.config" -d "$symbol"
				;;
			\#* )
				;;
			*) die "unsupported fragment line: $line" ;;
		esac
	done <"$fragment"
}

make_env=(
	ARCH=arm64
	CROSS_COMPILE="$cross_compile"
	CC="$clang"
	CLANG_TRIPLE=aarch64-linux-gnu-
	DTC_EXT="$repo_root/tools/dtc"
	CONFIG_BUILD_ARM64_DT_OVERLAY=y
	KBUILD_BUILD_USER=liaic
	KBUILD_BUILD_HOST=localhost
)

write_submodule_revision() {
	{
		printf 'commit='; git -C "$repo_root/KernelSU" rev-parse HEAD
		git -C "$repo_root/KernelSU" show -s --format='subject=%s%ncommitter=%cI' HEAD
	} >"$artifact_dir/submodule-revision.txt"
}

check_final_config() {
	local expected
	for expected in \
		CONFIG_64BIT=y \
		CONFIG_THREAD_INFO_IN_TASK=y \
		CONFIG_KSU=y \
		CONFIG_KSU_SUSFS=y \
		CONFIG_KSU_SUSFS_SUS_PATH=y \
		CONFIG_KSU_SUSFS_SUS_MOUNT=y \
		CONFIG_KSU_SUSFS_SUS_KSTAT=y \
		CONFIG_KSU_SUSFS_HAS_MAGIC_MOUNT=y \
		CONFIG_KSU_SUSFS_SPOOF_UNAME=y \
		CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y \
		CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG=y \
		CONFIG_KSU_SUSFS_TRY_UMOUNT=y \
		CONFIG_KSU_SUSFS_AUTO_ADD_SUS_KSU_DEFAULT_MOUNT=y \
		CONFIG_KSU_SUSFS_AUTO_ADD_SUS_BIND_MOUNT=y \
		CONFIG_KSU_SUSFS_AUTO_ADD_TRY_UMOUNT_FOR_BIND_MOUNT=y \
		CONFIG_KSU_SUSFS_ENABLE_LOG=y \
		'# CONFIG_KSU_MANUAL_HOOK is not set' \
		'# CONFIG_KSU_TRACEPOINT_HOOK is not set' \
		'# CONFIG_KSU_SUSFS_OPEN_REDIRECT is not set' \
		'# CONFIG_KSU_SUSFS_SUS_MAP is not set' \
		'# CONFIG_OVERLAY_FS is not set'; do
		grep -qxF "$expected" "$out_dir/.config" || die "final config missing: $expected"
	done
}

build_kernel() {
	preflight
	mkdir -p "$out_dir" "$artifact_dir"
	cp -- "$config_file" "$out_dir/.config"
	apply_fragment

	local make_config=(make -C "$repo_root" O="$out_dir" "${make_env[@]}" olddefconfig)
	run_logged "$artifact_dir/config.log" "${make_config[@]}"
	check_final_config
	cp -- "$out_dir/.config" "$artifact_dir/kernel.config"
	write_submodule_revision
	{
		printf 'cross_compile=%s\nclang=%s\njobs=%s\n' "$cross_compile" "$clang" "$jobs"
		printf 'out_dir=%s\nartifact_dir=%s\n' "$out_dir" "$artifact_dir"
		printf 'stock_boot=%s\nstock_dtb=%s\nstock_rtic_dtb=%s\n' "$stock_boot" "$stock_dtb" "$stock_rtic_dtb"
	} >"$artifact_dir/toolchain.txt"

	local make_image=(make -C "$repo_root" O="$out_dir" "${make_env[@]}" -j"$jobs" Image.gz)
	run_logged "$artifact_dir/build.log" "${make_image[@]}"

	local compressed="$out_dir/arch/arm64/boot/Image.gz"
	require_file "$compressed"
	cat -- "$compressed" "$stock_dtb" "$stock_rtic_dtb" >"$artifact_dir/Image.gz-dtb"
	{
		printf 'image_gz_size=%s\n' "$(stat -c '%s' "$compressed")"
		printf 'stock_dtb_size=%s\n' "$(stat -c '%s' "$stock_dtb")"
		printf 'stock_rtic_dtb_size=%s\n' "$(stat -c '%s' "$stock_rtic_dtb")"
		printf 'assembled_kernel_size=%s\n' "$(stat -c '%s' "$artifact_dir/Image.gz-dtb")"
	} >"$artifact_dir/metadata.txt"
}

package_boot() {
	preflight
	require_file "$kernel_image"
	command -v python3 >/dev/null 2>&1 || die 'python3 is required'
	mkdir -p "$artifact_dir"
	local boot_image="$artifact_dir/boot.img"
	local tarball="$artifact_dir/boot_A6060ZCS3CWE1_resukisu_susfs_extended.tar"
	run_logged "$artifact_dir/package.log" python3 "$repo_root/tools/a6060_bootimg.py" \
		--input "$stock_boot" --kernel "$kernel_image" --output "$boot_image"
	python3 "$repo_root/tools/a6060_bootimg.py" --inspect "$boot_image" >"$artifact_dir/boot-info.txt"
	tar -C "$artifact_dir" -cf "$tarball" boot.img
	tar -C "$artifact_dir" -tf "$tarball" >"$artifact_dir/tar-list.txt"
	[[ "$(cat "$artifact_dir/tar-list.txt")" == boot.img ]] || die 'tar contains files other than boot.img'
	sha256sum "$kernel_image" "$boot_image" "$tarball" >"$artifact_dir/sha256sums.txt"
	{
		cat "$artifact_dir/metadata.txt" 2>/dev/null || true
		printf 'boot_size=%s\n' "$(stat -c '%s' "$boot_image")"
		printf 'tar_size=%s\n' "$(stat -c '%s' "$tarball")"
	} >"$artifact_dir/metadata.new"
	mv -- "$artifact_dir/metadata.new" "$artifact_dir/metadata.txt"
}

main() {
	local do_clean=0 do_build=0 do_package=0
	while (($#)); do
		case "$1" in
			--clean) do_clean=1; shift ;;
			--build) do_build=1; shift ;;
			--package) do_package=1; shift ;;
			--artifact-dir) (($# >= 2)) || die "$1 requires a path"; artifact_dir=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); shift 2 ;;
			--out-dir) (($# >= 2)) || die "$1 requires a path"; out_dir=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); shift 2 ;;
			--stock-boot) (($# >= 2)) || die "$1 requires a path"; stock_boot=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); shift 2 ;;
			--config) (($# >= 2)) || die "$1 requires a path"; config_file=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); shift 2 ;;
			--dtb) (($# >= 2)) || die "$1 requires a path"; stock_dtb=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); shift 2 ;;
			--rtic-dtb) (($# >= 2)) || die "$1 requires a path"; stock_rtic_dtb=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); shift 2 ;;
			--kernel-image) (($# >= 2)) || die "$1 requires a path"; kernel_image=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); kernel_image_override=1; shift 2 ;;
			--jobs) (($# >= 2)) || die "$1 requires a number"; jobs=$2; shift 2 ;;
			--help|-h) usage; return 0 ;;
			*) die "unknown option: $1" ;;
		esac
	done
	if (( !kernel_image_override )); then
		kernel_image="$artifact_dir/Image.gz-dtb"
	fi
	if (( !do_clean && !do_build && !do_package )); then
		do_clean=1
		do_build=1
		do_package=1
	fi
	if (( do_clean )); then clean_outputs; fi
	if (( do_build )); then build_kernel; fi
	if (( do_package )); then package_boot; fi
}

main "$@"
