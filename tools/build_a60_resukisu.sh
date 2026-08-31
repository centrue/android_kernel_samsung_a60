#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
common_git_dir=$(git -C "$repo_root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
if [[ -z "$common_git_dir" ]]; then
	printf 'error: run this script from an A71/A60 git checkout\n' >&2
	exit 2
fi
kernel_root=$(cd "$(dirname "$common_git_dir")" && pwd)
project_root=$(cd "$kernel_root/.." && pwd)

out_dir=${A60_OUT_DIR:-$repo_root/out}
artifact_dir=${A60_ARTIFACT_DIR:-$kernel_root/artifacts/a60-resukisu}
stock_boot=${A60_STOCK_BOOT:-$project_root/a6060_work/boot.img}
config_file=${A60_CONFIG:-$project_root/a6060_work/config_extracted}
stock_dtb=${A60_DTB:-$project_root/artifacts/a6060-oldkernel-first/stock-sm6150.dtb}
stock_rtic_dtb=${A60_RTIC_DTB:-$project_root/artifacts/a6060-oldkernel-first/stock-rtic.dtb}
cross_compile=${A60_CROSS_COMPILE:-$project_root/PLATFORM/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9/bin/aarch64-linux-android-}
clang=${A60_CLANG:-$project_root/android_kernel_samsung_sm6150/toolchain/llvm-arm-toolchain-ship/10.0/bin/clang}
jobs=${A60_JOBS:-$(nproc)}
ksu_commit=0b5efe9e0102c43ca5c41174d500f5a7080cd0c7
ksu_dir=$repo_root/KernelSU
kernel_image=${A60_KERNEL_IMAGE:-$artifact_dir/Image.gz-dtb}
kernel_image_override=0
[[ -n "${A60_KERNEL_IMAGE:-}" ]] && kernel_image_override=1

usage() {
	cat <<'EOF'
Usage: ./tools/build_a60_resukisu.sh [options]

With no options, clean only the selected A60 ReSukiSU output directories,
build the A6060 kernel, and create a plain Odin tar containing boot.img.
No AVB footer, vbmeta, md5 suffix, or APK is created.

Options:
  --clean                  remove this build's out/ and A60 artifact directory
  --build                  configure and build Image.gz-dtb
  --package                patch boot.img and create the plain Odin tar
  --artifact-dir PATH      artifact directory override
  --out-dir PATH           kernel output directory override
  --stock-boot PATH        known A6060 boot.img override
  --config PATH            extracted A6060 kernel config override
  --dtb PATH               known A6060 SM6150 DTB override
  --rtic-dtb PATH          known A6060 RTIC DTB override
  --kernel-image PATH      Image.gz-dtb input for --package
  --jobs N                 parallel make jobs (default: host CPU count)
  --help                   show this help
EOF
}

die() {
	printf 'error: %s\n' "$1" >&2
	exit 1
}

require_file() {
	[[ -f "$1" ]] || die "required file not found: $1"
}

require_executable() {
	[[ -x "$1" ]] || die "required executable not found: $1"
}

safe_clean_path() {
	local candidate
	candidate=$(cd "$(dirname "$1")" 2>/dev/null && pwd)/$(basename "$1") || return 1
	[[ -n "$candidate" && "$candidate" != / && "$candidate" != "$repo_root" && "$candidate" != "$kernel_root" && "$candidate" != "$project_root" ]]
}

clean_outputs() {
	safe_clean_path "$out_dir" || die "refusing to clean unsafe output path: $out_dir"
	safe_clean_path "$artifact_dir" || die "refusing to clean unsafe artifact path: $artifact_dir"
	rm -rf -- "$out_dir" "$artifact_dir"
}

preflight_common() {
	require_file "$stock_boot"
	require_file "$config_file"
	require_file "$stock_dtb"
	require_file "$stock_rtic_dtb"
	require_executable "${cross_compile}gcc"
	require_executable "${cross_compile}ld"
	require_executable "${cross_compile}objcopy"
	require_executable "$clang"
	[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || die "--jobs must be a positive integer: $jobs"
	[[ -f "$ksu_dir/kernel/Kbuild" ]] || die "ReSukiSU submodule is missing: $ksu_dir"
	[[ "$(git -C "$ksu_dir" rev-parse HEAD)" == "$ksu_commit" ]] ||
		die "ReSukiSU submodule is not pinned to $ksu_commit"
	[[ -L "$repo_root/drivers/kernelsu" ]] || die "drivers/kernelsu must be a symlink"
	[[ "$(readlink -f "$repo_root/drivers/kernelsu")" == "$(readlink -f "$ksu_dir/kernel")" ]] ||
		die "drivers/kernelsu does not point to the ReSukiSU kernel directory"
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
	preflight_common
	mkdir -p "$artifact_dir" "$out_dir"
	cp -- "$config_file" "$out_dir/.config"

	"$repo_root/scripts/config" --file "$out_dir/.config" \
		-e KSU \
		-e KSU_MANUAL_HOOK \
		-d KSU_TRACEPOINT_HOOK \
		-e KSU_MANUAL_HOOK_AUTO_SETUID_HOOK \
		-e KSU_MANUAL_HOOK_AUTO_INITRC_HOOK \
		-e KSU_MANUAL_HOOK_AUTO_INPUT_HOOK \
		-e KSU_MULTI_MANAGER_SUPPORT \
		-d KSU_SUSFS

	local make_config=(make -C "$repo_root" O="$out_dir" "${make_env[@]}" olddefconfig)
	run_logged "$artifact_dir/config.log" "${make_config[@]}"

	for expected in \
		CONFIG_KSU=y \
		CONFIG_KSU_MANUAL_HOOK=y \
		CONFIG_KSU_MANUAL_HOOK_AUTO_SETUID_HOOK=y \
		CONFIG_KSU_MANUAL_HOOK_AUTO_INITRC_HOOK=y \
		CONFIG_KSU_MANUAL_HOOK_AUTO_INPUT_HOOK=y \
		CONFIG_KSU_MULTI_MANAGER_SUPPORT=y \
		'# CONFIG_KSU_SUSFS is not set'; do
		grep -qxF "$expected" "$out_dir/.config" || die "final config missing: $expected"
	done
	if grep -qxF 'CONFIG_KSU_TRACEPOINT_HOOK=y' "$out_dir/.config"; then
		die 'tracepoint hook is incompatible with this non-GKI 4.14 target'
	fi

	printf 'reSukiSU_commit=%s\ncross_compile=%s\nclang=%s\njobs=%s\n' \
		"$ksu_commit" "$cross_compile" "$clang" "$jobs" >"$artifact_dir/toolchain.txt"
	local make_image=(make -C "$repo_root" O="$out_dir" "${make_env[@]}" -j"$jobs" Image.gz)
	run_logged "$artifact_dir/build.log" "${make_image[@]}"

	local compressed="$out_dir/arch/arm64/boot/Image.gz"
	require_file "$compressed"
	cat -- "$compressed" "$stock_dtb" "$stock_rtic_dtb" >"$artifact_dir/Image.gz-dtb"
	cp -- "$out_dir/.config" "$artifact_dir/kernel.config"
	printf 'image_gz_size=%s\nstock_dtb_size=%s\nstock_rtic_dtb_size=%s\nassembled_kernel_size=%s\n' \
		"$(stat -c '%s' "$compressed")" \
		"$(stat -c '%s' "$stock_dtb")" \
		"$(stat -c '%s' "$stock_rtic_dtb")" \
		"$(stat -c '%s' "$artifact_dir/Image.gz-dtb")" >"$artifact_dir/metadata.txt"
}

package_boot() {
	preflight_common
	require_file "$kernel_image"
	command -v python3 >/dev/null 2>&1 || die 'required command not found: python3'
	mkdir -p "$artifact_dir"
	local boot_image="$artifact_dir/boot.img"
	local tarball="$artifact_dir/boot_A6060ZCS3CWE1_resukisu.tar"
	run_logged "$artifact_dir/package.log" python3 "$repo_root/tools/a6060_bootimg.py" \
		--input "$stock_boot" --kernel "$kernel_image" --output "$boot_image"
	python3 "$repo_root/tools/a6060_bootimg.py" --inspect "$boot_image" >"$artifact_dir/boot-info.txt"
	tar -C "$artifact_dir" -cf "$tarball" boot.img
	tar -C "$artifact_dir" -tf "$tarball" >"$artifact_dir/tar-list.txt"
	sha256sum "$kernel_image" "$boot_image" "$tarball" >"$artifact_dir/sha256sums.txt"
	printf 'boot_size=%s\ntar_size=%s\n' \
		"$(stat -c '%s' "$boot_image")" \
		"$(stat -c '%s' "$tarball")" >>"$artifact_dir/metadata.txt"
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
