# A60 ReSukiSU SUSFS Extended 构建记录

本文记录 `a60-resukisu-susfs-extended` 分支上已经实际使用过的 A6060
内核和纯 Odin tar 构建流程。构建只在本地完成，不执行 ADB、Odin 或设备
分区写入。

## 构建目标

- 内核：Android 4.14.190，arm64
- 设备：Samsung A6060 / A60Q，固件标识 `A6060ZCS3CWE1`
- 基线：当前分支的三星 SM6150 内核、ReSukiSU SUSFS v2.1.0
- 输出：替换原厂 boot kernel 的 `boot.img`，以及只包含该文件的纯 tar
- 镜像处理：保留原厂 boot 参数和 DTB；不添加 AVB footer、vbmeta、MD5
  后缀或额外的 72 MB 填充

当前 extended fragment 明确关闭以下功能；它们没有被包含在本次已验证的
镜像中：

```text
# CONFIG_KSU_SUSFS_OPEN_REDIRECT is not set
# CONFIG_KSU_SUSFS_SUS_MAP is not set
# CONFIG_OVERLAY_FS is not set
```

## 固定的本地工具链和输入

构建使用仓库现有工具，不在构建过程中下载 Gradle、NDK 或其他工具：

```text
Clang:
/home/liaic/CVERoot/android_kernel_samsung_sm6150/toolchain/llvm-arm-toolchain-ship/10.0/bin/clang

GCC/binutils:
/home/liaic/CVERoot/PLATFORM/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9/bin/aarch64-linux-android-

原厂 boot:
/home/liaic/CVERoot/a6060_work/boot.img

原厂 DTB:
/home/liaic/CVERoot/artifacts/a6060-oldkernel-first/stock-sm6150.dtb
/home/liaic/CVERoot/artifacts/a6060-oldkernel-first/stock-rtic.dtb
```

实际构建使用了 Clang 10.0.5、Android clang r377782c、GCC 4.9 和 GNU
binutils 2.27。构建日志记录的并行度为 `32`。

## 一键构建

在本 worktree 根目录执行：

```bash
bash tools/build_a60_resukisu_susfs_extended.sh \
  --clean --build --package --jobs 32
```

脚本的三个阶段如下：

1. `--clean` 只删除专用输出目录：
   `out-a60-resukisu-susfs-extended/`。
2. `--build` 复制提取的原厂 config，应用
   `arch/arm64/configs/a60_resukisu_susfs_extended.fragment`，执行
   `olddefconfig`，检查最终配置，然后运行 `make -j32 Image.gz`。
3. `--package` 将编译出的 `Image.gz` 与原厂 SM6150/RTIC DTB 组合成
   `Image.gz-dtb`，调用 `tools/a6060_bootimg.py` 替换原厂 boot kernel，
   再创建只含 `boot.img` 的 tar。

脚本固定使用以下关键环境参数：

```text
ARCH=arm64
CC=<本地 Clang 10>/clang
CROSS_COMPILE=<本地 GCC 4.9>/aarch64-linux-android-
CLANG_TRIPLE=aarch64-linux-gnu-
CONFIG_BUILD_ARM64_DT_OVERLAY=y
DTC_EXT=tools/dtc
```

## 配置检查

脚本在 `olddefconfig` 后拒绝生成结果，除非以下关键配置满足预期：

```text
CONFIG_64BIT=y
CONFIG_THREAD_INFO_IN_TASK=y
CONFIG_KSU=y
CONFIG_KSU_SUSFS=y
CONFIG_KSU_SUSFS_SUS_PATH=y
CONFIG_KSU_SUSFS_SUS_MOUNT=y
CONFIG_KSU_SUSFS_SUS_KSTAT=y
CONFIG_KSU_SUSFS_HAS_MAGIC_MOUNT=y
CONFIG_KSU_SUSFS_TRY_UMOUNT=y
CONFIG_KSU_SUSFS_AUTO_ADD_SUS_KSU_DEFAULT_MOUNT=y
CONFIG_KSU_SUSFS_AUTO_ADD_SUS_BIND_MOUNT=y
CONFIG_KSU_SUSFS_AUTO_ADD_TRY_UMOUNT_FOR_BIND_MOUNT=y
CONFIG_KSU_SUSFS_SPOOF_UNAME=y
CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y
CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG=y
CONFIG_KSU_SUSFS_ENABLE_LOG=y
```

同时保持 Manual Hook、Tracepoint Hook、OPEN_REDIRECT、SUS_MAP 和
OverlayFS 关闭，避免把尚未完成 A60 适配的功能混入已验证镜像。

## 镜像和 tar 检查

打包后使用以下命令检查结构：

```bash
python3 tools/a6060_bootimg.py --inspect \
  artifacts/a60-resukisu-susfs-extended/boot.img

tar -tf \
  artifacts/a60-resukisu-susfs-extended/boot_A6060ZCS3CWE1_resukisu_susfs_extended.tar
```

预期 tar 输出只有：

```text
boot.img
```

本次实际产物的关键值：

```text
Image.gz-dtb: 16,262,623 bytes
boot.img:     67,108,864 bytes
纯 tar:       67,112,960 bytes
ANDROID! magic
page size:    4096
header:       version 1
kernel offset: 0x1000
load address:  0x8000
```

校验和由脚本写入 `sha256sums.txt`，用于传输完整性检查；它不是写入
镜像尾部的 AVB 或 Odin MD5 数据。

## 产物目录

```text
artifacts/a60-resukisu-susfs-extended/
├── Image.gz-dtb
├── boot.img
├── boot_A6060ZCS3CWE1_resukisu_susfs_extended.tar
├── boot-info.txt
├── build.log
├── config.log
├── kernel.config
├── metadata.txt
├── package.log
├── sha256sums.txt
├── submodule-revision.txt
├── tar-list.txt
└── toolchain.txt
```

构建成功只说明内核完成编译并生成了符合脚本检查的镜像结构，不等于
A6060 在所有状态下都能启动，也不等于尚未启用的 OverlayFS、SUS_MAP 或
OPEN_REDIRECT 已经工作。刷写和实机验证必须单独进行，并保留可回退的
原厂 boot 镜像。
