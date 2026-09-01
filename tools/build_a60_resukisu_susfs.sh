#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
common_git_dir=$(git -C "$repo_root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
[[ -n "$common_git_dir" ]] || { printf 'error: run from a git checkout\n' >&2; exit 2; }
kernel_root=$(cd "$(dirname "$common_git_dir")" && pwd)
project_root=$(cd "$kernel_root/.." && pwd)

out_dir=${A60_SUSFS_OUT_DIR:-$repo_root/out-a60-resukisu-suspath-v2.1.0}
artifact_dir=${A60_SUSFS_ARTIFACT_DIR:-$kernel_root/artifacts/a60-resukisu-suspath-v2.1.0}
stock_boot=${A60_STOCK_BOOT:-$project_root/a6060_work/boot.img}
config_file=${A60_CONFIG:-$project_root/a6060_work/config_extracted}
stock_dtb=${A60_DTB:-$project_root/artifacts/a6060-oldkernel-first/stock-sm6150.dtb}
stock_rtic_dtb=${A60_RTIC_DTB:-$project_root/artifacts/a6060-oldkernel-first/stock-rtic.dtb}
cross_compile=${A60_CROSS_COMPILE:-$project_root/PLATFORM/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9/bin/aarch64-linux-android-}
clang=${A60_CLANG:-$project_root/android_kernel_samsung_sm6150/toolchain/llvm-arm-toolchain-ship/10.0/bin/clang}
jobs=${A60_JOBS:-$(nproc)}
kernel_image=${A60_SUSFS_KERNEL_IMAGE:-$artifact_dir/Image.gz-dtb}
kernel_image_override=0
[[ -n "${A60_SUSFS_KERNEL_IMAGE:-}" ]] && kernel_image_override=1
ksu_commit=0b5efe9e0102c43ca5c41174d500f5a7080cd0c7

usage() {
	cat <<'EOF'
Usage: ./tools/build_a60_resukisu_susfs.sh [--profile suspath-v2.1.0] [options]

Build the A6060 SUS_PATH/SUS_MOUNT/SUS_KSTAT v2.1.0 profile with the fixed
local Android toolchain and make a plain Odin tar containing only boot.img.
No signing or verification footer is added by this script.

Options:
  --profile suspath-v2.1.0 select the full core SUSFS profile
  --clean                  remove this build's selected out/artifact paths
  --build                  configure and build Image.gz-dtb
  --package                make the plain boot tar
  --artifact-dir PATH      override artifact directory
  --out-dir PATH           override kernel output directory
  --stock-boot PATH        override stock A6060 boot.img
  --config PATH            override extracted stock config
  --dtb PATH               override stock SM6150 DTB
  --rtic-dtb PATH          override stock RTIC DTB
  --kernel-image PATH      use a supplied Image.gz-dtb for packaging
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
	require_file "$stock_boot"
	require_file "$config_file"
	require_file "$stock_dtb"
	require_file "$stock_rtic_dtb"
	require_executable "${cross_compile}gcc"
	require_executable "${cross_compile}ld"
	require_executable "${cross_compile}objcopy"
	require_executable "$clang"
	[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || die "--jobs must be positive: $jobs"
	[[ -f "$repo_root/KernelSU/kernel/Kbuild" ]] || die 'ReSukiSU submodule is missing'
	[[ "$(git -C "$repo_root/KernelSU" rev-parse HEAD)" == "$ksu_commit" ]] ||
		die "ReSukiSU submodule is not pinned to $ksu_commit"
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
	local status=${PIPESTATUS[0]}
	set -e
	return "$status"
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

build_kernel() {
	preflight
	mkdir -p "$out_dir" "$artifact_dir"
	cp -- "$config_file" "$out_dir/.config"

	"$repo_root/scripts/config" --file "$out_dir/.config" \
		-e KSU \
		-d KSU_TRACEPOINT_HOOK \
		-d KSU_MANUAL_HOOK \
		-e KSU_SUSFS \
		-e KSU_SUSFS_SUS_PATH \
		-e KSU_SUSFS_SUS_MOUNT \
		-e KSU_SUSFS_SUS_KSTAT \
		-d KSU_SUSFS_SPOOF_UNAME \
		-e KSU_SUSFS_ENABLE_LOG \
		-d KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS \
		-d KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG \
		-d KSU_SUSFS_OPEN_REDIRECT \
		-d KSU_SUSFS_SUS_MAP \
		-d OVERLAY_FS

	local make_config=(make -C "$repo_root" O="$out_dir" "${make_env[@]}" olddefconfig)
	run_logged "$artifact_dir/config.log" "${make_config[@]}"

	for expected in \
		CONFIG_64BIT=y \
		CONFIG_THREAD_INFO_IN_TASK=y \
		CONFIG_KSU=y \
		CONFIG_KSU_SUSFS=y \
		CONFIG_KSU_SUSFS_SUS_MOUNT=y \
		CONFIG_KSU_SUSFS_SUS_KSTAT=y \
		CONFIG_KSU_SUSFS_ENABLE_LOG=y \
		'# CONFIG_KSU_MANUAL_HOOK is not set' \
		'# CONFIG_KSU_TRACEPOINT_HOOK is not set' \
		CONFIG_KSU_SUSFS_SUS_PATH=y \
		'# CONFIG_KSU_SUSFS_SPOOF_UNAME is not set' \
		'# CONFIG_KSU_SUSFS_OPEN_REDIRECT is not set' \
		'# CONFIG_KSU_SUSFS_SUS_MAP is not set' \
		'# CONFIG_OVERLAY_FS is not set'; do
		grep -qxF "$expected" "$out_dir/.config" || die "final config missing: $expected"
	done
	if grep -qxF 'CONFIG_KPROBES=y' "$out_dir/.config"; then
		printf 'kprobes=enabled-in-stock-config\n' >"$artifact_dir/config-contract.txt"
	else
		printf 'kprobes=disabled-in-stock-config\n' >"$artifact_dir/config-contract.txt"
	fi

	printf 'profile=suspath-v2.1.0\nSUSFS_VERSION=v2.1.0\nreSukiSU_commit=%s\ncross_compile=%s\nclang=%s\njobs=%s\n' \
		"$ksu_commit" "$cross_compile" "$clang" "$jobs" >"$artifact_dir/toolchain.txt"
	local make_image=(make -C "$repo_root" O="$out_dir" "${make_env[@]}" -j"$jobs" Image.gz)
	run_logged "$artifact_dir/build.log" "${make_image[@]}"

	local compressed="$out_dir/arch/arm64/boot/Image.gz"
	require_file "$compressed"
	cat -- "$compressed" "$stock_dtb" "$stock_rtic_dtb" >"$artifact_dir/Image.gz-dtb"
	cp -- "$out_dir/.config" "$artifact_dir/kernel.config"
	printf 'image_gz_size=%s\nstock_dtb_size=%s\nstock_rtic_dtb_size=%s\nassembled_kernel_size=%s\n' \
		"$(stat -c '%s' "$compressed")" "$(stat -c '%s' "$stock_dtb")" \
		"$(stat -c '%s' "$stock_rtic_dtb")" "$(stat -c '%s' "$artifact_dir/Image.gz-dtb")" \
		>"$artifact_dir/metadata.txt"
}

package_boot() {
	preflight
	require_file "$kernel_image"
	command -v python3 >/dev/null 2>&1 || die 'python3 is required'
	mkdir -p "$artifact_dir"
	local boot_image="$artifact_dir/boot.img"
	local tarball="$artifact_dir/boot_A6060ZCS3CWE1_resukisu_susfs_path.tar"
	run_logged "$artifact_dir/package.log" python3 "$repo_root/tools/a6060_bootimg.py" \
		--input "$stock_boot" --kernel "$kernel_image" --output "$boot_image"
	python3 "$repo_root/tools/a6060_bootimg.py" --inspect "$boot_image" >"$artifact_dir/boot-info.txt"
	tar -C "$artifact_dir" -cf "$tarball" boot.img
	tar -C "$artifact_dir" -tf "$tarball" >"$artifact_dir/tar-list.txt"
	sha256sum "$kernel_image" "$boot_image" "$tarball" >"$artifact_dir/sha256sums.txt"
	sed '/^boot_size=/d; /^tar_size=/d' "$artifact_dir/metadata.txt" >"$artifact_dir/.metadata.txt"
	printf 'boot_size=%s\ntar_size=%s\n' "$(stat -c '%s' "$boot_image")" \
		"$(stat -c '%s' "$tarball")" >>"$artifact_dir/.metadata.txt"
	mv -- "$artifact_dir/.metadata.txt" "$artifact_dir/metadata.txt"
}

main() {
	local do_clean=0 do_build=0 do_package=0 profile=''
	while (($#)); do
		case "$1" in
			--profile) (($# >= 2)) || die '--profile requires a value'; profile=$2; shift 2 ;;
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
	[[ -z "$profile" || "$profile" == suspath-v2.1.0 ]] || die "unsupported profile: $profile"
	if (( !kernel_image_override )); then kernel_image="$artifact_dir/Image.gz-dtb"; fi
	if (( !do_clean && !do_build && !do_package )); then do_clean=1; do_build=1; do_package=1; fi
	if (( do_clean )); then clean_outputs; fi
	if (( do_build )); then build_kernel; fi
	if (( do_package )); then package_boot; fi
}

main "$@"
