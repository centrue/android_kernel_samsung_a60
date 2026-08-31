# A71 A6060 fscrypt Compatibility Design

## Goal

Port only the Samsung fscrypt compatibility behavior needed for the A6060's
legacy `IV_INO_LBLK_32` policy, then make kernel compilation and A6060 Odin
boot-package creation reproducible from one repository-local command.

## Evidence and scope

The A71 4.14.190 tree already contains the generic fscrypt implementation,
`FSCRYPT_MODE_PRIVATE`, inline crypto, and generic `IV_INO_LBLK_32` support.
Its v1 policy validation nevertheless rejects flag `0x10`, which matches the
observed A6060 boot failure. The Samsung SM6150 tree contains a broader A705
import, but only a small subset differs in the existing A71 files and is
relevant to this compatibility problem.

The port is limited to these existing files:

- `fs/crypto/policy.c`: accept v1 `IV_INO_LBLK_32`, compare private policies
  with the Samsung-compatible flag handling, and update inherited contexts
  according to the detected storage type.
- `fs/crypto/crypto.c`: use the Samsung private-mode inline-crypto IV rules.
- `fs/crypto/inline_crypt.c`: expose the existing storage-type resolver to
  the policy code.
- `fs/crypto/fscrypt_private.h`: declare the resolver for inline-crypto and
  provide the non-inline fallback.
- `fs/crypto/keysetup_v1.c`: derive and cache the hashed inode value required
  by the v1 `IV_INO_LBLK_32` path.

The port will not copy the A705 SDP/Knox files, add a new security subsystem,
change unrelated device drivers, or alter the A6060 DTB solely to solve
fscrypt compatibility.

## Build and packaging design

Add one repository-local wrapper, `build_a6060_fscrypt.sh`, with explicit
subcommands/options:

- `--clean`: remove only this checkout's generated kernel output and the
  selected build artifact directory.
- `--build`: configure and build the A6060-compatible kernel with the existing
  local Android GCC/Clang toolchains, using a job count derived from the host.
- `--package`: replace the kernel payload in the known-good A6060 boot image
  while preserving its header, ramdisk, command line, page size, offsets, and
  A6060 DTB inputs, then create a plain Odin tar containing `boot.img`.
- no option: run clean, build, and package in order for a fresh reproducible
  result.

The script will fail if required inputs or local tools are absent. It will not
add AVB footers, pad the image to an invented partition size, create vbmeta,
flash a device, or reboot a device. Outputs and logs will be stored below a
repository-local `artifacts/a6060-fscrypt/` directory.

## Test design

Tests will be written before production changes and will initially fail:

1. A source-level regression test proves the A71 v1 policy check allows
   `FSCRYPT_POLICY_FLAG_IV_INO_LBLK_32` while retaining rejection of unknown
   flags.
2. A source-level regression test proves the Samsung private-mode IV and
   hashed-inode hooks are present and the storage resolver has the required
   declaration/export pair.
3. A build-script test proves the wrapper exposes the documented commands,
   refuses missing input paths, and writes only under the selected artifact
   directory.
4. A package audit checks the resulting boot image size/header parameters and
   the Odin tar member name and size. It does not claim device boot success.

After the tests demonstrate the expected red state, the minimal source port
and wrapper will be implemented. Verification will include the source tests,
the complete kernel build, boot-image inspection, tar inspection, SHA-256
recording, and a clean worktree/status check. Device flashing and runtime
compatibility with the already-erased old `/data` are outside this build turn.

## Validation boundary

A successful build proves only that the selected A71 checkout compiles and
that the package has the expected static structure. It does not prove that
the A6060 stock encrypted data policy is fully compatible, because the old
data was formatted and is no longer available for a direct regression test.

