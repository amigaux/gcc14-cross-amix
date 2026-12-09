# gcc14-cross-amix — a modern C and C++ cross compiler for Amiga UNIX

**Just want to build software for Amiga UNIX?** You don't need to build this
toolchain. Clone [amigaux/amix](https://github.com/amigaux/amix): `make tools`
pulls a ready build container holding this GCC 14 (and the kernel-space GCC)
with the AMIX sysroot, and `make recipes/<name>` builds one package in it
([how](https://github.com/amigaux/amix/tree/master/userland/packages#building-one-package-the-easy-way));
`toolchain/extract-g14.sh` copies the compiler out to the host
([GCC 14 on the host](https://github.com/amigaux/amix/tree/master/toolchain#gcc-14-on-the-host)).

Build this repository yourself when you want to work on the compiler, or need
it without docker.

AMIX, Commodore's System V Release 4 for the Amiga, shipped in 1991. The best
compiler generally available for it is GCC 2.7.2.3, which has no C++ front end
installed, cannot be told about a 68060, and rejects C99. That rules out
building most software written since.

This builds a **GCC 14 cross compiler that targets AMIX**, with working C++
including exceptions and RTTI, and supplies the pieces of a C library that
SVR4.0 predates.

This repository is the amigaux fork of Antti Sokero's
[asokero/gcc14-cross-amix](https://github.com/asokero/gcc14-cross-amix),
where the toolchain was written. What the fork adds for someone building
with it: checks that stop the build before the long part when the sysroot
has no `stdint.h` or the build tree's filesystem is too small; shared
libraries, with `libamixrt.so.1` for what `libc.so.1` does not export and
the shared C++ runtime `libstdc++.so.6`; and the GCC and binutils patches
and code-generation fixes that the Amiga UNIX 1.1.x packages were built
with.

Verified on real hardware — an Amiga 3000 with a Mercury 68060, running AMIX
2.1c on a community-ported 68040/68060 kernel (stock AMIX runs on the 68030;
that kernel is a separate project). The compiler's output also runs on
68020/030/040, so a stock A3000UX is not excluded:

```
1 templates:  maximum(3,7)=7 maximum(2.5,1.5)=2.5
2 virtual:    area=36 (want 36)
3 new/delete: area=81 (want 81)
4 throw/catch: caught, why="unwound from four frames down"
all four ok
```

## What this is for

**Application software** — programs that run on top of AMIX and reach it
through libc and the ordinary system libraries. Three things make that
possible:

- **C++.** Templates, virtual dispatch, RTTI, `new`/`delete`, exceptions and
  the standard containers all work, so a C++ codebase builds without being
  rewritten. Porting a game, an emulator or any large modern application is the
  case this exists for.
- **C written after 1990.** C99 and later — declarations inside `for`, `long
  long`, `stdint.h`, `snprintf`.
- **68060 code that does not trap.** That CPU dropped the 64-bit multiply and
  divide; a binary containing them dies on it unless the kernel emulates them.
  This compiler does not emit them, and `tools/check-68060-safe.py` verifies
  any binary (`--68881` adds the FPU forms a 68881/68882 lacks). Run it on every build, not once: one `%` on 64-bit operands
  brings the problem back.

One measurement, for scale. The AMIX Quake port timed `timedemo demo1` on the
real machine — 969 frames, 320x200, nothing else running:

| Build | fps |
|---|--:|
| GCC 2.7.2.3, `-O -m68040` | 7.5 |
| GCC 14.2.0, `-O1 -m68060` | **8.7** |

**1.16x from the compiler alone**, on the same source and the same hardware.
Worth keeping in proportion: the same benchmark found 3.6x from building for
the right CPU at all, and that port cannot use `-O2` because its renderer
breaks there. A newer compiler is a modest speedup; what it mainly buys is
being able to build the program in the first place.

**Not for the kernel, for device drivers, or for anything that has to be
object-compatible with what AMIX itself was built with.** This targets
`m68k-elf` rather than the system's own `m68k-cbm-sysv4`, and that kind of work
depends on era-correct linking. A period cross toolchain — GCC 2.7.2.3 with
binutils 2.8.1, targeting `m68k-cbm-sysv4` — exists as a separate project and
is the right tool there.

Two things to do before starting:

- **Repair the vendor's 1991 static libraries.** Every object in `libX11.a` and
  its siblings has a malformed `sh_link` field, and this linker will not
  interpret it — silently. The relocations are dropped, pointers stay zero, and
  the program jumps to address 0 the first time it uses one.
  `tools/fix-x-libraries.sh` writes repaired copies and leaves the originals
  untouched. Run it before linking anything that uses X.
- **Check the size of a hot loop.** GCC 14 optimises for speed over size by
  default, and the 68060 has an 8 KB instruction cache. `-Os` is worth
  measuring where it matters.

## How it works, in one paragraph

GCC dropped every m68k SVR4 target years ago, so this configures the generic
`m68k-elf` one and adjusts it to the AMIX ABI in two small places. One
target header, `toolchain/amix-abi.h`, gives it AMIX's function-return
convention: pointers in `%a0`, structs always in memory. A specs file adds
`-malign-int`, AMIX's struct layout. Everything else AMIX-specific lives in
the specs and a small compat layer. The packaged `m68k-linux-gnu` compiler cannot be used instead: its
`libgcc_eh.a` finds exception tables by asking a dynamic loader
(`_dl_find_object`) and locks with pthreads, and AMIX has neither. An `elf`
target builds the registry unwinder, where `crtbegin` registers `.eh_frame`
from `.init` at startup and no loader cooperation is needed.

[`docs/TOOLCHAIN.md`](docs/TOOLCHAIN.md) records every measurement behind those
choices. It is worth reading before changing anything here: several flags are
load-bearing in ways their names do not suggest.

## The 68060 trap, which is not only ours

libgcc's 64-bit divide, compiled for a 68020, uses `divul`, `divull` and
`mulul` — the 32x64 divide and 64-bit multiply forms **the 68060 removed**.
They are meant to be emulated by Motorola's integer support package in the
kernel; without one installed, they trap fatally. The symptom is that any
64-bit division *by a variable* kills the process, while dividing by a constant
is fine — because GCC folds that into a multiply and never calls libgcc at all.

This is why the toolchain defaults to `--with-cpu=m68020-60`: the 68020
instruction set and the 68881 FPU, tuned for the whole range, which keeps GCC
off those forms. It has to be the default: `CFLAGS_FOR_TARGET` does not reach
libgcc's own compile. The default used to be `--with-cpu=68060`, and that was
wrong in the other direction: it made GCC use the FPU forms the 68040 and
68060 added (`fdmove`, `fsadd`, `fdmul`...), which a 68881/68882 does not
have, so a program that reached libgcc's floating-point helpers died with
SIGSYS on a 68030. `tools/check-68060-safe.py --68881` checks for both, and
`build-cross.sh` runs it on the installed runtime. `-m68060` is still there
for code that will only ever run on a 68060.

Anyone building m68k software for a 68060 without an ISP handler has the same
problem, whatever their compiler.

## Two GCC fixes: bits of a byte in memory

GCC 14.2.0 believed `bset`/`bclr %dN,<memory>` use the whole bit number in
`%dN`; the CPU uses its low three bits. So `*p |= (unsigned char) (1 << n)` or
`*p &= ~(1 << n)` with `n` of 8 or more changed bit `n & 7` of `*p`, where C
changes nothing (GCC PR target/126121). `build-cross.sh` applies upstream's
fix, `toolchain/patches/gcc-0001-bset-bclr-mem-bit-number.patch`. That fix
alone turns the clear into a bit-field clear that, for `n` of 8 or more,
writes the byte *before* `*p`; our
`toolchain/patches/gcc-0002-bitfield-mem-offset-guard.patch` keeps the
memory bit-field patterns to constant offsets, so the byte is updated with
plain `and.b`. A compiler built without either is rebuilt. The runtime
libraries come out instruction for instruction the same. Upstream has not
been told of the second fault yet. `tools/check-bset-mem.py` finds both forms
in objects, archives, programs or `gcc -S` output and exits 1 when it does,
for use as a build gate. The details are in
[`docs/TOOLCHAIN.md`](docs/TOOLCHAIN.md), "GCC carries two patches", and in
[`tests/kernel-codegen/README.md`](tests/kernel-codegen/README.md).

## What you need

- A Linux host with `gcc`, `g++`, `make`, `python3`, `curl` or `wget`, `bzip2`,
  `xz`, `m4`, `patch`, `file` and `git`, and network access to ftp.gnu.org,
  gcc.gnu.org and github.com. The build fetches GCC, binutils and GCC's own
  prerequisites (gmp, mpfr, mpc) itself.
- **6 GB free for the build tree.** `build-cross.sh` works in
  `/tmp/m68k-amix-build` unless `TC_WORK` in `config.sh` names another
  directory. Many distributions mount `/tmp` as a tmpfs, which is held in
  RAM and swap and is often smaller than that; on such a host set `TC_WORK`
  to a directory on a disk. The tree's measured peak was 3.7 GB, at the end
  of a build with 32 jobs and GCC 15.2 as the host compiler; it grows with
  the host compiler's debug information more than with the job count, so
  the script asks for 6 GB and stops before it fetches anything if there is
  less. The installed toolchain (`TC_PREFIX`) takes another 1.2 GB. The
  build tree can be deleted afterwards.
- An **AMIX sysroot**: the system headers, libraries and startup objects that
  programs are compiled and linked against, in the layout of the machine
  itself:

  | | |
  |---|---|
  | `usr/include` | the system headers |
  | `usr/lib` | `libc.so.1` and the other shared libraries |
  | `usr/ccs/lib` | `crt1.o`, `crti.o`, `crtn.o` and `libc.so` |

  The Commodore system files are published in
  [amigaux/amix-system](https://github.com/amigaux/amix-system), whose `usr/`
  is an installed AMIX 2.1c at patch level 2a; its README gives the terms
  they are published under. The steps below take the sysroot from a checkout
  of it. A mounted AMIX disk works the same way: use its mount point where
  the steps say `../amix-system`. Either way the sysroot lives outside this
  repository, and nothing from AMIX is committed here.

## Building

All commands run from the top of this repository.

1. Configure, and assemble the base sysroot in `$AMIX_SYSROOT`:

   ```sh
   cp config.sh.example config.sh         # paths, CPU, this host's address
   $EDITOR config.sh                      # AMIX_SYSROOT, TC_PREFIX, TC_WORK
   . ./config.sh
   git clone --depth 1 https://github.com/amigaux/amix-system.git ../amix-system
   mkdir -p "$AMIX_SYSROOT/usr"
   cp -R ../amix-system/usr/include ../amix-system/usr/lib ../amix-system/usr/ccs "$AMIX_SYSROOT/usr/"
   chmod -R u+w "$AMIX_SYSROOT/usr"
   ```

   Other AMIX cross-toolchain projects use this same layout, so a sysroot
   assembled for one of those works here once it has step 2.

   **Which CPU to set, on a 68040 or anything else.** `AMIX_CPU` in
   `config.sh` is the CPU flag `tools/amix-cc.sh` passes, so it decides the
   code of the probes and of whatever else you build through that wrapper;
   `m68k-elf-gcc` called directly uses the compiler's default, `-m68020-60`,
   unless it is given a flag. The runtime libraries (`libgcc`, `libstdc++`,
   the compat layer, `libamixrt.so.1`) are built for the whole 68020–68060
   range with the 68881 FPU instruction set whatever `AMIX_CPU` says. For a
   program's own code:

   | Flag | Runs on |
   |---|---|
   | `-m68020-60` (the default) | every AMIX machine: a 68030 with a 68881/68882, a 68040, a 68060 |
   | `-m68060` (the same as `-mcpu=68060`) | a 68040 or a 68060; it uses FPU forms a 68881/68882 lacks, so on a 68030 the first one kills the program with SIGSYS |
   | `-m68040` | a 68040; it also uses those FPU forms, and the 32x32→64 multiply (`mulu.l` into a register pair) the 68060 removed, which traps there unless the kernel emulates it |

   So keep `-m68020-60` for binaries meant for every machine, a 68040 or its
   emulation included; `-m68060` is for code that will only run on a 68040
   or a 68060. `tools/check-68060-safe.py --68881` says whether a binary is
   safe everywhere. On a 68040, run what this compiler builds only on a
   040/060 port kernel from 68040-260728-26 on: the default
   `-mno-strict-align` makes misaligned accesses that older kernels cannot
   handle across a page boundary (`docs/TOOLCHAIN.md`).

2. Add `stdint.h`. AMIX has none, and GCC's own one includes the C
   library's, so without it libstdc++ does not build:

   ```sh
   cp compat/include/stdint.h "$AMIX_SYSROOT/usr/include/stdint.h"
   ```

3. Build the toolchain, once, about 25 minutes:

   ```sh
   toolchain/build-cross.sh
   ```

   It refuses to start if `$AMIX_SYSROOT/usr/include` or its `stdint.h` is
   not there, or if the build tree's filesystem has too little room. It
   builds binutils and GCC, installs the specs and the repaired headers,
   builds the compat layer, and then libgcc and libstdc++.

4. Only if you are going to link X clients: X11 headers and libraries into
   the sysroot, then the repaired copies of the vendor's X archives.

   ```sh
   tools/sync-sysroot.sh ../amix-system   # also installs stdint.h
   tools/fix-x-libraries.sh               # repair sh_link; writes copies, keeps originals
   ```

   `sync-sysroot.sh` may also run before step 3; it does step 2's copy too.
   If `$AMIX_SYSROOT` is already a whole copy of an AMIX root, X included,
   give it the sysroot itself (`tools/sync-sysroot.sh "$AMIX_SYSROOT"`): it
   then copies nothing and only adds `stdint.h` and the relative
   `usr/include/X11` link in place.

Then:

```sh
tools/amix-cc.sh -o probe/hello -O2 probe/hello.c
tools/amix-cc.sh -o probe/cxxprobe -O2 probe/cxxprobe.cpp
```

## Testing on a real machine

`tools/push-run.sh` serves a binary over TFTP, has the machine pull it into
`/root/amix-probe` and runs it, so nothing else on the target is written to.
The address and login come from `local/secrets.env`, which is gitignored;
`local/secrets.env.example` is the template.

This logs in as root over telnet, in clear text, because that is what a 1991
SVR4 offers. It is meant for a machine on a network you control.

`probe/` is the test battery, and it is how every fact in `docs/TOOLCHAIN.md`
was established. Each program asks one question and prints the answer, flushed,
in an order where a crash names the step it died in. Some of them
(`probe/compat.c`, `probe/cxa.c`, `probe/stl.cpp`) also run natively via
`tools/test-compat-host.sh` — not redundancy: the formatter's battery passed on
the host and died on the Amiga, and that difference is what localised the CPU
fault.

`tools/test-shared.sh` builds two shared libraries and two programs that use
them, checks them with `readelf` on the host, and stages them for a run on the
machine. `tools/test-shared-indirect.sh`, `tools/test-pic-globals.sh` and
`tools/test-amixrt.sh` do the same for a library reached through another
library, for a library's pointers to its own data, and for `libamixrt.so.1`,
and `tools/test-cxx-shared.sh` for the shared C++ runtime, `libstdc++.so.6`;
[`docs/shared-library-tests.md`](docs/shared-library-tests.md) says how to run
them on the machine and what to expect.

`tools/test-wrong-code.sh` keeps the compiler's known wrong-code faults
fixed: it builds the cases in `tests/wrong-code/` at each optimisation level
and runs them under `qemu-m68k` on a 68030, a 68040 and a 68060, and checks
the driver's defaults. Run it after any change to the specs or the GCC
patches.

Two checks are meant for any build that makes shared libraries, as gates:
`tools/check-dynstr-order.py` says whether a dynamic ELF file has its library
names at the start of `.dynstr`, which AMIX's runtime linker needs when
`dlopen` loads a library with dependencies, and `tools/check-got-addend.py`
finds `sym+N@GOT` in PIC objects, a form ld links silently to the wrong
address. `tools/test-dynstr-order.sh` and `tools/test-got-addend.sh` test
both, and the linker's part.

## A second compiler: GCC 16 for kernel work

`toolchain/build-gcc16.sh` builds a C-only, freestanding GCC 16.2.0 for the
same target form (`m68k-elf`, `amix-abi.h`, the same compile-side specs) into
`build/gcc16/prefix`, beside the GCC 14 toolchain and without touching it. It
has no C library and no C++ runtime; it is meant for building a kernel with
both compilers and comparing them. `tools/test-kernel-codegen.sh` runs the
comparison test set in `tests/kernel-codegen/`, scan included. Why GCC
16.2.0 with a few m68k fixes rather than the AmigaPorts branch, and what the
two compilers do differently, is in [`docs/GCC16.md`](docs/GCC16.md).

## Status

Working: C and C++ compilation and linking, `libgcc`, `libsupc++`, a **hosted**
`libstdc++` with the standard containers, exceptions, RTTI, and the compat
layer (`snprintf`, `vsnprintf`, `usleep`, `stdint.h`, C++ linkage wrappers for
AMIX's C headers). `probe/stl.cpp` is the acceptance test and it passes.
Shared libraries build with `gcc -shared -fPIC`, constructors included; see
`docs/TOOLCHAIN.md` for what they may and may not do. What they need and
`libc.so.1` does not export comes from `libamixrt.so.1`, built with the
toolchain; it has to be in `/usr/lib` on the machine that runs them. C++
libraries build with `g++ -shared` and take the C++ runtime from
`libstdc++.so.6`, which also goes in `/usr/lib`; a C++ program that uses
one links with `g++ -shared-libgcc`. Programs linked without it keep the
static runtime, unchanged.

Known and unfixed: `fprintf` reaches AMIX's own formatter, which predates C99
and mis-handles `ll` conversions -- the compat layer replaces `snprintf` and
`vsnprintf` but not `fprintf`. Anything printing a 64-bit value through
`fprintf` will print garbage. See `docs/TOOLCHAIN.md`.

## fold-mem-offsets is off

GCC 14.2.0's fold-mem-offsets pass, on by default from `-O2`, miscompiles
m68k code: it folds a register's constant into one memory operand and
deletes the add, while the same register still indexes the destination of
a memory-to-memory move, so `a[n - 1] = s->v` stores `a[n]`. It was found in
CDE, and the 1.1 `libgcc.a` has it twice, latent, in the unwinder's
`DW_OP_swap` and `DW_OP_rot`. The specs pass `-fno-fold-mem-offsets` at
every level, and `toolchain/patches/gcc-0003-fold-mem-offsets-mem2mem.patch`
fixes the case for code built with `-ffold-mem-offsets`. GCC itself has no
fix yet. Details in [`docs/TOOLCHAIN.md`](docs/TOOLCHAIN.md), "fold-mem-offsets
is off".

## A narrowed compare keeps its post-increment

GCC 14.2.0's combine pass narrows an unsigned compare of a memory word with
a constant such as `0x00200000` to a compare of its high part, and did so
when the address was already a post-increment: `lo[i] < 0x00200000` in a
loop became `cmp.w #31,(%a0)+`, which steps two bytes per element. It hits
`-O1`, `-O2` and `-Os` code, and 16-bit and 64-bit elements too.
`toolchain/patches/gcc-0004-narrow-compare-autoinc-mem.patch` adds the
`mode_dependent_address_p` check every other memory narrowing in combine
has; GCC itself has no fix yet. Details in
[`docs/TOOLCHAIN.md`](docs/TOOLCHAIN.md), "A narrowed compare keeps its
post-increment".

## Licence

**MIT** — see [`LICENSE`](LICENSE).

Permissive rather than copyleft for one concrete reason: `compat/` is a
*runtime* library. `libamixc99.a` and `amix_init.o` are linked into every
binary this toolchain produces, and `libamixrt.so.1` is loaded by every shared
library that needs it, so a copyleft licence here would reach into
other people's ports of other people's software. GCC solves the same problem
with a separate runtime-library exception; MIT is the simpler way to the same
place.

GCC and binutils are downloaded from ftp.gnu.org at build time and carry their
own licences (`libstdc++.so.6`, built here from GCC's sources, is GCC's
runtime under its GPL with the GCC Runtime Library Exception); they are not redistributed here. Nothing from AMIX is
redistributed here either — see **What you need**. One thing from it does go
into a build product: `libamixrt.so.1` carries libc's error and signal message
tables, which `tools/gen-amixrt-tables.py` copies from your sysroot when the
library is built, so that they read exactly as `strerror` does.
