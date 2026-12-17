#!/bin/sh
# Build init against the Astia sysroot provided by the libc package.
#
# ASTIA_ARCH selects the target (x86_64 default, aarch64).
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
sysroot=${ASTIA_SYSROOT:-/tmp/astia-zsh-build/sysroot}
crt0=${ASTIA_CRT0:-$sysroot/lib/crt0.o}
clang=${CLANG:-clang}
arch=${ASTIA_ARCH:-x86_64}
jobs=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)}
out=${INIT_BUILD:-$root/build}
linker_flag=-fuse-ld=lld

case "$arch" in
    x86_64)
        gnu_linker=
        target=${ASTIA_TARGET:-x86_64-unknown-elf}
        arch_flags=${ASTIA_ARCH_CFLAGS:--mno-red-zone}
        base_flag="-Wl,--image-base=${ASTIA_IMAGE_BASE:-0x40000000}"
        builtins_name=libclang_rt.builtins-x86_64.a
        ;;
    aarch64)
        gnu_linker=
        target=${ASTIA_TARGET:-aarch64-unknown-elf}
        arch_flags=${ASTIA_ARCH_CFLAGS:--mno-outline-atomics}
        base_flag="-Wl,--image-base=${ASTIA_IMAGE_BASE:-0x50000000}"
        builtins_name=libclang_rt.builtins-aarch64.a
        ;;
    i686)
        gnu_linker=
        target=${ASTIA_TARGET:-i686-linux-gnu}
        arch_flags=${ASTIA_ARCH_CFLAGS:--mstackrealign}
        base_flag="-Wl,--image-base=${ASTIA_IMAGE_BASE:-0x08048000}"
        builtins_name=libclang_rt.builtins-i386.a
        ;;
    mips)
        gnu_linker=mips-elf-gcc
        target=${ASTIA_TARGET:-mips-linux-gnu}
        arch_flags=${ASTIA_ARCH_CFLAGS:--mabi=32}
        base_flag="-Wl,-Ttext-segment=${ASTIA_IMAGE_BASE:-0x40000000}"
        builtins_name=libclang_rt.builtins-mips.a
        ;;
    armv7)
        gnu_linker=
        target=${ASTIA_TARGET:-armv7-linux-gnueabihf}
        arch_flags=${ASTIA_ARCH_CFLAGS:--march=armv7-a -marm -mfloat-abi=soft}
        base_flag="-Wl,--image-base=${ASTIA_IMAGE_BASE:-0x00010000}"
        builtins_name=libclang_rt.builtins-arm.a
        ;;
    sparc)
        gnu_linker=sparc-elf-gcc
        target=${ASTIA_TARGET:-sparc-linux-gnu}
        # The V8 CPU rejects V9-only encodings, and there is no hardware
        # quad FPU on V8; the soft-quad runtime comes from libc.
        arch_flags=${ASTIA_ARCH_CFLAGS:--mcpu=v8}
        base_flag="-Wl,-Ttext-segment=${ASTIA_IMAGE_BASE:-0x40000000}"
        builtins_name=libclang_rt.builtins-sparc.a
        ;;
    mips64)
        # ASTIA_BUILTINS must supply N64 soft-float helpers: there is no
        # compiler-rt/libgcc for mips64 here (the local mips64-elf toolchain
        # has an elf32-only ld and ELF32/O64 libgcc).  See astialibc
        # tools/mips64-softfp-builtins.sh for the reproducible recipe.
        gnu_linker=
        target=${ASTIA_TARGET:-mips64-linux-gnuabi64}
        arch_flags=${ASTIA_ARCH_CFLAGS:--mabi=64 -ftls-model=local-exec}
        base_flag="-Wl,--image-base=${ASTIA_IMAGE_BASE:-0x40000000} -Wl,--gc-sections"
        builtins_name=libclang_rt.builtins-mips64.a
        ;;
    sparc64)
        gnu_linker=
        # lld has no SPARC backend: link with the GNU bfd linker directly.
        linker_flag=-fuse-ld="${ASTIA_SPARC64_LD:-$(command -v sparc64-elf-ld || echo sparc64-elf-ld)}"
        target=${ASTIA_TARGET:-sparcv9-linux-gnu}
        arch_flags=${ASTIA_ARCH_CFLAGS:--m64 -mcpu=v9}
        base_flag="-Wl,-Ttext-segment=${ASTIA_IMAGE_BASE:-0x50000000}"
        builtins_name=libclang_rt.builtins-sparc64.a
        ;;
    *)
        echo "init: unknown ASTIA_ARCH '$arch'" >&2
        exit 1
        ;;
esac

resource_dir=$($clang --target="$target" -print-resource-dir)
builtins=${ASTIA_BUILTINS:-}
if [ -z "$builtins" ]; then
    builtins=$(find "$resource_dir" -name "$builtins_name" -print -quit 2>/dev/null || true)
fi
if [ -z "$builtins" ] && [ "$arch" = aarch64 ]; then
    builtins=$(aarch64-linux-gnu-gcc -print-libgcc-file-name)
fi
if [ -z "$builtins" ] && [ "$arch" = mips ]; then
    builtins=$(mips-elf-gcc -print-libgcc-file-name)
fi
if [ -z "$builtins" ] && [ "$arch" = sparc ]; then
    builtins=$(sparc-elf-gcc -print-libgcc-file-name)
fi
if [ -z "$builtins" ] && [ "$arch" = sparc64 ]; then
    builtins=$(sparc64-elf-gcc -print-libgcc-file-name)
fi
if [ -z "$builtins" ] && [ "$arch" = armv7 ]; then
    builtins=$(arm-none-eabi-gcc -print-libgcc-file-name)
fi

includes="-isystem $resource_dir/include -isystem $sysroot/lib/include -isystem $sysroot/include"

mkdir -p "$out/obj" "$out/bin"

for source in init.c; do
    $clang --target="$target" -ffreestanding -fno-builtin -fno-pic -fno-pie \
        -fno-stack-protector -fno-asynchronous-unwind-tables $arch_flags \
        -nostdinc $includes -I"$root" \
        -c "$root/$source" -o "$out/obj/${source%.c}.o"
done

if [ -n "$gnu_linker" ]; then
    # lld either rejects the target's libgcc objects (MIPS) or has no
    # backend at all (SPARC), so the final link goes through the GNU bfd
    # linker driven by the cross gcc.
    $gnu_linker $arch_flags -nostdlib -nostartfiles -nodefaultlibs -static \
        -Wl,-e,_start $base_flag -o "$out/bin/init" \
        "$crt0" "$out"/obj/*.o "$sysroot/lib/libastia_libc.a" "$builtins"
else
    $clang --target="$target" -ffreestanding -fno-builtin -fno-pic -fno-pie \
        -fno-stack-protector -fno-asynchronous-unwind-tables $arch_flags \
        -nostdinc $includes $linker_flag \
        -nostdlib -nostartfiles -nodefaultlibs -static -Wl,-no-pie -Wl,-e,_start \
        $base_flag -o "$out/bin/init" \
        "$crt0" "$out"/obj/*.o "$sysroot/lib/libastia_libc.a" "$builtins"
fi

echo "built init: $out/bin/init"
