#!/bin/bash
# Run from any directory. See README.md for the one-time SDK/toolchain setup.
set -euo pipefail

platform_dir=$(cd "$(dirname "$0")" && pwd -P)
repo_root=$(cd "$platform_dir/../../.." && pwd -P)
cd "$repo_root"
archs=("$@")
if [[ $# == 0 ]]; then archs=(x86_64 aarch64); fi

die() { echo "$*" >&2; exit 1; }
for arch in "${archs[@]}"; do
    case "$arch" in x86_64|aarch64) ;; *) die "Usage: $0 [x86_64|aarch64 ...]";; esac
done
for tool in cargo cargo-xwin cargo-clippy rustc python3 cmake ninja clang clang-cl lld-link llvm-ar llvm-lib llvm-rc llvm-ranlib; do
    command -v "$tool" >/dev/null || die "Missing $tool on PATH. See $platform_dir/README.md"
done
export XWIN_CACHE_DIR="${XWIN_CACHE_DIR:-$HOME/Library/Caches/kiteclef-msvc/xwin}"
marker="$XWIN_CACHE_DIR/xwin/DONE"
[[ -r "$marker" ]] || die "Prepare the licensed Windows SDK/CRT cache at $XWIN_CACHE_DIR as described in README.md."
cached_archs=$(head -n 1 "$marker")
for arch in "${archs[@]}"; do
    [[ " $cached_archs " == *" $arch "* ]] || die "The SDK/CRT cache does not contain $arch."
    [[ -d "$(rustc --print target-libdir --target "$arch-pc-windows-msvc")" ]] || die "Missing Rust target $arch-pc-windows-msvc."
    if [[ $arch == x86_64 ]]; then command -v nasm >/dev/null || die "OpenH264 x64 needs NASM on PATH."; fi
done

export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$platform_dir/target/msvc-check}"
mkdir -p "$CARGO_TARGET_DIR"
CARGO_TARGET_DIR=$(cd "$CARGO_TARGET_DIR" && pwd -P)
export CARGO_PROFILE_DEV_DEBUG="${CARGO_PROFILE_DEV_DEBUG:-0}" CARGO_INCREMENTAL="${CARGO_INCREMENTAL:-0}"
opus_source=$(cargo metadata --locked --format-version 1 --filter-platform "${archs[0]}-pc-windows-msvc" |
    python3 -c 'import json, pathlib, sys
packages = [p for p in json.load(sys.stdin)["packages"] if p["name"] == "audiopus_sys"]
if len(packages) != 1:
    sys.exit("Expected exactly one locked audiopus_sys package")
print(pathlib.Path(packages[0]["manifest_path"]).parent / "opus")')

# xwin exports target-specific compiler and linker settings. Keep each set in its own process.
check_arch() (
    arch=$1
    target="$arch-pc-windows-msvc"
    echo "Checking MSVC target $target"
    xwin_env=$(cargo xwin env --locked --target "$target" --cross-compiler clang-cl --xwin-arch "$arch")
    eval "$xwin_env"
    if [[ $arch == aarch64 ]]; then
        # ring selects GNU-style clang on ARM64. -I also works in clang-cl.
        export CFLAGS_aarch64_pc_windows_msvc="${CFLAGS_aarch64_pc_windows_msvc//\/imsvc /-I}"
    fi
    toolchain_var="CMAKE_TOOLCHAIN_FILE_${target//-/_}"
    opus_dir="$CARGO_TARGET_DIR/opus/$target"
    cmake --fresh -S "$opus_source" -B "$opus_dir/build" -G Ninja \
        -DCMAKE_TOOLCHAIN_FILE="${!toolchain_var}" -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        -DCMAKE_PROJECT_INCLUDE="$platform_dir/opus-clang-cl.cmake" -DCMAKE_BUILD_TYPE=Release \
        -DBUILD_SHARED_LIBS=OFF -DCMAKE_INSTALL_PREFIX="$opus_dir/install"
    cmake --build "$opus_dir/build"
    cmake --install "$opus_dir/build"
    export LIBOPUS_LIB_DIR="$opus_dir/install" OPUS_STATIC=1 OPUS_NO_PKG=1

    for manifest in "$repo_root/Cargo.toml" "$platform_dir/gamepad/Cargo.toml"; do
        args=(--manifest-path "$manifest" --locked --workspace --all-targets --target "$target")
        cargo check "${args[@]}"
        cargo clippy "${args[@]}" -- -D warnings
    done
)
for arch in "${archs[@]}"; do check_arch "$arch"; done
