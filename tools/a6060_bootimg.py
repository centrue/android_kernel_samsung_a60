#!/usr/bin/env python3
"""Replace the kernel payload in the known A6060 Android boot container."""

from __future__ import annotations

import argparse
import os
import struct
import sys
import tempfile
from pathlib import Path


BOOT_MAGIC = b"ANDROID!"
BOOT_SIZE = 67_108_864
KERNEL_LOAD_ADDRESS = 0x8000
PAGE_SIZE = 4096
HEADER_VERSION = 1


def align(value: int, alignment: int) -> int:
    return (value + alignment - 1) // alignment * alignment


def read_header(image: bytes) -> tuple[int, tuple[int, ...]]:
    if len(image) != BOOT_SIZE:
        raise ValueError(f"input boot size is {len(image)}, expected {BOOT_SIZE}")
    if image[:8] != BOOT_MAGIC:
        raise ValueError("input is not an Android boot image")

    fields = struct.unpack_from("<10I", image, 8)
    kernel_size, kernel_addr, ramdisk_size, _ramdisk_addr, second_size, _second_addr, _tags_addr, page_size, header_version, _os_version = fields
    if kernel_addr != KERNEL_LOAD_ADDRESS:
        raise ValueError(
            f"boot kernel load address is 0x{kernel_addr:x}, "
            f"expected 0x{KERNEL_LOAD_ADDRESS:x}"
        )
    if page_size != PAGE_SIZE:
        raise ValueError(f"boot page size is {page_size}, expected {PAGE_SIZE}")
    if header_version != HEADER_VERSION:
        raise ValueError(
            f"boot header version is {header_version}, expected {HEADER_VERSION}"
        )
    if ramdisk_size or second_size:
        raise ValueError("A6060 input must not contain a ramdisk or second component")
    if kernel_size == 0:
        raise ValueError("boot image has an empty kernel payload")
    kernel_file_offset = page_size
    if kernel_file_offset + align(kernel_size, page_size) > len(image):
        raise ValueError("existing kernel payload exceeds the boot container")
    return kernel_size, fields


def inspect(path: Path) -> None:
    image = path.read_bytes()
    kernel_size, fields = read_header(image)
    print(f"path={path}")
    print(f"size={len(image)}")
    print(f"magic={image[:8].decode('ascii', errors='replace')}")
    print(f"kernel_file_offset=0x{fields[7]:x}")
    print(f"kernel_load_address=0x{fields[1]:x}")
    print(f"kernel_size={kernel_size}")
    print(f"ramdisk_size={fields[2]}")
    print(f"second_size={fields[4]}")
    print(f"page_size={fields[7]}")
    print(f"header_version={fields[8]}")


def replace_kernel(input_path: Path, kernel_path: Path, output_path: Path) -> None:
    image = bytearray(input_path.read_bytes())
    old_kernel_size, fields = read_header(image)
    kernel = kernel_path.read_bytes()
    if not kernel:
        raise ValueError("replacement kernel payload is empty")

    kernel_file_offset = fields[7]
    new_kernel_end = kernel_file_offset + align(len(kernel), fields[7])
    old_kernel_end = kernel_file_offset + align(old_kernel_size, fields[7])
    clear_end = max(old_kernel_end, new_kernel_end)
    if clear_end > len(image):
        raise ValueError("replacement kernel payload exceeds the boot container")

    image[kernel_file_offset:clear_end] = b"\0" * (clear_end - kernel_file_offset)
    image[kernel_file_offset : kernel_file_offset + len(kernel)] = kernel
    struct.pack_into("<I", image, 8, len(kernel))

    output_path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        mode="wb", dir=output_path.parent, prefix=f".{output_path.name}.", delete=False
    ) as stream:
        temporary_path = Path(stream.name)
        stream.write(image)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary_path, output_path)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", type=Path, help="known A6060 boot.img")
    parser.add_argument("--kernel", type=Path, help="replacement Image.gz-dtb")
    parser.add_argument("--output", type=Path, help="output boot.img")
    parser.add_argument("--inspect", type=Path, help="print and validate boot metadata")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    try:
        if args.inspect:
            inspect(args.inspect)
            return 0
        if not args.input or not args.kernel or not args.output:
            raise ValueError("--input, --kernel, and --output are required")
        replace_kernel(args.input, args.kernel, args.output)
    except (OSError, ValueError, struct.error) as error:
        print(f"a6060_bootimg.py: error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
