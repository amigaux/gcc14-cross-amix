#!/bin/bash
# build-cross.sh -- build a modern C and C++ cross compiler for AMIX.
#
# WHY THIS EXISTS
# ---------------
# AMIX's own toolchain is gcc 2.7.2.3: no C++ at all, no -m68060, no C99.  The
# port needs C++03, so a compiler has to be built either way -- and the same
# build hands us a modern C compiler for free.
#
# WHY --target=m68k-elf AND NOT A NEW m68k-amix TARGET
# ----------------------------------------------------
# GCC dropped every m68k SVR4 target years ago (GCC 14 has elf, netbsdelf,
# uclinux, linux, rtems and nothing else), so an "m68k-amix" triple would need a
# config.gcc patch we would then carry forever.  m68k-elf is close enough that
# one header covers the difference: it returns values the embedded way, and
# toolchain/amix-abi.h gives it AMIX's SVR4 convention instead -- pointers in
# %a0, structs in memory.  That header is appended to m68k-elf's tm_file below;
# everything else AMIX-specific lives in the specs and tools/amix-cc.sh.
#
# WHY m68k-elf RATHER THAN THE PACKAGED m68k-linux-gnu COMPILER
# -------------------------------------------------------------
# Debian's m68k-linux-gnu g++ cannot give us working C++ exceptions here: its
# libgcc_eh.a resolves _dl_find_object and the whole pthread_* family, none of
# which AMIX has.  Those come from the glibc-flavoured unwinder, which locates
# exception tables by asking the dynamic loader.  An elf target instead builds
# the registry unwinder, where crtbegin registers .eh_frame from .init at
# startup and no loader support is needed -- and --disable-threads turns the
# pthread locking into no-ops.  That is the whole reason to build our own.
#
# Usage:  toolchain/build-cross.sh [--jobs N]
# Reads AMIX_SYSROOT from config.sh; installs into $TC_PREFIX (see below).
set -e
cd "$(dirname "$0")/.."
REPO="$(pwd)"
[ -f config.sh ] || { echo "build-cross.sh: no config.sh" >&2; exit 1; }
. ./config.sh
: "${AMIX_SYSROOT:?set AMIX_SYSROOT in config.sh}"
[ -d "$AMIX_SYSROOT/usr/include" ] || { echo "build-cross.sh: no headers in $AMIX_SYSROOT/usr/include" >&2; exit 1; }
# SVR4.0 has no <stdint.h>, and GCC's own one for this target #include_next's
# the C library's, so without ours in the sysroot even <cstdint> fails and
# libstdc++ stops late in the build.  Checked here, before the long part.
[ -f "$AMIX_SYSROOT/usr/include/stdint.h" ] || {
	echo "build-cross.sh: no $AMIX_SYSROOT/usr/include/stdint.h -- copy compat/include/stdint.h there (tools/sync-sysroot.sh does this too)" >&2
	exit 1
}

TARGET=m68k-elf
TC_PREFIX="${TC_PREFIX:-$HOME/opt/m68k-amix}"
# The build tree is large and disposable.  /tmp is often a RAM-backed tmpfs
# smaller than the build needs; TC_WORK in config.sh moves it.
WORK="${TC_WORK:-/tmp/m68k-amix-build}"
# Free space the build tree needs, in MB (MiB).  Its measured peak was
# 3,774 MB, at the end of the build, at -j32 with GCC 15.2 as the host
# compiler; the size follows the host compiler's debug information more than
# the job count, so this asks for 6 GB.  See README.md, "What you need".
WORK_NEED_MB=6144
JOBS=$(nproc)
# Neither build needs its manuals, and texinfo is not installed here: without
# this, binutils dies in doc/bfd.info with "makeinfo: not found".
export MAKEINFO=true
[ "$1" = "--jobs" ] && JOBS="$2"

BINUTILS_VER=2.43.1
GCC_VER=14.2.0

mkdir -p "$WORK/src" "$TC_PREFIX"
export PATH="$TC_PREFIX/bin:$PATH"

fetch() {  # $1 = url, $2 = filename
	[ -f "$WORK/src/$2" ] && return 0
	echo "== fetching $2"
	curl -fL --retry 3 -o "$WORK/src/$2.part" "$1"
	mv "${WORK:?}/src/$2.part" "${WORK:?}/src/$2"
}

# Stops before a build when $WORK's filesystem has too little room, rather
# than with "No space left on device" in the middle of the GCC link.  The
# trees a rebuild deletes first count as free.  Checked once per run.
SPACE_CHECKED=
check_space() {
	[ -z "$SPACE_CHECKED" ] || return 0
	SPACE_CHECKED=1
	local free old
	free=$(df -Pk "$WORK" | awk 'NR == 2 { print int($4 / 1024) }')
	old=$(du -sk "$WORK/gcc-$GCC_VER" "$WORK/build-gcc" "$WORK/binutils-$BINUTILS_VER" "$WORK/build-binutils" 2>/dev/null |
		awk '{ s += $1 } END { print int(s / 1024) }')
	[ $((free + old)) -ge "$WORK_NEED_MB" ] || {
		echo "build-cross.sh: $WORK has $((free + old)) MB free, the build needs $WORK_NEED_MB MB -- set TC_WORK in config.sh to a directory with more room" >&2
		exit 1
	}
}
# A first build checks before anything is fetched; a rebuild of an existing
# prefix checks where GCC is rebuilt, below.
[ -f "$TC_PREFIX/$TARGET/lib/libstdc++.a" ] || check_space

# ---------------------------------------------------------------- binutils ---
# toolchain/patches/binutils-*.patch are applied to the release, in name order.
# binutils-pic-global-relocs.patch: m68k-elf gas turned a relocation against a
# global symbol defined in the same file into one against its section, even in
# -fPIC code, so a shared library's pointer to its own exported object could
# not be redirected to an executable's R_68K_COPY of it.  See docs/TOOLCHAIN.md,
# "A library's pointers to its own exported data".
# binutils-dynstr-needed-first.patch: ld puts DT_NEEDED, DT_SONAME and DT_RPATH
# names at the start of .dynstr, where AMIX's own ld puts them.  The runtime
# linker reads a dependency's NEEDED offsets in another object's string table
# when dlopen loads it; names at the end run past that table.  See
# docs/TOOLCHAIN.md, "Library names first in .dynstr".
#
# Done means built with the current patches: a prefix whose binutils predate a
# patch is rebuilt, as the compiler is for amix-abi.h and its patches below.
# libamixrt.so.1 is relinked by the new ld further down.
BINUTILS_STAMP="$TC_PREFIX/.binutils-patches.sha256"
BINUTILS_SUM=$(cat "$REPO"/toolchain/patches/binutils-*.patch | sha256sum | cut -d' ' -f1)
if [ ! -x "$TC_PREFIX/bin/$TARGET-ld" ] || [ "$(cat "$BINUTILS_STAMP" 2>/dev/null)" != "$BINUTILS_SUM" ]; then
	fetch "https://ftp.gnu.org/gnu/binutils/binutils-$BINUTILS_VER.tar.xz" "binutils-$BINUTILS_VER.tar.xz"
	rm -rf "${WORK:?}/binutils-${BINUTILS_VER:?}" "${WORK:?}/build-binutils"
	tar -C "$WORK" -xf "$WORK/src/binutils-$BINUTILS_VER.tar.xz"
	for p in "$REPO"/toolchain/patches/binutils-*.patch; do
		echo "== applying $(basename "$p")"
		patch -d "$WORK/binutils-$BINUTILS_VER" -p1 --forward < "$p"
	done
	mkdir -p "$WORK/build-binutils"
	cd "$WORK/build-binutils"
	"$WORK/binutils-$BINUTILS_VER/configure" \
		--target="$TARGET" --prefix="$TC_PREFIX" \
		--with-sysroot="$AMIX_SYSROOT" \
		--disable-nls --disable-werror --disable-gdb --disable-sim \
		--disable-libdecnumber --disable-readline
	make -j"$JOBS" MAKEINFO=true
	make install MAKEINFO=true
	cd "$WORK"
	# Reclaim the space before GCC needs it.
	rm -rf "${WORK:?}/build-binutils" "${WORK:?}/binutils-${BINUTILS_VER:?}"
	# Linked by the previous ld, so it is made again below.
	rm -f "$TC_PREFIX/$TARGET/lib/amixrt/libamixrt.so.1"
	echo "$BINUTILS_SUM" > "$BINUTILS_STAMP"
	echo "== binutils installed"
fi

# The specs' self_spec flags reach libgcc's, libstdc++'s and the compat
# layer's own compiles, so a prefix built with other specs gets a new
# runtime: forgetting the GCC stamp below rebuilds it.  The flag that made
# this necessary is -fno-fold-mem-offsets: GCC 14.2.0's fold-mem-offsets pass
# deleted an add whose register a memory-to-memory move's destination still
# used, so that store went one element too far, and the 1.1 libgcc.a has
# the fault in its unwinder.  gcc-0003-fold-mem-offsets-mem2mem.patch fixes
# the pass for anyone who turns it back on.  See docs/TOOLCHAIN.md,
# "fold-mem-offsets is off".  The stamp is written once the specs are in.
SPECS_STAMP="$TC_PREFIX/.install-specs.sha256"
SPECS_SUM=$(sha256sum "$REPO/toolchain/install-specs.sh" | cut -d' ' -f1)
[ "$(cat "$SPECS_STAMP" 2>/dev/null)" = "$SPECS_SUM" ] || rm -f "$TC_PREFIX/.gcc-inputs.sha256"

# --------------------------------------------------------------------- gcc ---
# Done means libstdc++ is installed, not that g++ is: install-gcc puts g++ in
# place long before libstdc++ is built, so a run that failed there left a g++
# behind, and testing for it made the next run skip everything and report
# success with no C++ library.
#
# Done also means built with the current toolchain/amix-abi.h and the current
# toolchain/patches/gcc-*.patch.  A compiler from before that header returns
# pointers in %d0 only, so it is rebuilt rather than kept: its libraries are
# wrong for every caller the new one compiles.  A compiler from before a patch
# is rebuilt for the same reason: the patch changes the code it generates.
#
# toolchain/patches/gcc-*.patch are applied to the release, in name order
# (numbered, so the order does not depend on the locale).
# gcc-0001-bset-bclr-mem-bit-number.patch: GCC PR target/126121.  bset/bclr
# on a memory byte use only the low 3 bits of a register bit number, and GCC
# modelled the full number, so `*p |= (char) (1 << n)` with n >= 8 set bit
# n & 7 instead of nothing.
# gcc-0002-bitfield-mem-offset-guard.patch: with 0001, `*p &= ~(1 << n)` on
# a byte fell to bfclr at offset 7 - n, which for n >= 8 clears a bit in the
# byte before *p; the memory bit-field patterns now take only a constant,
# non-negative offset.  Ours, not upstream's.
# gcc-0003-fold-mem-offsets-mem2mem.patch: see the specs stamp above.
# gcc-0004-narrow-compare-autoinc-mem.patch: combine narrowed an unsigned
# compare of a memory word to its high part and kept a post-increment
# address, so `lo[i] < 0x00200000` stepped two bytes per element.  Ours.
# See docs/TOOLCHAIN.md, "GCC carries two patches", and
# tools/check-bset-mem.py, which finds both forms in code built without them.
GCC_STAMP="$TC_PREFIX/.gcc-inputs.sha256"
GCC_SUM=$(cat "$REPO/toolchain/amix-abi.h" "$REPO"/toolchain/patches/gcc-*.patch | sha256sum | cut -d' ' -f1)
if [ ! -f "$TC_PREFIX/$TARGET/lib/libstdc++.a" ] || [ "$(cat "$GCC_STAMP" 2>/dev/null)" != "$GCC_SUM" ]; then
	check_space
	fetch "https://ftp.gnu.org/gnu/gcc/gcc-$GCC_VER/gcc-$GCC_VER.tar.xz" "gcc-$GCC_VER.tar.xz"
	# Always a fresh tree: patches are applied to the release, never to a tree
	# an earlier run already changed.
	rm -rf "${WORK:?}/gcc-${GCC_VER:?}"
	tar -C "$WORK" -xf "$WORK/src/gcc-$GCC_VER.tar.xz"
	for p in "$REPO"/toolchain/patches/gcc-*.patch; do
		echo "== applying $(basename "$p")"
		patch -d "$WORK/gcc-$GCC_VER" -p1 --forward --no-backup-if-mismatch < "$p"
	done
	# mpfr and mpc are not installed on this host; --no-graphite skips isl,
	# which is only needed for loop optimisations we do not use.  Their
	# downloads go to the source tree, which is new each time; a copy of the
	# archives is kept beside the other downloads so a rebuild is offline.
	cp -n "$WORK"/src/prereq/* "$WORK/gcc-$GCC_VER/" 2>/dev/null || true
	( cd "$WORK/gcc-$GCC_VER" && ./contrib/download_prerequisites --no-graphite )
	mkdir -p "$WORK/src/prereq"
	cp -n "$WORK/gcc-$GCC_VER"/*.tar.* "$WORK/src/prereq/" 2>/dev/null || true
	# AMIX's return convention, which m68k-elf does not have: see the header.
	# Appended to the m68k-*-elf* tm_file -- the one line in config.gcc that
	# ends in m68020-elf.h and a quote -- so it is read after m68kemb.h, whose
	# DEFAULT_PCC_STRUCT_RETURN it replaces.  Idempotent.
	cp "$REPO/toolchain/amix-abi.h" "$WORK/gcc-$GCC_VER/gcc/config/m68k/amix-abi.h"
	sed -i '/^\ttm_file=.*m68k\/m68kemb\.h m68k\/m68020-elf\.h"$/s|"$| m68k/amix-abi.h"|' \
		"$WORK/gcc-$GCC_VER/gcc/config.gcc"
	grep -q 'm68020-elf.h m68k/amix-abi.h"' "$WORK/gcc-$GCC_VER/gcc/config.gcc" || {
		echo "build-cross.sh: could not add amix-abi.h to config.gcc" >&2; exit 1; }
	python3 "$REPO/toolchain/patch-libstdcxx-configure.py" \
		"$WORK/gcc-$GCC_VER/libstdc++-v3/configure" "$AMIX_SYSROOT"

	rm -rf "${WORK:?}/build-gcc"; mkdir -p "$WORK/build-gcc"
	cd "$WORK/build-gcc"
	# --disable-gcov: libgcov wants MAP_ANONYMOUS and intptr_t, and SVR4.0 has
	#   neither.  Coverage instrumentation is not something this port needs, and
	#   without this the libgcc build stops in _gcov_merge_topn.o.
	# --disable-multilib: the m68k-elf target otherwise builds ~15 multilibs,
	#   almost all of them ColdFire.  Each one would get its own libgcc and its
	#   own libstdc++; on a host with a few gigabytes free that fills the disk
	#   before the build finishes.  One library serves the whole 68020..68060
	#   range, which is every machine this port targets.
	# --with-cpu=m68020-60: NOT a performance choice, a correctness one, in two
	#   directions.  libgcc's __udivmoddi4 compiled for a plain 68020 uses
	#   divul / divull / mulul -- the 32x64 divide and 64-bit multiply forms the
	#   68060 REMOVED -- and with no ISP handler in the kernel the process dies
	#   with SIGKILL.  Measured: any 64-bit divide by a NON-CONSTANT killed it,
	#   while dividing by a constant was fine because GCC folds that into a
	#   multiply and never calls libgcc.  Tuning for the 68060 avoids them.
	#   But --with-cpu=68060 also makes the 68060 the ARCHITECTURE, and then
	#   GCC uses the 68040/060-only FPU forms (fdmove, fsadd, fdmul...), which a
	#   68881/68882 does not have: libgcc.a had 491 of them, libstdc++.a 123, and
	#   on a 68030 + 68882 the first one kills the process with SIGSYS.  The
	#   m68020-60 form is the 68020 instruction set and 68881 FPU tuned for the
	#   whole range, so the runtime runs on every one of them.  (The "m" is
	#   required: config.gcc only knows this name with it.)  -m68060 remains
	#   available for code that will only ever run on a 68060.
	#   This has to be the compiler DEFAULT: passing CFLAGS_FOR_TARGET does not
	#   reach libgcc's own compile (measured -- the instructions survived).
	# libstdc++ is built HOSTED -- containers, strings, the lot -- which is why
	#   patch-libstdcxx-configure.py above has to tell its configure what the
	#   AMIX C library declares.  See docs/TOOLCHAIN.md section 13.
	"$WORK/gcc-$GCC_VER/configure" \
		--target="$TARGET" --prefix="$TC_PREFIX" \
		--with-sysroot="$AMIX_SYSROOT" \
		--enable-languages=c,c++ \
		--disable-nls --disable-shared --disable-threads \
		--disable-libssp --disable-libgomp --disable-libatomic \
		--disable-libquadmath --disable-libvtv --disable-libsanitizer \
		--disable-libstdcxx-filesystem-ts --disable-libstdcxx-pch \
		--disable-libstdcxx-backtrace \
		--disable-multilib --disable-gcov \
		--with-cpu=m68020-60
	make -j"$JOBS" MAKEINFO=true all-gcc
	make install-gcc MAKEINFO=true

	# The specs are what make this compiler able to link at all; see
	# toolchain/install-specs.sh.  BOTH drivers need them: the installed one for
	# our own use, and the build tree's xgcc for libstdc++'s configure link
	# tests -- without which it sets GCC_NO_EXECUTABLES and later aborts with
	# "Link tests are not allowed after GCC_NO_EXECUTABLES".
	"$REPO/toolchain/install-specs.sh" >/dev/null
	GCCVER=$("$TC_PREFIX/bin/$TARGET-gcc" -dumpversion)
	cp "$TC_PREFIX/lib/gcc/$TARGET/$GCCVER/specs" "$WORK/build-gcc/gcc/specs"
	# gcc/Makefile lists specs in GCC_PASSES, which fixincludes depends on, so
	# the copy above makes fixincludes out of date -- and it starts with
	# `rm -rf include-fixed`.  Let it run again NOW, before the repaired headers
	# are copied in.  Otherwise it runs inside all-target-libgcc (configuring
	# libgcc depends on all-gcc), silently wipes the copy below, and libstdc++
	# dies much later on the raw K&R <sys/stat.h> -- measured on a build from
	# zero; a build tree that already had them installed hides it.
	make -j"$JOBS" MAKEINFO=true all-gcc

	# Repaired system headers, for the same two drivers and the same reason:
	# libstdc++'s own sources need the C99 macros AMIX's <math.h> lacks.
	"$REPO/toolchain/install-fixed-headers.sh"
	mkdir -p "$WORK/build-gcc/gcc/include-fixed"
	cp -R "$TC_PREFIX/lib/gcc/$TARGET/$GCCVER/include-fixed/." \
	      "$WORK/build-gcc/gcc/include-fixed/"

	# The compat layer, before anything tries to link.  The specs name
	# amix_init.o as a startfile and -lamixc99 in the lib spec, so EVERY link
	# needs both present -- including libstdc++'s configure link tests, which
	# abort the build when they fail.  It needs the compiler that was just
	# installed, which is why it cannot run earlier.
	"$REPO/tools/build-compat.sh"

	make -j"$JOBS" all-target-libgcc
	make install-target-libgcc
	make -j"$JOBS" all-target-libstdc++-v3 || {
		echo "!! libstdc++/libsupc++ failed -- C and libgcc are installed and usable."
		echo "!! See the log above for the first missing declaration."
		exit 1
	}
	make install-target-libstdc++-v3
	# Made from the libraries just replaced, so it is made again below.
	rm -rf "${TC_PREFIX:?}/$TARGET/lib/cxxrt"
	echo "$GCC_SUM" > "$GCC_STAMP"
	echo "== gcc installed"
fi

# ---------------------------------------------------------- shared objects ---
# gcc -shared links crtbeginS.o and crtendS.o, the PIC builds of crtbegin.o and
# crtend.o.  m68k-elf's libgcc does not make them -- in GCC's view the target
# has no shared libraries -- but its Makefile has the rules, and -fPIC is all
# the S variants add on targets that do build them.  This is outside the block
# above so that a toolchain built before it gets them without a rebuild, and
# the specs and compat objects are brought up to date for the same reason.
GCCLIB="$TC_PREFIX/lib/gcc/$TARGET/$("$TC_PREFIX/bin/$TARGET-gcc" -dumpversion)"
if [ ! -f "$GCCLIB/crtbeginS.o" ] || [ ! -f "$GCCLIB/crtendS.o" ]; then
	LIBGCC_BUILD="$WORK/build-gcc/$TARGET/libgcc"
	[ -f "$LIBGCC_BUILD/Makefile" ] || {
		echo "build-cross.sh: no libgcc build tree in $LIBGCC_BUILD to make crtbeginS.o in;" >&2
		echo "  rm -rf $TC_PREFIX and run this again" >&2
		exit 1
	}
	make -C "$LIBGCC_BUILD" MAKEINFO=true CRTSTUFF_T_CFLAGS_S=-fPIC crtbeginS.o crtendS.o
	cp "$LIBGCC_BUILD/crtbeginS.o" "$LIBGCC_BUILD/crtendS.o" "$GCCLIB/"
fi
# libamixrt.so.1 links libgcc.a, so on a fresh build tools/build-compat.sh
# above skipped it; this is the first point where it can be made.  The specs
# name it for every `gcc -shared`, and nothing before here links one.
[ -f "$TC_PREFIX/$TARGET/lib/amix_initS.o" ] && [ -f "$TC_PREFIX/$TARGET/lib/amixrt/libamixrt.so.1" ] \
	|| "$REPO/tools/build-compat.sh"
"$REPO/toolchain/install-specs.sh" >/dev/null
echo "$SPECS_SUM" > "$SPECS_STAMP"

# libstdc++.so.6, the shared C++ runtime that `g++ -shared` and
# `g++ -shared-libgcc` link: libstdc++ and libgcc's unwinder built
# position-independent from the GCC build tree.  It is installed in a
# directory of its own, so a program linked the default way still takes the
# static libstdc++.a.  Made when it is missing (a new prefix, or the block
# above rebuilt the libraries it comes from) or its recipe has changed.  See
# toolchain/build-cxx-shared.sh and docs/TOOLCHAIN.md, "The shared C++
# runtime".
CXXRT_STAMP="$TC_PREFIX/.cxxrt-inputs.sha256"
CXXRT_SUM=$(cat "$REPO/toolchain/build-cxx-shared.sh" "$REPO/compat/amix_cxxrt.c" | sha256sum | cut -d' ' -f1)
if [ ! -f "$TC_PREFIX/$TARGET/lib/cxxrt/libstdc++.so.6" ] || [ "$(cat "$CXXRT_STAMP" 2>/dev/null)" != "$CXXRT_SUM" ]; then
	"$REPO/toolchain/build-cxx-shared.sh"
	echo "$CXXRT_SUM" > "$CXXRT_STAMP"
fi

# The runtime is linked into every program, so it has to run on every CPU in
# the range: no 64-bit multiply/divide for the 68060, no 68040/060-only FPU
# forms for the 68881/68882.  Checked on every run, not only after a build: a
# prefix built by an earlier version of this script, --with-cpu=68060, passes
# the test above (libstdc++.a present, amix-abi.h and patches unchanged) and
# would otherwise be kept.
RUNTIME=("$GCCLIB"/libgcc.a "$GCCLIB"/crt*.o "$TC_PREFIX/$TARGET/lib"/lib{stdc++,stdc++exp,supc++,amixc99}.a "$TC_PREFIX/$TARGET/lib"/amix_init{,S}.o "$TC_PREFIX/$TARGET/lib/amixrt/libamixrt.so.1"
	"$TC_PREFIX/$TARGET/lib/cxxrt/libstdc++.so.6" "$TC_PREFIX/$TARGET/lib/cxxrt/libstdc++_nonshared.a")
python3 "$REPO/tools/check-68060-safe.py" --68881 "${RUNTIME[@]}" || {
	echo "!! the runtime above is not safe on every 68020..68060 + 68881 machine." >&2
	echo "!! If it was built by an older version of this script, rebuild it:" >&2
	echo "!!   rm -rf $TC_PREFIX && toolchain/build-cross.sh" >&2
	exit 1
}

echo
echo "toolchain: $TC_PREFIX/bin/$TARGET-{gcc,g++}"
"$TC_PREFIX/bin/$TARGET-gcc" --version | head -1
echo "build tree left in $WORK -- safe to delete: rm -rf $WORK"
