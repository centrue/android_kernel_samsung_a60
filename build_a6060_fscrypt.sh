#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
common_git_dir=$(git -C "$script_dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
if [[ -z "$common_git_dir" ]]; then
	printf 'error: run this script from an A71 git checkout\n' >&2
	exit 2
fi
kernel_root=$(cd "$(dirname "$common_git_dir")" && pwd)
project_root=$(cd "$kernel_root/.." && pwd)

out_dir=${A6060_OUT_DIR:-$script_dir/out}
artifact_dir=${A6060_ARTIFACT_DIR:-$script_dir/artifacts/a6060-fscrypt}
stock_boot=${A6060_STOCK_BOOT:-$project_root/a6060_work/boot.img}
config_file=${A6060_CONFIG:-$project_root/a6060_work/config_extracted}
stock_dtb=${A6060_DTB:-$project_root/artifacts/a6060-oldkernel-first/stock-sm6150.dtb}
stock_rtic_dtb=${A6060_RTIC_DTB:-$project_root/artifacts/a6060-oldkernel-first/stock-rtic.dtb}
cross_compile=${A6060_CROSS_COMPILE:-$project_root/PLATFORM/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9/bin/aarch64-linux-android-}
clang=${A6060_CLANG:-$project_root/android_kernel_samsung_sm6150/toolchain/llvm-arm-toolchain-ship/10.0/bin/clang}
jobs=${A6060_JOBS:-$(nproc)}
kernel_image=${A6060_KERNEL_IMAGE:-$artifact_dir/Image.gz-dtb}
kernel_image_override=0
[[ -n "${A6060_KERNEL_IMAGE:-}" ]] && kernel_image_override=1

usage() {
	cat <<'EOF'
Usage: ./build_a6060_fscrypt.sh [options]

With no options, clean the selected output, build the A6060 kernel, and create
a plain Odin tar containing boot.img.  No AVB footer, vbmeta, or md5 suffix is
created.

Options:
  --clean                  remove this checkout's out/ and selected artifacts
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
	[[ -n "$candidate" && "$candidate" != / && "$candidate" != "$script_dir" && "$candidate" != "$project_root" ]]
}

clean_outputs() {
	safe_clean_path "$out_dir" || die "refusing to clean unsafe output path: $out_dir"
	safe_clean_path "$artifact_dir" || die "refusing to clean unsafe artifact path: $artifact_dir"
	rm -rf -- "$out_dir" "$artifact_dir"
}

preflight_build() {
	require_file "$stock_boot"
	require_file "$config_file"
	require_file "$stock_dtb"
	require_file "$stock_rtic_dtb"
	require_executable "${cross_compile}gcc"
	require_executable "${cross_compile}ld"
	require_executable "${cross_compile}objcopy"
	require_executable "$clang"
	[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || die "--jobs must be a positive integer: $jobs"
}

preflight_package() {
	require_file "$stock_boot"
	require_file "$kernel_image"
	command -v python3 >/dev/null 2>&1 || die "required command not found: python3"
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

build_kernel() {
	preflight_build
	mkdir -p "$artifact_dir"
	mkdir -p "$out_dir"
	cp -- "$config_file" "$out_dir/.config"

	local make_env=(
		ARCH=arm64
		CROSS_COMPILE="$cross_compile"
		CC="$clang"
		CLANG_TRIPLE=aarch64-linux-gnu-
		DTC_EXT="$script_dir/tools/dtc"
		CONFIG_BUILD_ARM64_DT_OVERLAY=y
		KBUILD_BUILD_USER=liaic
		KBUILD_BUILD_HOST=localhost
	)
	local make_config=(make -C "$script_dir" O="$out_dir" "${make_env[@]}" olddefconfig)
	run_logged "$artifact_dir/config.log" "${make_config[@]}"

	local make_image=(make -C "$script_dir" O="$out_dir" "${make_env[@]}" -j"$jobs" Image.gz)
	# Match the known working A6060 build: clang 10.0.5 as CC, with the local
	# GCC 4.9 toolchain supplying the target binutils and headers.
	printf 'cross_compile=%s\nclang=%s\njobs=%s\n' "$cross_compile" "$clang" "$jobs" >"$artifact_dir/toolchain.txt"
	run_logged "$artifact_dir/build.log" "${make_image[@]}"

	local compressed="$out_dir/arch/arm64/boot/Image.gz"
	require_file "$compressed"
	cat -- "$compressed" "$stock_dtb" "$stock_rtic_dtb" >"$artifact_dir/Image.gz-dtb"
	printf 'image_gz_size=%s\nstock_dtb_size=%s\nstock_rtic_dtb_size=%s\nassembled_kernel_size=%s\n' \
		"$(stat -c '%s' "$compressed")" \
		"$(stat -c '%s' "$stock_dtb")" \
		"$(stat -c '%s' "$stock_rtic_dtb")" \
		"$(stat -c '%s' "$artifact_dir/Image.gz-dtb")" \
		>>"$artifact_dir/metadata.txt"
}

package_boot() {
	preflight_package
	mkdir -p "$artifact_dir"
	local boot_image="$artifact_dir/boot.img"
	local tarball="$artifact_dir/boot_A6060ZCS3CWE1_fscrypt.tar"
	run_logged "$artifact_dir/package.log" python3 "$script_dir/tools/a6060_bootimg.py" \
		--input "$stock_boot" --kernel "$kernel_image" --output "$boot_image"
	python3 "$script_dir/tools/a6060_bootimg.py" --inspect "$boot_image" >"$artifact_dir/boot-info.txt"
	tar -C "$artifact_dir" -cf "$tarball" boot.img
	tar -C "$artifact_dir" -tf "$tarball" >"$artifact_dir/tar-list.txt"
	sha256sum "$kernel_image" "$boot_image" "$tarball" >"$artifact_dir/sha256sums.txt"
	printf 'boot_size=%s\ntar_size=%s\n' \
		"$(stat -c '%s' "$boot_image")" \
		"$(stat -c '%s' "$tarball")" \
		>>"$artifact_dir/metadata.txt"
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
	if (( do_clean )); then
		clean_outputs
	fi
	if (( do_build )); then
		build_kernel
	fi
	if (( do_package )); then
		package_boot
	fi
}

main "$@"
