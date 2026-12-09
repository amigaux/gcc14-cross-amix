# The toolchain question

OpenTTD is C++. AMIX's compiler is GCC 2.7.2.3, which predates the language
OpenTTD is written in and has no C++ front end installed at all. So before any
porting work is worth planning, one question has to be answered: **can a modern
compiler produce binaries that AMIX will run?**

It can. This document records the measurements, because every one of them is a
thing that could have been assumed wrongly, and each was cheap to check and
expensive to guess.

Target machine for all runtime results: Amiga 3000, Mercury 68060, AMIX SVR4
2.1c with the ported 68040/68060 kernel, 32 MB.

A note on identifying that kernel, because it caught us: **`uname` does not name
the image.** The port ships one image that boots both CPUs, with `cputype` poked
at boot from `AttnFlags`, and the prefix `uname -m` prints is a readout of the
CPU it is *running on* — not the build. So the same file reports
`68040-260903-04` in its own strings and `68060-260903-04` through `uname` on a
68060. Everything measured here was measured on image `68040-260903-04` running
on a 68060, and "the 68060 kernel" is not a thing that exists.

To identify an image for real, read a counter block's magic word at an address
computed from the candidate file — a method that fails loudly rather than
plausibly.

## 1. AMIX's ELF is the plain SVR4 ELF

Read off the machine's own `/usr/bin/ls`:

| Property | Value |
|---|---|
| Class / data | ELF32, big endian, `UNIX - System V`, machine `MC68000` |
| Interpreter | `/usr/lib/libc.so.1` — libc *is* the runtime linker |
| Text segment | `0x80000000` |
| Sections | `.interp .hash .dynsym .dynstr .rela.plt .init .plt .text .fini .data .got .dynamic .bss` |
| Dynamic tags | `NEEDED INIT FINI HASH STRTAB SYMTAB STRSZ SYMENT DEBUG PLTGOT PLTRELSZ PLTREL JMPREL` |
| `SYMENT` | 16 — the standard `Elf32_Sym` |
| Relocations | `R_68K_JMP_SLOT` |
| Segment alignment | `0x2000` |

Nothing here is unusual. There is no vendor extension to reproduce, no odd
symbol table layout, no pre-ELF relic. A modern linker can be told to emit
exactly this.

## 2. A modern compiler accepts the 1991 headers

GCC 14 compiles against `$AMIX_SYSROOT/usr/include` with `-nostdinc`, without a
single warning. The SVR4.0 headers are plain C89 with `__STDC__` guards, which is
the dialect modern GCC still reads.

## 3. A modern linker emits an AMIX-shaped executable

Linked with binutils 2.4x against AMIX's own `crt1.o`/`crti.o`/`crtn.o` and
`libc.so.1`, the result is structurally the same file. The PLT is the giveaway —
ours and the machine's are the same instruction sequence:

```
    jmp   %pc@(<got slot>)@(0)      ; 4efb 0171 ....
    movel #<reloc index>,%sp@-      ; 2f3c
    bral  <plt0>                    ; 60ff
```

The only differences were two extra program headers GNU tools add by habit:
`PT_GNU_RELRO` (removed with `-z norelro`) and `PT_GNU_STACK` (which modern `ld`
refuses to drop for this target — `-z nognustack` is ignored). **AMIX's loader
ignores the unknown segment**, verified by running the binary; see §5.

## 4. The m68k ABI: three differences, all fixed in the compiler

Compared by disassembling AMIX libc and gcc 2.7.2.3 output against GCC 14's
output for the same construct. "GCC 14" here is the `m68k-elf` compiler this
repository builds, *before* the fixes in the last column:

| Property | AMIX (AT&T cc, gcc 2.7.2.3) | GCC 14 `m68k-elf` | Fixed by |
|---|---|---|---|
| Pointer return | `%a0`, copied to `%d0`; **the caller reads `%a0`** | `%d0` only | `toolchain/amix-abi.h` |
| Struct return | always in memory, buffer address in `%a0` | 4 and 8 bytes in `%d0`/`%d1`; larger in memory, address in `%a0` | `toolchain/amix-abi.h` |
| Struct alignment | `int` and pointer members at 4 | at 2 | `-malign-int` in the specs (see *-malign-int is the ABI*) |
| `char` | signed | signed | — |
| `long double` | 96-bit extended, 12 bytes | 12 bytes | — |
| `float`/`double` return | `%fp0` | `%fp0` | — |
| `long long` return | `%d0`:`%d1` | `%d0`:`%d1` | — |

**What the two return faults look like.** Neither one is a crash at the
boundary; the caller reads a register that holds something else.

- A gcc 2.7.2.3 program calling a GCC 14 library function that returns a
  pointer gets whatever `%a0` last held. Seen by Jussi in October 2026:
  `zlibVersion()` returned garbage, and a 68030 took a SIGSEGV. The reverse
  direction happens to work, because AMIX puts the pointer in both registers.
- GCC 14 code calling libc's `div()` or `ldiv()` reads `div_t` from `%d0`/`%d1`,
  where libc never put it — and libc writes the real answer through whatever
  `%a0` held, which can be anything.

**The fix** is a target header, `toolchain/amix-abi.h`, which `build-cross.sh`
appends to the `m68k-*-elf*` `tm_file` in GCC's `config.gcc`. It does what the
m68k Linux target does for pointers and the NetBSD target does for both:
`FUNCTION_VALUE` becomes `m68k_function_value` (in `m68k.cc`, which returns a
pointer in `%a0` and `%d0` and has the caller read `%a0`), `%a0` joins the
value registers, and `DEFAULT_PCC_STRUCT_RETURN` is 1. It has to come after
`m68kemb.h`, which sets the embedded convention.

**Every GCC 14 library built before the fix has to be rebuilt** — libgcc and
libstdc++ included — because a new caller reads a returned pointer from `%a0`,
where an old callee never put it. `build-cross.sh` records the header's
checksum in `$TC_PREFIX/.amix-abi.sha256` and rebuilds GCC when it differs.

`probe/retabi.c` checks both faults in both directions, with its other half
built by gcc 2.7.2.3. Without the fix, the disassembly already shows the first
one: the old compiler's caller does `jsr g14_ptr` and then `cmpl %a0,%d2`,
while `g14_ptr` ends `addl %d1,%d0; rts`. Run on metal on 2026-10-27 —
`solon`, an Amiga 3000 with a Z3660 accelerator carrying a real 68060 (RC6),
kernel 68060-261003-08 — the same probe built both ways:

```
                                   without the fix   with it
pointer, gcc 2.7.2.3 -> GCC 14:    ok                ok
pointer, GCC 14 -> gcc 2.7.2.3:    WRONG             ok
struct, gcc 2.7.2.3 -> GCC 14:     WRONG             ok
struct, GCC 14 -> gcc 2.7.2.3:     WRONG             ok
div_t, libc div() -> GCC 14:       WRONG             ok
ldiv_t, libc ldiv() -> GCC 14:     WRONG             ok
```

The one line that passes without the fix is the direction that already
worked, because AMIX puts a returned pointer in both registers.

**Why this table once said "match".** Its first version said pointer return
matched, said the struct-return address was in `%a1`, and warned that
`-fpcc-struct-return` would not help. All three were true of the compiler it
was measured with: Debian's `m68k-linux-gnu-gcc-14`, the fallback C compiler,
before this repository moved to `m68k-elf`. The two targets differ exactly
there. GCC's `linux.h` uses `m68k_function_value` and keeps `m68k.h`'s `%a1`
struct-value register, while `m68kelf.h` moves that register to `%a0` and
`m68kemb.h` returns everything in `%d0`. On `m68k-elf`, `-fpcc-struct-return`
is in fact enough for structs, because the address is already in `%a0`. A
measurement belongs to the compiler it was taken with. When the compiler
changes, the table has to be measured again.

## 5. It runs on the real machine

```
$ tools/amix-cc.sh -o probe/hello -O2 probe/hello.c
$ tools/push-run.sh probe/hello
hello from a modern m68k gcc
  argc = 1, argv[0] = ./hello
exit status: 0
```

and the ABI battery (`probe/interop.c`), on the 68060:

```
sizes:   short=2 int=4 long=4 ptr=4 longlong=8
packing: sizeof=8 offsetof(i)=2   (SVR4 m68k wants 8 and 2)
char:    signed
mul64:   8641969
div64:   1234567890
heap:    libc string functions (len 21)
time:    tv_sec=832931896
fp:      1/3 = 0.333333
done
```

Three things worth naming in that output. The 64-bit results prove GCC's own
`libgcc` helper routines interoperate with our code. `heap`/`time` prove
`malloc`, the string functions and a syscall wrapper all cross the boundary
intact. And **`fp` proves the 68060 FPU path works** — including libc's
floating-point `printf`, which was the least certain item on the list, since the
68060 lacks instructions the 68881 has and the kernel's `ifpsp060` integration
is listed as incomplete.

## 6. What the packaged compiler cannot do

Debian ships `g++-14-m68k-linux-gnu`, and it is tempting. It cannot give us
working C++ exceptions:

```
$ m68k-linux-gnu-nm -u /usr/lib/gcc-cross/m68k-linux-gnu/14/libgcc_eh.a
    U _dl_find_object
    U pthread_cond_broadcast
    U pthread_key_create
    U pthread_mutex_lock
    ... (and the rest of the pthread family)
```

That is the glibc-flavoured unwinder: it finds exception tables by asking the
dynamic loader, and it locks with pthreads. AMIX has neither. An `m68k-elf`
target instead builds the *registry* unwinder, where `crtbegin` registers
`.eh_frame` from the `.init` section at startup and no loader cooperation is
needed; `--disable-threads` reduces the locking to no-ops. That is the reason
`toolchain/build-cross.sh` builds a compiler instead of installing one.

## 7. What the old compiler cannot do

Measured, not assumed:

- `m68k-cbm-sysv4-gcc -m68060` → ``cc1: Invalid option `68060' ``. Every line of
  C on this 68060 machine is currently compiled for a 68040 at best. The
  *assembler* (gas 2.8.1) does know the 68060.
- C99 is rejected: `for (int i = 0; ...)` → `parse error before 'int'`.
- No `cc1plus` is installed, and GCC 2.7.2.3's C++ predates the 1998 standard
  regardless.
- Its known miscompilations are already worked around by hand elsewhere in this
  project family: the Wolf3D AMIX build has to compile `wl_draw.c` with no `-O`
  because the optimiser hangs, and `wl_main.c` *with* `-O` because without it
  `InitGame` is generated wrongly.

For balance: on a tight hand-shaped loop the old compiler is not bad. Compiling
the 8bpp→RGB565 span an X11 video driver needs, GCC 2.7.2.3 produces five
instructions per pixel using a scaled index, GCC 14 produces six using
auto-increment. The case for modernising is correctness, language support and
68060 tuning — not per-instruction quality.

## 8. Library gaps to expect

AMIX is SVR4.0, which predates C99 and a good deal of what portable code
assumes. Confirmed absent from `libc.a`:

- `snprintf`, `vsnprintf` — OpenTTD uses these throughout
- `usleep`

Confirmed present: `gettimeofday`, `select`, `poll`, `mmap`, `shmget`, `strdup`,
`memmove`.

Also: the headers are incomplete against their own library. `<sys/time.h>`
declares `adjtime`, `getitimer` and `setitimer` but **not `gettimeofday`**, even
though libc exports it. A port has to declare what it uses.

## 9. The 68060 removes instructions libgcc uses

This one cost the most to find and matters beyond this port.

The compat layer's `snprintf` died on `%lld` and on nothing else. Two suspects
were cleared on the machine first: `va_arg(ap, long long)` reads the right eight
bytes even when the `va_list` was passed to another function, and 64-bit
division works. Then the second of those turned out to be an artefact of the
probe -- it divided by the *constant* 10, which GCC folds into a
multiply-by-reciprocal and never calls libgcc for at all.

Dividing by a variable is a different matter:

```
step 1: va_arg, no arithmetic
va_arg in callee:          hi=0000011f lo=71fb04cb  (want hi=0000011f lo=71fb04cb)
step 2: __udivdi3
Killed
```

The reason is in libgcc itself. Its `__udivmoddi4`, compiled for a 68020, uses

```
divul %d7,%d2,%d1        /* 32x64 divide */
divull %d4,%d3,%d3
mulul ...                /* 64-bit multiply */
```

and **the 68060 removed exactly those forms.** They are meant to be emulated by
Motorola's integer support package in the kernel; this machine's kernel has no
ISP handler wired in yet, so the unimplemented-instruction trap becomes a fatal
signal. `Killed` rather than a bus error, which is why it read as memory
exhaustion at first.

The fix is to tune for the 68060, and it has to be the compiler's **default**:
passing `CFLAGS_FOR_TARGET=-mcpu=68060` to a libgcc rebuild does not reach
libgcc's own compile -- measured, the instructions survived it. Tuned for a
68060, GCC avoids those forms everywhere, libgcc's `longlong.h` included.

The first fix was `--with-cpu=68060`, on the reasoning that it only ever
avoids instructions. For integer code that holds; for floating point it does
not. It makes the 68060 the architecture as well, and GCC then uses the
single- and double-rounding FPU forms the 68040 added (`fsmove`, `fdmove`,
`fdadd`, `fdmul` and the rest), which a 68881/68882 does not have. A runtime
built that way carries 491 of them in `libgcc.a` (`__floatundidf`, `__muldc3`,
`__powidf2`...) and 123 in `libstdc++.a` (`unordered_map`'s rehash policy,
`from_chars`, `hypotf`...), and a `make` that reached `__floatundidf` died with
SIGSYS on a 68030 + 68882. So the default is now `--with-cpu=m68020-60`
(the `m` is required; `config.gcc` knows the name only with it): the 68020
instruction set and the 68881 FPU, tuned for 68020 through 68060. That avoids
both, and `-m68060` remains an option for code that will only run on a 68040
or a 68060: compiled at `-O2` from the probes, the compat layer and
`tests/wrong-code`, its output used no instruction that `-m68040`'s did not,
while `-m68040` makes a 64-bit product of two 32-bit values with the
`mulu.l` into a register pair that the 68060 removed.
`tools/check-68060-safe.py --68881` checks a binary or archive for both, and
`build-cross.sh` runs it on the installed runtime every time.

Worth noting for the kernel side of this project family: a 68060 without the
ISP cannot run *any* 68020-targeted C that divides 64-bit integers by a
variable, which includes anything compiled by a stock m68k toolchain. This is a
much larger blast radius than one printf conversion.

## 10. Building the toolchain: what the generic target does not know

`m68k-elf` is a bare-metal target and assumes newlib. Four things had to be
supplied or worked around; all four are in `toolchain/build-cross.sh` with the
reasoning attached.

- **`--disable-gcov`.** libgcov wants `MAP_ANONYMOUS` and `intptr_t`; SVR4.0 has
  neither, and the libgcc build stops in `_gcov_merge_topn.o`.
- **`--disable-multilib`.** The target otherwise builds about fifteen multilibs,
  nearly all ColdFire, each with its own libgcc and libstdc++. On a host with a
  few gigabytes free that fills the disk before the build ends.
- **A specs file** (`toolchain/install-specs.sh`). The stock specs are bare:
  startfile is just `crtbegin.o`, lib is just `-lc`, link is empty. So the
  compiler cannot link at all -- AMIX keeps its link-time `libc.so` in
  `usr/ccs/lib`, which is on no default search path -- and even if it could, the
  result would have no entry point, no interpreter and the wrong text address.
  A specs file is the supported way to retarget a GCC without patching it, and
  everything in ours is guarded on `%{!nostdlib:...}` so `tools/amix-cc.sh`,
  which names every object itself, is unaffected.
- **A one-case patch to libstdc++'s generated configure**
  (`toolchain/patch-libstdcxx-configure.py`). `crossconfig.m4` ends in a case
  that rejects unrecognised targets, and `m68k-elf` is not on its list. Since
  this is a freestanding configuration, the honest entry is an empty one.

A compiler that cannot link is not merely inconvenient: libstdc++'s configure
runs link tests, and a failure makes it set `GCC_NO_EXECUTABLES` and then abort
with *"Link tests are not allowed after GCC_NO_EXECUTABLES"*. Both drivers need
the specs -- the installed one, and the build tree's `xgcc`, which reads specs
from its own directory.

## 11. The C library gaps, measured

`snprintf` is absent from the real machine, not just from an old image. The
native linker on AMIX 2.1c says so:

```
Undefined                       first referenced
 symbol                             in file
snprintf                            /var/tmp/cca000Se1.o
```

`compat/amix_compat.c` supplies it, and borrows libc's own formatter one
conversion at a time rather than reimplementing formatting -- with one
exception. **libc's formatter does not understand C99's `ll`:**

```
snprintf(b, n, "%lld", 1234567890123LL)   ->  "287"
```

That cannot be worked around at the call site. A `long long` occupies eight
bytes of the argument list whatever conversion you write, so printing it as
`%ld` does not merely truncate the value, it leaves the formatter four bytes out
of step and every later argument comes out as garbage. So the `ll` conversions
are rendered by hand and everything else is delegated. It matters for OpenTTD
specifically: money is `int64`, and `stdafx.h` routes 64-bit output through
`OTTD_PRINTF64` / `OTTD_PRINTFHEX64`, both of which expand to `ll` forms.

The headers are also incomplete against their own library. `<sys/time.h>`
declares `adjtime`, `getitimer` and `setitimer` but not `gettimeofday`;
`<sys/select.h>` defines `fd_set` and the `FD_*` macros but does not declare
`select`. Both symbols are exported by libc. A port has to declare what it uses.

The formatter's test battery runs **both** natively and on the Amiga
(`tools/test-compat-host.sh`, `probe/compat.c`). That is not redundancy: the
battery passed on the host and died on the target, and that difference is what
localised the 68060 fault. Keep both.

## 12. C++ runs on AMIX

The gate, on the real machine:

```
$ tools/amix-cc.sh -o probe/cxxprobe -O2 probe/cxxprobe.cpp
$ tools/push-run.sh probe/cxxprobe
1 templates:  maximum(3,7)=7 maximum(2.5,1.5)=2.5
2 virtual:    area=36 (want 36)
3 new/delete: area=81 (want 81)
3 new/delete: destructor returned
4 throw/catch: about to throw from four frames down
4 throw/catch: caught, why="unwound from four frames down"
all four ok
```

Step 4 was the one genuine unknown, and it is the interesting result:
**DWARF exception unwinding works with no cooperation from the AMIX runtime
linker at all.** The exception tables are registered by `crtbegin.o` from the
`.init` section at startup, which is what an `elf` target's libgcc does when it
cannot rely on `PT_GNU_EH_FRAME` and a loader that understands it. That is the
reason this toolchain is built rather than installed, and it is now proven
rather than argued.

Two more things this required, both found the hard way.

**AMIX's C headers have no C++ linkage guards.** They are 1991 SVR4 headers: no
`#ifdef __cplusplus / extern "C"` anywhere. So a C++ file that includes
`<stdio.h>` gets a C++-mangled `printf` and does not link:

```
undefined reference to `_Z6printfPKcz'
```

That is not a corner case, it is every C header for every C++ file. The fix is
the one C++ compilers of that era used: `toolchain/make-cxx-wrappers.sh`
generates a wrapper per header, earlier on the include path, each opening
`extern "C"` and reaching the original with `#include_next`. 495 of them, from
whatever the installation actually has, because a hand-written list would
quietly miss one. Nothing in the vendor tree is modified and C compilation never
sees them.

**There is no `libgcc_eh.a` in a `--disable-shared` build** — the unwinder is
inside `libgcc.a`. `tools/amix-cc.sh` asks rather than assuming, so it works
against a toolchain built either way.

## 13. A hosted libstdc++, and what OpenTTD needs from it

The first working toolchain was `--disable-hosted-libstdcxx`, which was the
right first step: it builds `libsupc++` — `operator new`, RTTI, `__cxa_throw` —
and that is what the C++ gate needs. It is **not** enough for OpenTTD.

Measured in the 1.0.5 sources, outside `3rdparty` and the host-side build
tools: `std::map` in 18 files, `std::list` in 11, `std::set` in 2,
`std::vector` in 1, `std::string` in 2 (the tar reader), and 28 uses of
`dynamic_cast`. There are **no iostreams anywhere**, which is the good news:
iostreams are the part of libstdc++ that drags in locales, facets and wide
characters, and they are not needed.

A freestanding install does not carry those headers -- `<map>`, `<list>`,
`<set>`, `<string>`, `<vector>` and `<stdexcept>` are all absent -- and the
freestanding `libstdc++.a` carries none of the out-of-line parts the containers
call: no `_Rb_tree_insert_and_rebalance`, no `__throw_out_of_range`, no
`basic_string` instantiation. Header-only is not the same as
library-independent.

The hosted build now works, and `probe/stl.cpp` passes on the machine:

```
1 vector:   size=5 back=16
2 list:     size=3 sum=6
3 map (red-black tree, out of line in libstdc++):  size=20 m[3]=9
4 set:      size=2 first=1
5 string, and a map keyed by one:  "data/opengfx.grf" len=16  lookup=42
6 dynamic_cast (RTTI):  hit=99 miss=null
7 out_of_range from libstdc++, caught
all seven done
```

Getting there needed §14 — the header repairs — plus one more gap in the C
library itself. The Itanium C++ ABI expects `__cxa_atexit` from libc: the
compiler emits a call to it for every static object with a destructor. AMIX
knows only `atexit(void (*)(void))`, which cannot carry the object pointer, so
libstdc++ does not link. `compat/amix_cxa.c` supplies it, growing its list on
demand rather than using a fixed table, because silently dropping a destructor
past some arbitrary count is a bug that shows up as a file not flushed on a
machine nobody can attach a debugger to. Configuring GCC with
`--disable-__cxa_atexit` was the alternative; filling the gap in the C library
is preferred, because that is where the gap is, and everything else built with
this compiler gets working static destructors too.

## 14. Repairing headers that predate the language

Going from `libsupc++` to a **hosted** libstdc++ meant compiling libstdc++'s own
sources against a 1991 C library, and that is where AMIX's age stops being a
curiosity and starts being work. Four repairs were needed, and every one of them
would have hit OpenTTD too.

**K&R function definitions inside the headers.** AMIX implements `stat`,
`lstat`, `fstat`, `mknod` and `uname` as `static` functions defined in the
header itself -- wrappers around the versioned `_xstat` family -- written in
1978 syntax:

```c
static int
stat(path, buf)
const char *path;
struct stat *buf;
{ ... }
```

C has always accepted that. C++ never has, so **every C++ file that includes
`<sys/stat.h>` fails**, with errors that point at the system header and read as
if your program were at fault (`'int stat' redeclared as different kind of
entity`). Five headers in a stock installation do this.
`toolchain/make-kandr-fixes.py` rewrites them into ANSI form from the local
sysroot, into GCC's `include-fixed` -- the directory that exists precisely for
system headers that are wrong or older than the language, and which is searched
before the sysroot. The vendor tree is untouched, and the generated output
contains AMIX's own code so it never leaves the machine.

Two of those headers have a second fault, and that one breaks **C** too.
`<sys/mkdev.h>` declares `makedev`, `major` and `minor`, and `<ftw.h>` declares
`ftw`, with external linkage, and then defines them `static`. C has called that
undefined since C89. gcc 2.7.2.3 warns (`static declaration for 'makedev'
follows non-static`); GCC 14 stops. The fixer therefore also makes those
prototypes `static` (`make_static`). `<ftw.h>` was missed until October 2026,
because its definition has the return type on the signature line and a
function-pointer parameter (`int (*fn) ();`), and the converter skipped
anything it could not read. It now takes the parameter types from the header's
own prototype. That is also the right source for C++, where an empty `()`
means no arguments and would declare a second `ftw` that calls never reach.
The calls end up in libc's `__makedev`, `__major`, `__minor` and `_xftw`. Jussi
reported `mkdev.h`; `ftw.h` turned up while checking the fix.

**Missing C99 pieces**, supplied by hand-written wrappers in
`compat/include/fixed/` that reach the real header with `#include_next`:

| Missing | Where it bit | Repair |
|---|---|---|
| `FP_NAN`, `FP_INFINITE`, `FP_ZERO`, `FP_SUBNORMAL`, `FP_NORMAL` | libstdc++'s C++17 `to_chars` | tags for `__builtin_fpclassify`, which does the work itself -- they only have to be distinct |
| `ENOTSUP` | `std::filesystem` error paths | aliased to `EOPNOTSUPP`, which POSIX explicitly permits |
| `fsblkcnt_t`, `fsfilcnt_t` | `std::filesystem::space` | `unsigned long`, which is what AMIX's own `struct statvfs` fields are |

`<sys/statvfs.h>` also uses `u_long` without including `<sys/types.h>`, so it
compiles only if the translation unit happened to include that first; the
wrapper fixes the ordering trap while it is there.

**Configuration that assumes a modern target.** `std::filesystem` and
`std::stacktrace` are the parts of a hosted libstdc++ that reach hardest into
the operating system, and neither is anything a C++03 program wants.
`--disable-libstdcxx-filesystem-ts`, `--disable-libstdcxx-pch` and
`--disable-libstdcxx-backtrace` remove the parts that were still failing --
libbacktrace, given a target it could not classify, worked down its fallback
chain and settled on the **Windows** implementation, `GetModuleFileNameA` and
all.

**Telling libstdc++ what the target has.** The empty `m68k-*-elf*` case that got
the freestanding build past crossconfig is not enough for a hosted one:
libstdc++ then believes the target has no float maths and compiles its own
`fabsf`, which collides with AMIX's real one. The case now declares what the
target really has, and
`toolchain/patch-libstdcxx-configure.py` derives that list from the target's own
`<math.h>` rather than from anything typed by hand -- twenty functions, with the
`long double` variants deliberately left undeclared, because SVR4.0 genuinely
has none and libstdc++ *should* build its fallbacks for those.

## 15. No static constructor ran, and why nothing said so

With the library complete, OpenTTD compiled, linked and then died in
`std::_Rb_tree_increment` -- walking a `std::map` iterator -- with its own crash
log reporting `Blitter: none` and `Video driver: none`.

Those two lines are the clue. OpenTTD registers every driver and blitter by
constructing a global object whose constructor inserts into a static
`std::map`. If no constructor runs, the maps are never constructed either, and
the first iteration walks a tree of zeroes. A three-line probe confirmed it:

```
3 main: constructed=0 (want 1)      # and not one constructor line above it
```

**The cause is a disagreement about a section name, thirty years apart.**
AMIX's `crt1.o` calls `_init`, `crti.o` provides it, and GCC's `crtbegin.o`
contributes an `.init` fragment that walks `.ctors` -- all correct, and all
verifiable in the disassembly. But the modern linker script folds `.ctors` from
ordinary objects *into* `.init_array`:

```
KEEP (*(.init_array EXCLUDE_FILE (*crtbegin.o *crtbegin?.o *crtend.o *crtend?.o ) .ctors))
```

so the constructors land in `.init_array`, `.ctors` keeps only crtbegin's `-1`
and crtend's `0`, and `__do_global_ctors_aux` walks an empty list and returns.
On a system whose startup code knows about `.init_array` nobody notices,
because it walks that array too. AMIX's `crt1.o` is from 1991 and has never
heard of it.

Nothing anywhere reports this. It compiles, it links, it runs, and every global
object is quietly left zeroed.

`compat/amix_init.c` contributes its own `.init` fragment that walks
`__init_array_start .. __init_array_end`, and a matching `.fini` fragment for
the destructors. It is a **startfile** named in the specs rather than a member
of `libamixc99`, because a library member is pulled in only when something
references it and nothing ever references a constructor. `tools/amix-cc.sh`
adds it explicitly too: that wrapper passes `-nostdlib` and names every
startfile itself, so the specs' copy of the rule does not reach it.

After that, all four steps of the probe pass on the machine -- constructors
before `main`, in order, destructor after -- and OpenTTD 1.0.5 starts:

```
$ ./openttd -h
OpenTTD 1.0.5

Command line options:
  -v drv              = Set video driver (see below)
  ...
exit=0
```

## Conclusion

The toolchain is not a research risk, it is a build task. The ELF format, the
ABI, the startup path and the floating-point unit have all been checked against
the real machine, and the only mismatch found has a one-line fix (written
before the move to `m68k-elf`; section 4 now lists three). What remains
unproven is C++ specifically: `new`/`delete`, virtual dispatch, templates and —
the one genuine unknown — whether `try`/`catch` unwinds. That is what the next
probe answers.

## -malign-int is the ABI, and libc's __iob is the tripwire

This one cost an evening. It is written out at length because nothing about the
symptom points at the cause, and because the next person to port anything to
this system will meet it.

**The rule.** AMIX's `cc` aligns int and pointer members to 4 bytes and rounds
a struct to its widest member's alignment. m68k GCC rounds to 2. Measured with
AMIX's own compiler, and kept as `probe/abiprobe.c` so a compiler can be
checked against it rather than assumed:

| | AMIX cc | GCC, no `-malign-int` |
|---|---|---|
| `sizeof(FILE)` | **16** | 14 |
| `struct mixed { char a; short b; char c; int d; }` | 12, `d` at 8 | 10, `d` at 6 |
| `struct twoptr { char a; char *p; }` | 8, `p` at 4 | 6, `p` at 2 |
| `struct justchars { char a, b, c; }` | 3 | 3 |

The last row is the one that makes this a rule rather than a coincidence: an
all-char struct is **not** rounded up, so this is natural member alignment with
the struct rounded to its widest member — not a blanket round-to-4, which would
have produced 12 for `mixed` for the wrong reason.

**Why FILE is where it bites.** `/usr/include/stdio.h` defines `stdout` as
`(&__iob[1])`, so every call site does array arithmetic with its own idea of
`sizeof(FILE)`. libc's array is 320 bytes with `_NFILE` 20, a stride of 16. A
GCC-compiled call site computes `__iob + 14` for `stdout` and `__iob + 28` for
`stderr` — two bytes out and four bytes out, into the middle of the previous
FILE.

**What that looks like, which is the part worth remembering.** Not a crash:

- `printf` **works.** GCC turns it into `puts`, and libc indexes its own array
  correctly. So the program's help text prints perfectly.
- `fprintf(stdout, ...)` becomes `fwrite` on a FILE two bytes short of the real
  one. The flags it reads say "not writable", so it returns having written
  nothing, successfully.
- `fprintf(stderr, ...)` is four bytes out, so `_base` and `_ptr` are read from
  the middle of `__iob[1]`. Writing through those pointers stops the process
  and takes its login shell with it.

So a program prints its usage and then every diagnostic it would ever emit
disappears, and it exits 1 with zero bytes on both streams. OpenTTD did exactly
that for hours: `-h` printed 2300 bytes, and every other invocation died
silently. A redirected run leaves the file at **zero bytes**, which reads like
"stderr does not work" and is really "the write went somewhere else".

**How it was found**, since the route matters more than the answer:

1. `-h` works, everything else exits 1 with no output — so it is not the
   arguments, and stdout demonstrably works.
2. A probe bracketing each stdio call with `write(1, ...)` — a syscall, so it
   cannot buffer, cannot be reordered by a FILE, and does not depend on the
   thing under test. The last marker printed names the failing call. This is
   what turned "silent" into "`fprintf(stdout)` returns without writing and
   `fprintf(stderr)` hangs".
3. A native control on the machine: the same program built with AMIX's `cc`
   works completely. That moved the fault off the system and onto our binary.
4. `sizeof(FILE)` against `__iob`'s 320 bytes.

**The fix** is `-malign-int`, installed in the **specs** as a `self_spec`:

    replace("self_spec", "%{!mno-align-int:-malign-int}")

`self_spec` rather than `cc1`, because it rewrites the command line for every
language, so C, C++ and libgcc's own compiles get it from one place. It cannot
be a `CFLAGS` entry: one translation unit compiled without it disagrees with
every other about where a shared struct's fields are, and nothing says so at
link time. It is guarded on `-mno-align-int` so the fault can still be
reproduced deliberately.

**It is not enough to recompile the program.** libgcc and libstdc++ built
before this change are built to the other ABI, and any struct crossing that
boundary is laid out two ways — silently wrong rather than loudly hung. The
whole toolchain has to be rebuilt. `toolchain/build-cross.sh` already installs
the specs before `all-target-libgcc`, so a clean run gets this right.

### Still open: fprintf and `ll`

`compat/amix_compat.c` supplies `snprintf` and `vsnprintf`, which render `ll`
by hand because libc's 1991 formatter predates C99 and goes four bytes out of
step on a `long long`. It does **not** supply `fprintf`, so `fprintf` reaches
that formatter unpatched — and OpenTTD's `OTTD_PRINTF64` and
`OTTD_PRINTFHEX64` expand to `ll` forms because money is `int64`.

This has not bitten yet only because stdio was broken outright. It will bite
the moment something prints money through `DEBUG` or `usererror`. Recorded
here rather than fixed because the fix belongs with a measurement of what
actually breaks, and because a garbled number is a much friendlier failure than
the one above.

## Linking the 1991 libX11.a produces dynamic relocations that point nowhere

Unfinished, but far enough along to be worth writing down: **any binary that
links `libX11.a` carries hundreds of dynamic relocations whose offsets fall
outside the loaded image.**

    binary                       R_68K_32   COPY   JMP_SLOT
    no Xlib                             0      0          5
    references XOpenDisplay           856      1         62
    OpenTTD                          1308      3        115

The 856 have offsets from `0x0a` to `0x1f84` -- section-relative values that
were never rebased to a virtual address, in an image that starts at
`0x80000000`. Applying them writes into unmapped memory; ignoring them leaves
the data words they were meant to fill as zero.

Both failure modes are observed, and they explain two crashes that looked
unrelated:

- `probe/xref`, which merely takes the address of `XOpenDisplay` and never
  calls it, **segfaults before `main`** -- before its first `write(1, ...)`
  marker, which is a syscall and cannot buffer.
- OpenTTD starts, loads its graphics, generates a map, and dies at its first
  Xlib call with `Signal: Illegal Instruction` and **`pc=0x00000000`** -- a
  jump through a pointer that was never relocated.

**It is the modern linker that drops them.** A sibling AMIX port built one set
of GCC 14 objects twice against these same unrepaired archives, changing only
the linker:

| | ld 2.8.1 | modern ld |
|---|---|---|
| dynamic `R_68K_32` | 0 | 7453 |
| `.data` words holding a `0x800xxxxx` address | 66 | 1 |
| `.data` zero words | 963 | 2961 |

binutils 2.8.1 applies these relocations correctly. So the archives are
malformed by the letter of the ELF spec -- `sh_link` on a SHT_RELA section must
name the symbol table -- and the contemporary linker tolerated it anyway, which
is why thirty years of AMIX X clients have worked and why nobody had seen this.
The damage is GNU ld 2.43 disagreeing **silently**.

That comparison is better evidence than mine was, and the reason is worth
keeping: **a relocation count alone cannot settle it.** Zero dynamic
relocations is equally consistent with "resolved statically" and with "dropped
on the floor" -- which is exactly what makes this bug invisible. My own check
was 856 going to 0, and by that argument it was necessary but not sufficient.
What settles it here is the `.data` column above, and on this side the probe
that ran on the machine and printed `screen 0: 800x600 depth 16`. A repair
verified only by a number going to zero would not have been verified at all.

**A third route exists**, if the repair ever becomes inconvenient: compile with
GCC 14 at `--with-cpu=68060` and link with 2.8.1, where the defect never
arises. Not taken here, because this port needs C++ exception unwinding through
that link and whether it survives is an open question -- but it is the reason
the period toolchain was never exposed to this defect.

**The defect is universal, not merely common.** Of `libX11.a`'s 255 members,
236 contain `.rela` sections and **all 236 are wrong** -- 239 sections in
total. The remaining 19 are not exceptions; they simply carry no relocations.
That is the form the count belongs in: "236 of 255" invites the reader to ask
what is special about the other nineteen, and the answer is nothing. The
figures were confirmed independently against a read-only pristine AMIX mount,
by someone who went looking to disprove them.

`-lX11` alone accounts for all 856; `-lsocket` and `-lnsl` add none. The
symbols involved are libc *data*: `errno` (81 references), `__ctype` (61),
`_cleanup` (50), `getenv` (42), `_end` (37), `_etext` (29). In the SVR4 model
those need the executable to own a copy -- which is exactly what the `data.o`
member of `/usr/ccs/lib/libc.so` provides for `__iob`, and why stdio works at
all here. There is one COPY relocation (`errno`) where there should presumably
be several, and 856 per-reference relocations where there should be none.

**The lead to follow next**: `/usr/ccs/lib/libc.so` is an ar archive whose
members include `_ctype.o`, `errlst.o` and `data.o`. If the link pulls `data.o`
(for `__iob`) but not the members defining `__ctype` and friends, those symbols
stay dynamic and every reference to them becomes a relocation instead of being
bound to a local copy. Forcing those members in, or linking the matching parts
of `libc.a`, is the first thing to try.

### Two of my own measurements were wrong before this one was right

Worth recording because both produced confident nonsense:

- A control that linked `-lX11` and never referenced it proved nothing: a
  static archive yields only the members something refers to, so the binary was
  byte-identical to one linked without Xlib. Referencing a symbol through a
  function pointer is what actually pulls the library in -- 14 kB became 72 kB.
- `awk`'s `strtonum` does not exist in mawk. A range check written with it
  silently evaluated every address as 0, which turned "all offsets are below
  0x100" into a finding. The real range is 0x0a to 0x1f84, and the conclusion
  survived only because it was re-derived in Python.

## -mno-strict-align is the default

Unlike `-malign-int`, this flag changes speed, not the ABI. It is in the specs
as `%{!mstrict-align:-mno-strict-align}`, so `-mstrict-align` turns it back off.

**What it changes.** GCC's m68k back end assumes a 68000 unless told otherwise
(`m68k.cc` sets `MASK_STRICT_ALIGNMENT` for every non-ColdFire CPU, and the
`m68k-elf` target does not undo it the way `linux.h` does). A 68000 faults on a
misaligned word access, so GCC reads every `int` it cannot prove 4-aligned as two
16-bit halves joined with a shift and an `or`. That includes every `int`
argument, because the stack is only known to be 2-aligned. A function that
passes three small structs by value compiles to 42 instructions strict and 19
without. Every CPU AMIX runs on, from the 68020 to the 68060, does misaligned
access in hardware.

**What it does not change.** Measured on 31 sizes, offsets and alignments
(structs with chars, shorts, pointers, doubles, `long long`, bit-fields, unions,
nesting, `packed` and `long double`): identical under both flags. A struct passed
by value lands on the stack in the same image too; only the width of the moves
that build it changes. So objects built with and without the flag mix freely,
and libraries need no rebuild for it alone.

**Measured** by Jussi in October 2026 on a 68LC060 at 80 MHz in an A4000
(3 rounds of each build, spread under 1 %): Dhrystone 1.60x over the strict
GCC 14 build and 1.43x over gcc 2.7.2.3, which the strict build was about 11 %
*behind*. Memory, fork and context-switch figures stayed within 2 % across all
three. An emulated 68030 gave 1.6–1.8x. Floating point, which goes through the
060 kernel's FPU emulation, and `paranoia` passed in both GCC 14 builds.

**What it needs from the kernel, on a 68040.** A misaligned access that crosses
a page boundary is reported by the 68040 at the access's *start* address. A
kernel that does not handle that faults on the wrong page forever: an endless
`as_fault` loop that wedges the machine (040/060 port, ISSUE-37, found with
wolf3d). Port kernels from **68040-260728-26** on have the fix, accepted on 68040
metal. Strict code avoided misaligned word and long accesses, except through
packed data. Code built with this default can make them, so **run it on a
68040 only with a kernel at least that new.** Nobody has measured this flag on
68040 metal yet; the emulator is not evidence for the 68040's fault behaviour.
`probe/xpage.c` is the test for that day. It makes long and word reads, a
write, a read-modify-write and a compiled `memcpy`, each misaligned across a
boundary into a page that is not resident yet, and checks what came back.
Because it can wedge an older kernel, it refuses to run on a 68040 kernel
older than the fix. On 2026-10-27 it passed all nine steps on `solon` (68060
RC6 on a Z3660, kernel 68060-261003-08). That proves the probe itself, not
the 68040.

**One edge on the 68060.** `cas2` traps there at any alignment, because the 060
does not implement it, and so does a misaligned `cas` (040/060 port, ISSUE-79).
Either one ends the process: SIGKILL on the default kernel, and SIGSEGV with the
opt-in isp060 pass, by design. The flag leaves data layout alone, and GCC's
m68k back end never emits `cas2` (`sync.md` has only `cas`), so this default
creates no new case.

## Shared libraries: `gcc -shared`

```sh
m68k-elf-gcc -shared -fPIC -Wl,-soname,libfoo.so.1 -o libfoo.so.1 foo.c
m68k-elf-gcc -o prog prog.c -L. -lfoo -Wl,-rpath,/usr/local/lib
```

AMIX's runtime linker finds the library by `DT_RPATH` or `LD_LIBRARY_PATH`.
A program is linked the ordinary way. What the shared-library support adds
to every program is the deferral runner in `amix_init.o` (below) and a
`-rpath-link` that lets `ld` find `libamixrt.so.1`.

With `-shared` the driver links what an SVR4 `cc -G` links, with GCC's runtime
in PIC form:

| Start | | End |
|---|---|---|
| AMIX `crti.o`, `crtbeginS.o` | objects, `-lamixrt` (as needed), `-lgcc` | `amix_initS.o`, `crtendS.o`, AMIX `crtn.o` |

It links no `crt1.o` (so no `_start`), no `libc.so` and no `libamixc99`.
`libamixrt.so.1` is linked `--as-needed`, so a library records
`DT_NEEDED libamixrt.so.1` only if it uses something from it: see
"libamixrt.so: the runtime a shared library needs" below. The
output has no interpreter, is linked at 0 as AMIX's own libraries are, and
gets the same `--hash-style=sysv -z norelro --build-id=none` as a program.
`--warn-textrel` reports an object compiled without `-fPIC`. AMIX loads such a
library, but each process then gets its own copy of the text.

**Constructors run during the program's start-up, not from `DT_INIT`.** The
runtime linker in `libc.so.1` calls each library's `DT_INIT` from `_rtld`. It
also registers a routine with `atexit` that calls each `DT_FINI` (`_rtld` and
`_rt_do_exit`, offsets 48 and 52 of a link-map entry). It never reads
`DT_INIT_ARRAY`, so `amix_initS.o` brackets the arrays itself (the `-shared`
linker script defines no `__init_array_start`; `compat/amix_init.c` says
how), and `_fini` walks `.fini_array`.

`_init` cannot walk `.init_array` there and then. `_rtld` runs the `DT_INIT`s
before `_rt_setup` calls `_rt_setaddr`. That function points 25 of libc's own
references at the program's copies of the data: `__iob`, `_lastbuf`, `_smbuf`,
`_bufendtab`, `errno`, `_environ`, `_fp_hw`, `__flt_rounds`, `__ctype`, the
`getopt` and timezone variables, `_cur_locale`, and `malloc`, `free`, `calloc`
and `realloc`. Until then the library already uses the program's copies and
libc still its own. A constructor's `printf` filled libc's private `stdout`,
its `fflush` flushed the program's, and the text never appeared. That was
measured on a 68030 and a 68060, though the constructors had run. `crt1.o` has
not set `_environ` yet either.

So `_init` hands the walk to `__amix_dso_init`, in the program's
`amix_init.o`. The program's own start-up runs the walks from its
`.init_array` at priority 100: after `crt1.o` has set `_environ` and libc is
consistent, after libstdc++'s standard streams (priority 90), and before the
program's own constructors. Like those, they run before `__fpstart`. A library
that `dlopen` loads later runs when the `dlopen` returns (below).

They run last in, first out. `_rtld` loads objects breadth first: it walks
its list of link maps and appends each object a `DT_NEEDED` names, and the
appended ones are walked too, so a library's dependencies are loaded however
deep they are, and each only once. It relocates every object before it calls
any `DT_INIT`, then calls the `DT_INIT`s in list order, which puts a library
ahead of the libraries it NEEDs: libXmu, then libXt. Read off `_rtld` in
`libc.so.1`. Running the deferred walks backwards initialises a library's
dependencies first, as an ELF system does. `_rt_do_exit` calls the `DT_FINI`s
in list order, a library before its dependencies, which is already the right
order for finalisation.

The runner is part of `amix_init.o`, which every program links, not a member
of `libamixc99`: a library that the program reaches only through another
library's `DT_NEEDED` must still find it, and `ld` searches archives before it
reads such a library. The specs export `__amix_dso_init` and
`__amix_dso_batch` from every program, so that a library it opens with
`dlopen` finds them even when the program links no library of ours.

**`dlopen` initialises dependencies first too.** Inside one `dlopen` the
runtime linker calls the `DT_INIT`s of what it loads in the same load order,
the opened library before its dependencies: measured on a 68030 and a 68060,
`solib-mid` ran before `solib-dep`. The specs link every program and every
library with `--wrap=dlopen`, so `dlopen` arrives at `__wrap_dlopen`
(`compat/amix_dlopen.c`: `libamixc99` for a program, `libamixrt` for a
library). That brackets the runtime linker's `_dlopen` with
`__amix_dso_batch`: while it runs, the runner only queues the walks the
libraries hand it, and afterwards it runs them newest first. A constructor
that itself calls `dlopen` gets its own bracket, and its libraries are
initialised before it returns.

Every program carries the runner, used or not: 172 bytes of text, 12 of bss,
a 4-byte `.init_array` entry (which also adds `DT_INIT_ARRAY` and
`DT_INIT_ARRAYSZ` to `.dynamic`; AMIX's runtime linker ignores both), and the
two exported symbols, about 75 bytes of `.dynsym`, `.dynstr` and `.hash`; a
program file grows by about 500 bytes. A program linked with this runtime
differs from one linked before it by that and nothing else: the same programs
linked with the new specs and the old `amix_init.o` are byte-identical to the
old ones.

`amix_initS.o` refers to `__amix_dso_init` weakly. When it resolves to 0 --
a program linked by something else -- the library runs its own walk at once
from `DT_INIT`, in the runtime linker's order, and a program's `dlopen` is
the plain one.

**Weak references are safe.** `crtbeginS.o` refers weakly to
`__register_frame_info` and the `_ITM_` functions. AMIX's own libraries have no
weak symbols at all. Its runtime linker treats an unresolved `STB_WEAK` symbol
as 0 rather than failing (`do_reloc`, after the `_lookup` call).

**Where a library's runtime comes from.** AMIX's own libraries have no
`DT_NEEDED`. `libc.so` at link time is an archive: `libc.so.1` plus static
members built without PIC, which cannot go into a shared library. A library
built here takes what `libc.so.1` exports from `libc.so.1`, which is always
loaded, and never NEEDs it. What `libc.so.1` does not export -- `snprintf`,
`__cxa_atexit`, `gettimeofday`, `select` -- it takes from `libamixrt.so.1`,
and NEEDs that (next section).

A program still links `-lamixc99 -lc` statically, for what it calls itself and
for what the libraries named on its command line leave undefined, and `ld`
exports those copies. The runtime linker looks in the program first, so they
win: a library and the program share one `srand48` seed, one syslog mask and
one destructor list. `libamixrt.so.1` serves the libraries the program reaches
only through another library's `DT_NEEDED`, whose undefined references `ld`
reads after it has searched the archives, and the libraries loaded with
`dlopen`. `--copy-dt-needed-entries` does not help with the first:
`tools/test-shared-indirect.sh` links a program against a library that NEEDs
another, naming only the first, and checks the result.

The C++ runtime is not in `libamixrt`. It is in `libstdc++.so.6`, which
`g++ -shared` links (see "The shared C++ runtime" below). Four
consequences:

- Build a C++ library with `g++ -shared`. It NEEDs `libstdc++.so.6` and
  carries no copy of the runtime. `gcc -shared`, or `g++ -shared
  -nostdlib++`, leaves the runtime's symbols undefined, to be found at run
  time in whatever provides them; `g++ -shared -static-libstdc++` copies the
  static, non-PIC runtime into the library, and `--warn-textrel` says so.
- A C++ program that uses a C++ library links with `g++ -shared-libgcc`, so
  that it takes the runtime from `libstdc++.so.6` too. Linked the default
  way it carries a static copy of its own, and `libstdc++.so.6` stops it at
  start-up with a message, because exceptions cannot cross between the two.
  A C program needs no option: it links nothing of the C++ runtime.
- A C++ library reached only through another library's `DT_NEEDED` links:
  what it needs of the runtime is in `libstdc++.so.6`, which the library
  NEEDs, and `-rpath-link` finds it.
- `libgcc` is linked into each library. Its members are hidden, and its
  integer helpers (`__divdi3` and the rest) have no absolute relocations.
  Its floating-point helpers (`lb1sf68.S`: `long double` conversions,
  `__fixunsxfsi` and the like) have: a library that uses them gets text
  relocations. `libstdc++.so.6` is linked against a position-independent
  build of libgcc for that reason.

**C++ static destructors run at exit, from `libamixc99`.** A library's static
objects register with `__cxa_atexit` like the program's own, into one list:
the program's when it has `libamixc99`'s `amix_cxa.o`, as every C++ program
does, otherwise `libamixrt`'s. At exit one hook runs them all, newest first,
before stdio's `_cleanup`. `crt1.o` registers `_cleanup` just before it runs
the program's constructors, so in a program the hook is registered by one of
them, at priority 101. `libamixrt` has no constructors; its copy registers the
hook on the first `__cxa_atexit`, which comes from a library constructor that
the program's start-up runs, after `_cleanup` is registered. Registering it
from a library's `DT_INIT` would be too early: the hook would run after the
last flush. A library's `DT_FINI` calls
`__cxa_finalize` with the library's own handle, through `crtbeginS.o`. That
runs the library's entries and leaves everyone else's, so `dlclose` runs a
library's destructors, and at exit the call finds them already done.
`tools/test-compat-host.sh` checks which entries each call runs, and the exit
order against a stand-in `_cleanup`.

**Exceptions cross a library when everything uses one runtime.** The
unwinder in `libgcc.a` is built with hidden symbols, so a program linked
the default way has a private copy, and a shared library cannot register
its `.eh_frame` with it. `libstdc++.so.6` exports the unwinder: every C++
library linked with `g++ -shared`, and every program linked with
`g++ -shared-libgcc`, registers with that one copy, and an exception can be
thrown in one object and caught in another. Mixing the two is what
`libstdc++.so.6`'s start-up check stops.

**Function addresses differ across the boundary.** Measured on AMIX 2.1c. When
a program takes the address of a library function, `ld` gives the program a
canonical address in its own PLT. AMIX's runtime linker resolves the library's
references to the library's own definition, so the two addresses compare
unequal. libXt's `_XtInherit` is the known case. X11's own fix also works
here: link the compared function into every client from a small static
archive, and the library's references then bind to the program's copy.

**A library's pointers to its own exported data.** libXt has
`coreWidgetClass = &widgetClassRec`. A client that subclasses a widget uses
`widgetClassRec` directly, so `ld` gives the client a copy of it
(`R_68K_COPY`), and the runtime linker, which looks in the program first, has
to bind libXt's pointer to that copy too. It can only do that if the
library's relocation names the symbol. Unpatched, m68k-elf gas writes it as
section+offset even with `-fPIC`: m68k-elf is an embedded target to binutils,
so `EXTERN_FORCE_RELOC` is off. `ld` then emits `R_68K_RELATIVE`, the pointer
keeps pointing at libXt's own copy, and `XtIsWidget` fails on the client's
class chain: a shared xterm crashed in `VTInitialize`. Every class record a
client subclasses is hit this way, in Motif and CDE as much as in Xt.
`toolchain/patches/binutils-pic-global-relocs.patch` makes gas keep a
relocation against a global symbol of default visibility on that symbol when
it assembles PIC code. gcc passes `--pcrel` to gas for `-fpic` and `-fPIC`,
not `-k`, so the patch tests either. Local, hidden and protected symbols still
become section+offset, and an object assembled without either flag is
byte-identical to before. Pointers to functions keep their symbol too, but
that does not fix function-address equality: see the paragraph above.
`tools/test-pic-globals.sh` checks the object, the library and the program.

`tools/test-shared.sh` builds a C library with a constructor and a destructor
(`probe/solib-c.c`) and a C++ library with a static object
(`probe/solib-cxx.cpp`). It links two programs against them and checks the
results with `readelf`: `ET_DYN`, the `SONAME`, no interpreter, `DT_INIT` and
`DT_FINI`, no text relocations, `DT_NEEDED libamixrt.so.1` and nothing else,
nothing of the startup code exported, the library names first in `.dynstr`,
a program that does not NEED
`libamixrt.so.1` itself, and every undefined symbol defined by the program,
`libamixrt.so.1` or `libc.so.1`. It stages everything in `build/test-shared/`
with `run-shared.sh`, to be copied to the machine and run there;
`docs/shared-library-tests.md` covers that run and the others.

## libamixrt.so: the runtime a shared library needs

`libamixrt.so.1` is what a shared library built here needs and `libc.so.1`
does not export, in one position-independent shared object:

- `libamixc99`, built with `-fPIC`: `snprintf`, `vsnprintf`, `usleep`,
  `strcasecmp`, `strncasecmp`, `strsignal`, `__cxa_atexit`,
  `__cxa_finalize`, and `__wrap_dlopen`;
- our own implementations of functions AMIX has only as static members of
  `usr/ccs/lib/libc.so`: `gettimeofday` and `settimeofday`, `select`,
  `truncate` and `ftruncate`, `realpath`, `getitimer` and `setitimer`,
  `sysinfo`, and the tables `sys_errlist`, `sys_nerr`, `_sys_siglist` and `_sys_nsig`;
- the second wave, for CDE's shared libraries (ToolTalk, the calendar, the
  terminal and search libraries): `siglongjmp`, `vfork`, `_fpsetround` and
  `_fpsetsticky` (with `fpsetround` and `fpsetsticky`), the syslog group
  (`openlog`, `syslog`, `vsyslog`, `closelog`, `setlogmask`), `getmntent`
  and `getmntany`, and the utmpx group (`getutxent`, `getutxid`,
  `getutxline`, `pututxline`, `setutxent`, `endutxent`, `utmpxname`,
  `updutmp`).

The second wave behaves as libc's members do, read off their code: the same
structures, files and return values, the oddities included -- `sigsetjmp`
in `libc.so.1` never saves the signal mask whatever it is asked, so
`siglongjmp` restores none; `_fpsetround` returns the FPCR's precision and
enable bits rather than the previous mode, and `libm.a`'s `sqrt` restores
the mode with that; nothing is logged before `openlog`; `pututxline` keeps
`/var/adm/utmp` in step with `/var/adm/utmpx`. Each file's comment lists
what it does and the few places where libc's member reads or writes memory
it never set, which ours do not. `vfork` is libc's entry instruction for
instruction (it cannot be a C function: the child runs on the parent's
stack), with only the error branch's target changed. `siglongjmp` resumes
the context `libc.so.1`'s own `sigsetjmp` saved, a `ucontext_t`, with
`setcontext`. Left out of the groups, because no library calls them:
`makeutx` and `modutx`, which talk to `init` through `/etc/initpipe`,
`updwtmpx`, and `fpgetround` and `fpgetsticky`.

`environ` is not in `libamixrt`: it is the program's own data (see below),
and every program exports it.

Libc's own members cannot be used: they are not position-independent, so a
library linking them gets text relocations (8 for `gettimeofday` alone,
measured), and every page those touch is copied for each process, which is
what a shared library is meant to avoid. Ours are written from the system-call
interface in the headers (`compat/amixrt_*.c`); the tables are copied from
libc's `errlst.o` and `siglist.o` in the sysroot when the library is built
(`tools/gen-amixrt-tables.py`), so they read exactly as `strerror` does.

The rules it is built to:

- **It defines nothing `libc.so.1` exports**, so the order in which the
  runtime linker searches the two never matters.
- **It initialises nothing of its own.** It is linked `-nostartfiles`: no
  `DT_INIT`, no `DT_FINI`, no constructors. `_rtld` calls a library's
  `DT_INIT` before its dependencies', and other libraries may call into
  `libamixrt` from theirs; zero-initialised data is all it relies on.
- **It NEEDs nothing.** `libc.so.1` is always loaded, and the runtime linker
  recognises it only by the name `/usr/lib/libc.so.1`.
- **Default visibility.** The program's copy of a function wins whenever the
  program has one, so state with one instance per process stays single: the
  interval timers' kept period, the destructor list. The functions that share
  state are kept together, as in libc, so a process uses all of a group from
  one copy. One case is left: a library opened with `dlopen` binds to
  `libamixrt` when the program has its own copy but `ld` saw no reason to
  export it.
- **No text relocations**: it is linked `-z text`.
- **errno through the GOT, never through `_cerror`.** A failed system call
  stores `%d0` in `errno` and returns -1 in `__amixrt_cerror`
  (`compat/amixrt_syscall.S`), which reaches `errno` through a GOT entry
  the runtime linker fills when it loads the library: the program's `errno`
  when it has one, which `libc.so.1` then uses too. It used to branch to
  `libc.so.1`'s `_cerror` through the PLT. `_cerror` takes the error number
  in `%d0`, and the first call through a PLT entry goes through the runtime
  linker's lazy binding, which returns with the resolved address in `%d0`,
  so the first failure in a process set `errno` to `_cerror`'s address
  (`0xC101FEE0`, measured on k30 and k46 by `solib-main-rt`'s `sysinfo`
  line). Assembly that hands a register argument to another object must
  not go through a PLT entry; C calls are not affected.

`gcc -shared` links it `--as-needed`, from a directory of its own
(`$prefix/m68k-elf/lib/amixrt`) that the specs find next to the compiler with
`%:find-file`, so the toolchain stays relocatable. Every link passes
`-rpath-link` to that directory: `ld` looks for a NEEDED library along
`-rpath-link`, `-rpath` and its default directories, never along `-L`. A
program does not NEED `libamixrt.so.1` itself. On the machine it goes in
`/usr/lib`, where the runtime linker looks without `LD_LIBRARY_PATH`.

More functions go in when a library needs them, grouped as libc groups them.
Of libc's 101 archive members, 90 define nothing `libc.so.1` exports:

| Kind | Members | In `libamixrt` |
|---|---|---|
| Thin system-call wrappers, no state | adjtime, fstatfs, getdents, gtty, hrtsys, mincore, mlockall, munlockall, _nfssys, nfssys, plock, rfsys, seteguid, statfs, stty, swapctl, syscall, sysfs, sysinfo, uadmin, ustat, utssys, vfork (23) | sysinfo (ToolTalk and DtSvc call it), vfork (ToolTalk; `compat/amixrt_vfork.S`); the rest when needed, through `__amixrt_syscall` (`compat/amixrt_syscall.S`), numbers from `<sys/syscall.h>` |
| The old `stat` entry points | stat, fstat, lstat (3) | never: `<sys/stat.h>` inlines `_xstat`, which `libc.so.1` exports |
| Code with no state | gettimeofday, select, truncate, realpath, errlst, siglist (first wave); siginfolst, sigflag, siglongjmp, makectxt, ffs, insque, isnanf, modff, l3, cfree, cftime, gethz, ctype, psignal, psiginfo, str2sig, str2id, ttyslot, putpwent, getpw, gcvt, the six fpget/fpset, getmntent, getvfsent, hrtnewres, hrtcftime, hrtstrftime and the `dl_t` arithmetic (47) | first wave in; siglongjmp, fpsetrnd, fpsetsticky, getmntent (second wave); the rest when needed |
| State, one per process | getsetitimer (first wave); drand48, syslog, crypt, getpwent, getgrent, getspent, lckpwdf, getut, getutx, ssignal, ecvt, hrtctime (13) | syslog and getutx (second wave; getutx without makeutx, modutx and updwtmpx); the rest when needed, each group whole |
| Tied to libc's internals | memalign, valloc (they cut blocks out of libc malloc's headers), mcount, _shrd_data (4) | not as they are |

The other 11 members define names `libc.so.1` exports as well: mostly data
the program owns (`__iob`, `_environ`, `optarg`, the timezone variables),
which `_rt_setaddr` rebinds libc to, and `_cerror`. Three of them also define
a name it does not export: `environ` (every program has it, `crt1.o` pulls
it in), the FP-exception commons of `fpstart0.o`, and the `sys3b` wrapper.

`environ` belongs to the program. `crt1.o` stores the environment in
`_environ`, which libc's `sh_data.o` defines with `environ` as a weak second
name. `ld` always exports `_environ`, because `libc.so.1` defines one too and
must be rebound to the program's, but exports `environ` only when a library
in the link refers to it -- so a library that refers to it and is opened
with `dlopen`, or reached when the program was linked without it, could not
be loaded. The specs therefore export both from every program
(`--export-dynamic-symbol`, `toolchain/install-specs.sh`), 20 bytes of
`.dynsym` and `.dynstr`. A second `environ` in `libamixrt` would be wrong:
nothing would ever set it. A library's undefined `environ` is satisfied by
the program, which a check of a library against its NEEDED libraries alone
has to know.

**What it costs.** The text segment is 27,640 bytes, shared by every
process, of which a process touches only what it calls; the data segment is
1,840 bytes (1,408 in the file, 432 of `.bss`), written by 214
`R_68K_RELATIVE` relocations (the table pointers and 30 GOT entries for the
library's own data), 4 `R_68K_GLOB_DAT` and, as functions are first called,
50 `R_68K_JMP_SLOT`, so it is private to each process that loads the
library. AMIX's 68030 kernels map in 2 KiB pages and the 68060 port's in
4 KiB, and the data segment does not start on a page boundary: measured with
`ram-measure.sh` on a 68030 with a 1.1 kernel before the second wave, a
process that loads `libamixrt.so.1` costs 2 pages of 2 KiB, 4 KiB, more than
one that does not. The second wave added 708 bytes to the data segment
(`.bss` 380 of them: the utmpx buffer) and kept it within the same two pages
of either size (0x8bf8 to 0x9328); `getmntent`'s 1 KiB line buffer is
allocated when it is first called. It is installed stripped
(`--strip-unneeded`: no `.symtab`, no DWARF, `.dynsym` kept), 30,948 bytes
on disk (22,808 before the second wave).
A process that uses no library needing it pays nothing.

`tools/test-amixrt.sh` checks all of the above on the host -- the exports
exactly, nothing shared with `libc.so.1`, everything it uses exported by
`libc.so.1`, no `DT_INIT`, no `DT_NEEDED`, no text relocations, safe on a
68060 and on a 68881 -- and stages three probes: every function called from a
library the program reaches only through another library, so `libamixrt`'s
copies are the ones used (`probe/solib-main-rt.c`); state set in the program
and read in such a library and the other way round, for `drand48`, the syslog
mask and the interval timers (`probe/solib-main-interpose.c`); a library
stack loaded with `dlopen`, whose dependencies must be initialised first
(`probe/solib-dlopen.c`); and the second wave against libc's own members:
`probe/libc-calls.c` is built into a program that links libc's members and
into a library reached through another one, so its calls are `libamixrt`'s,
and `run-amixrt.sh` compares the two programs' output line for line. It also
checks that every staged file's segments map right in 2 KiB, 4 KiB and
8 KiB pages, that `vfork`'s text is libc's byte for byte, and that every
program exports `environ`; and it runs `_fpsetround`, `_fpsetsticky` and
`siglongjmp` side by side with libc's members, taken from the sysroot,
under qemu-m68k's 68040 and 68060 (`tests/amixrt-qemu/libc-diff.c`).
`tools/test-compat-host.sh` runs `realpath` and `select` on the host against
its own, and the getmntent, syslog and utmpx groups with AMIX's record
layouts (`probe/amixrt-libc-host.c`, `tests/host-shim/`).

## The shared C++ runtime: libstdc++.so.6

A C++ library linked with the static runtime carries its own copy of
`operator new`, `__cxa_throw`, the personality routine, `type_info` and,
through `libgcc.a`, the unwinder. That copy is not position-independent:
in CDE's `libtt.so` and `libDtSvc.so` it is about 17 KB of text
relocations each, pages that turn private in every process. And each
library has its own exception globals and its own registry of `.eh_frame`
sections, so an exception thrown in one library ends in `terminate` as soon
as it reaches a frame of another object.

Two ways out were weighed:

| | PIC static archives, a copy per library | One shared runtime |
|---|---|---|
| Text relocations | gone | gone |
| Runtime state | one per library | one per process |
| Exceptions across libraries | still `terminate`: each copy's unwinder sees only its own library's frames, and the runtime linker binds every library's `__cxa_throw` to the first copy it finds | work |
| `type_info` | duplicated, compared by name: works | one copy for the runtime's own types |
| A library reached only through another's `DT_NEEDED` | links only if the program fills in the runtime | links |
| Programs | unchanged | unchanged unless linked with `-shared-libgcc` |
| Cost | the runtime's text in every library | 26 KB of private data per process that loads it |

PIC archives fix the memory and leave the fault, so the shared runtime is
built. The unwinder goes into the same library, exported, rather than into a
separate `libgcc_s.so.1`: one library fewer to load and relocate, and every
C++ library NEEDs `libstdc++.so.6` anyway.

**How it is built.** GCC builds no shared library for `m68k-elf`: to libtool
the target has none. `toolchain/build-cxx-shared.sh` makes one from GCC's
build tree after the static libraries: libgcc's build directory, copied,
made in its shared-library mode (every member compiled `-fPIC`, without the
static archive's `-fvisibility=hidden`); libstdc++ configured again from the
static build's own `config.status` and `config.cache`, so with the same
configuration, and made with `-fPIC -DPIC` added to the same flags. Not
`-D_GLIBCXX_SHARED`: that adds only compatibility symbols for old binaries,
which need symbol versioning. So the library holds exactly the static
library's code, position-independent, linked by `gcc -shared` like any other
library here: no symbol versions, a SysV hash table, the library names first
in `.dynstr`, `DT_INIT` handing the constructors to the program's runner,
`DT_NEEDED libamixrt.so.1` for `__cxa_atexit`, `snprintf` and the rest, and
`-z text`, so a text relocation is an error. The libgcc members other than
the unwinder are hidden in it (`--exclude-libs`).

Three things are left out or replaced, because AMIX has them only in the
static, non-PIC `libm.a`:

- `math_stubs_long_double.o` wraps eighteen libm functions as their `long
  double` forms, which SVR4.0 lacks. It is in `libstdc++_nonshared.a`, which
  the link-time `libstdc++.so` (a linker script) names after
  `libstdc++.so.6`, so a program that calls `sinl` still links.
- `floor`, which the hash tables' rehash policy calls, and `frexpl`, for
  `std::hash<long double>`, are hidden copies of our own in
  `compat/amix_cxxrt.c`. `tools/test-compat-host.sh` compares `floor` with
  the host's over 400,000 values; built for m68k and run under qemu-m68k
  as a 68030, a 68040 and a 68060, it matched the host on 4,022 of them.

**Measured** (GCC 14.2.0): 1,796,424 bytes stripped. The text segment,
1.77 MB, is shared by every process; the data segment, 26,476 bytes in
memory (`.data.rel.ro` 13,304, `.got` 8,392, `.bss` 4,276), is private to
each process that loads the library, about 13 pages of 2 KiB on a 68030 or 7
of 4 KiB on a 68060. At load the runtime linker applies 4,537 relocations,
of which 941 are PLT slots and 2,282 need a symbol lookup. That is the price
of one copy of the runtime; for a process that loads two C++ libraries it is
already less than the two static copies' text relocations, and it is the
only arrangement in which exceptions cross. Not yet measured on a machine:
the time the relocations take at start-up on a 68030.

**Where it is, and who gets it.** `$prefix/m68k-elf/lib/cxxrt`, a directory
of its own, which the specs put on the library path ahead of the one holding
`libstdc++.a` for `-shared` and `-shared-libgcc` only. So:

- `g++ -shared` makes a library that NEEDs `libstdc++.so.6`.
- `g++ -shared-libgcc` makes a program that takes the runtime from it.
  `-shared-libgcc` is GCC's own option for the shared unwinder, and the
  unwinder is in `libstdc++.so.6`. A new option name cannot be used: the
  driver accepts an option it does not know only from a `-specs=` file.
- A program linked the default way is the same, byte for byte, as before:
  `tools/test-cxx-shared.sh` checks it against `-static-libstdc++`, and the
  programs linked before and after this change, in the same prefix and after
  a rebuild of it, are identical. A library linked with `gcc -shared` has the
  same code, data and symbols, but its GOT slots can come in another order:
  ld orders them by where its hash table put them, and any change to the
  library path, even one more `-L` directory that holds nothing it reads,
  changes that.
- `-static-libstdc++` still links the static runtime: ld then looks for
  archives only, and `cxxrt` has no `libstdc++.a`.

On the machine `libstdc++.so.6` goes in `/usr/lib`, beside `libamixrt.so.1`.

**Not mixing them.** A program linked the default way against a C++
library has two runtimes: its own static copy, which ld exports because the
library refers to it, and `libstdc++.so.6`. The runtime linker looks in the
program first, so the library's `__cxa_throw` runs the program's copy, whose
unwinder has never seen the library's frames, and the first exception
thrown in the library ends in `terminate`. `compat/amix_cxxrt.c` checks at
start-up, from `libstdc++.so.6`'s constructors: it compares the addresses
`__gxx_personality_v0`, `__cxa_throw` and `__cxa_begin_catch` are bound to
with the library's own definitions, which the link gives a second, hidden
name. When they differ it writes

```
libstdc++.so.6: this program has a C++ runtime of its own (static libstdc++) and also loads the shared one; exceptions cannot cross between them.  Link the program with g++ -shared-libgcc.
```

and exits with status 127, before the program's constructors and `main`. A
program can legitimately replace `operator new`, so that is not compared.
The comparison goes through an empty `asm`: the compiler takes two
different names for two different objects and otherwise folds the test to
"unequal".

**Two things to know.**

- The runner runs the libraries' constructors last loaded first, so
  `libstdc++.so.6`'s, among them the standard streams', run before those of
  the libraries loaded ahead of it: the program's own C++ libraries, which
  g++ names before `-lstdc++`. A C++ library that only another library
  NEEDs is loaded after `libstdc++.so.6`, and its constructors run first:
  they must not use `std::cout`.
- A C program linked against a C++ library gets a copy of libgcc's unwinder
  from `libgcc.a`: ld fills the library's `_Unwind_Resume` from the archive
  before it reads `libstdc++.so.6`, which the library NEEDs. The copy is
  hidden, so nothing binds to it, and costs the program its size, about
  10 KB. `g++ -shared-libgcc` avoids it.

`tools/test-cxx-shared.sh` checks the library's shape, two C++ libraries
sharing types and a program in C++ and one in C using them, the default
link of static programs, and stages the programs for a run on the machine
(`docs/shared-library-tests.md`).

## GCC carries two patches: bits of a byte in memory (PR 126121)

**The fault.** BSET and BCLR with the bit number in a data register and a
memory operand use only the low three bits of the register: `bset %d0,(%a0)`
with `%d0` = 10 sets bit 2 of the byte. GCC 14.2.0 modelled the full number,
so for C whose result is defined for every shift count below 32 it emitted a
bare `bset`/`bclr %dN,<mem>` and changed the wrong bit:

```c
*p |= (unsigned char) (1 << n);   /* n = 10: (char) 0x400 is 0, *p unchanged */
*p &= ~(1 << n);                  /* n = 10: low byte 0xff, *p unchanged */
```

With the unpatched compiler both set or clear bit `n & 7` of `*p`
(measured under qemu-m68k on its 68030, 68040 and 68060, and in
`tests/kernel-codegen/bitops.c`). The same is true of a `short` or `char`
bit number. A number masked with `& 7` in the source was already right.

**The first patch.** `toolchain/patches/gcc-0001-bset-bclr-mem-bit-number.patch` is
Andreas Schwab's fix from GCC master (commit `b407be9e4b`, PR target/126121,
July 2026; not on `releases/gcc-14` or `releases/gcc-16`), regenerated
against 14.2.0, where it applies with no offset and no fuzz. It wraps the
bit number of the four memory patterns (`bsetmemqi`, `*bsetmemqi_ext`,
`bclrmemqi`, `*bclrmemqi_ext`) in `and 7`, so GCC uses them only when the
number is known to be below 8. It is the same change as the GCC 16 build's
`toolchain/patches-gcc16/0008-bset-bclr-mem-bit-number.patch`.
`build-cross.sh` applies `toolchain/patches/gcc-*.patch` to a fresh GCC tree
and rebuilds the compiler when a patch or `amix-abi.h` changes (the sum is in
`$TC_PREFIX/.gcc-inputs.sha256`), so a prefix built before a patch is
rebuilt on its next run. The patches are numbered so their order does not
depend on the locale.

**What it changes.** Only code that used those patterns. Built 2026-11-18
into a separate prefix, the compiler with only this patch has a runtime that is instruction for
instruction the same as the unpatched one's: `objdump -d` of `libgcc.a`,
`libstdc++.a`, `libsupc++.a`, `libamixc99.a`, `libamixrt.so.1`,
`amix_init.o` and `crtbegin.o` differ in nothing but the archive path. No
ABI changes and nothing already built has to be rebuilt for the patch's
sake; code built by the unpatched compiler is wrong only where it holds the
pattern, which `tools/check-bset-mem.py` finds. In the kernel code-generation
test set the only case whose code changes is `bitops` (62 to 72 bytes):
`setbit_char` becomes shift + `or.b`, and `clrbit_char`, which masks with
`& 7`, becomes `bfclr` at a computed offset.

**What the first patch does not fix.** With it, `*p &= ~(1 << n)` on a
byte no longer matches BCLR, and GCC uses the bit-field instruction instead:

```
moveq #7,%d0 ; sub.l n,%d0 ; bfclr (%a0){%d0:#1}
```

BFCLR's offset is signed and may leave the byte, so with `n` = 10 the offset
is -3 and it clears bit 2 of the byte *before* `*p`: a write outside the
object, where the unpatched compiler changed a bit inside it. Measured
under qemu on all three CPUs with three bytes `ff ff ff` and the middle one
as `*p`: GCC 14.2.0 with only the first patch leaves `fb ff ff`, GCC 16.2.0
with 0008 the same, the unpatched compiler `ff fb ff`; C says `ff ff ff`.
The same goes for a `char` bit number. (A bit array cleared with
`m[n >> 3] &= ~(1 << (n & 7))` gets `bfclr` at `7 - (n & 7)`, which is
right.)
The cause is in combine: `make_field_assignment` turns the AND of the byte
with the low part of an SImode rotate of -2 into
`(set (zero_extract (mem:QI p) 1 (minus 7 n)) 0)` without knowing that `n`
is below 8. Before the first patch `bclrmemqi` took that RTL; with it the
RTL falls through to `*insv_bfclr_mem`.

**The second patch.** `toolchain/patches/gcc-0002-bitfield-mem-offset-guard.patch`
is ours (2026-11-18), the same change as the GCC 16 build's
`toolchain/patches-gcc16/0010-bitfield-mem-offset-guard.patch`. It guards
the four bit-field writes to memory, `*insv_bfclr_mem`, `*insv_bfset_mem`,
`*insv_bfchg_mem` and `*insv_bfins_mem`: they now take only a constant,
non-negative offset. A pattern cannot tell `7 - n` from any other register
offset -- combine has already split the subtraction into its own insn --
so a register offset is refused outright, and so is a negative constant
(what `7 - n` would fold to for a constant `n` of 8 to 31). The byte is then
updated with ordinary `and`/`or`/`eor`, which is what C says for any `n`.
A guard in the back end rather than a change to combine, because it is
enough: no C bit-field has a register offset, and none of the runtime
libraries holds a bit-field write to memory with one (17 `bfextu`, 24
`bfffo`, 32 `bfins` and 37 `bftst` on memory, all constant offsets). It
also gives up `bfclr` for a number known to be below 8 (`clrbit_char`'s
`b & 7`), which now takes one instruction more. Bit-field reads from memory
are not guarded: nothing here makes GCC emit one with a register offset.
**Upstream has not been told** of either the fault or this guard.

**What the second patch changes.** Built 2026-11-18 into a separate prefix
(`build/prefix-bfguard`), with both patches: the runtime (`libgcc.a`,
`libstdc++.a`, `libstdc++exp.a`, `libsupc++.a`, `libamixc99.a`,
`libamixrt.so.1`, `amix_init{,S}.o`, `crt{begin,end}{,S}.o`) is instruction
for instruction the same as the first patch's and as the unpatched
compiler's. In the code-generation test set only the functions that used
`bfclr` at `7 - n` change: `bitops`' `clrbit_char` (7 to 8 instructions)
and, in the `byteclr` case, `clr_byte`, `clr_byte_u8` and `clr_bitmap`.
`byteclr` clears, sets and flips a byte's bit for `n` of 0..7 and of 8, 10,
15 and 30 inside an eight-byte buffer, and a bit array for `n` of 0..63.
On all three CPUs it fails with the unpatched compiler (12 wrong results:
both clears and the set, for each large `n`) and with the first patch alone
(8: both clears for each large `n`),
for GCC 14 and GCC 16 alike, and passes with both patches.

**The scan.** `tools/check-bset-mem.py` reads GCC assembly output (`-S`),
objdump listings, or objects, archives, executables and shared libraries,
and flags every `bset`/`bclr`/`btst` with a register bit number on memory
whose register it cannot show to be 0..7, and every bit-field instruction
on memory at an offset computed as `7 - n` with `n` not shown below 8
(the form the second patch removes). It
exits 1 when it flags anything, so a build can run it as a gate:

```sh
tools/check-bset-mem.py build/obj/            # every .o, .a, .s, .so under it
tools/check-bset-mem.py --objdump "$TC_PREFIX/bin/m68k-elf-objdump" prog lib.a
m68k-elf-gcc -O2 -S -o - foo.c | tools/check-bset-mem.py /dev/stdin
```

(`/dev/stdin` works for assembly only.) How it decides, and how it keeps
switch tables from looking like code, is at the top of the script and in
`tests/kernel-codegen/README.md`. A file in which it decodes nothing is exit
2, never a pass; a file with no code at all passes only with
`--no-code-ok`. Run over every program and library of the published 1.1
packages (38 packages, 201 files; 2026-11-18), it flags 61 sites: 56 real
`bset`/`bclr` in X11R6.3 code (x11r63 and xztop), each with a bit number the
source keeps in 0..7, and 5 constant tables in a stripped program's `.text`
(DES permutation tables in dropbear and xdm) that decode as `btst`. Before
the switch-table and bound fixes it flagged 535 there, 472 of them switch-table
words. The two data-only objects in the kit (`sunfont.o`) are exit 2 without
`--no-code-ok`. In an unstripped `-fPIC` object a switch table's base is
a `.L` label the assembler keeps (the table is loaded through the GOT), and
objdump prints it right after the `jmp`; a `.L` label ends only what is
known, not the function or the table (taken for a function, it made 6 false
findings in a PIC libstdc++). Each of those fixes has a regression case in
`tests/check-bset-mem/` (`tools/test-check-bset-mem.sh`). On `bitops.c` it flags `setbit_char` in
the unpatched compiler's output and nothing with the first patch. Over the
test cases, `compat/*.c` and two probes at `-O1`, `-O2`, `-Os` and `-O3` it
flags 36 sites at `-O2` with the unpatched compiler, 19 with the first patch
alone (all `bfclr` at `7 - n`) and none with both, in the `.s` and the `.o`
alike, for GCC 14 and GCC 16. Over
`libgcc.a`, `libstdc++.a`, `libsupc++.a`, `libamixc99.a` and
`libamixrt.so.1` from any of the three GCC 14 builds it flags nothing: they hold no
`bset`/`bclr`/`btst` with a register number on memory at all, and 361
bit-field instructions on memory, none at a `7 - n` offset.

## Library names first in .dynstr

AMIX's runtime linker is `/usr/lib/libc.so.1`. When `dlopen` opens a library,
its `dl_makelist` builds the handle's list of objects, the ones `dlsym` will
search: the library and, through each listed object's `DT_NEEDED` entries,
the loaded objects it depends on. For each NEEDED entry it takes the offset
from the object's own dynamic section but the string table from the first
object of the list (`libc.so.1` text 0xfcde-0xfcea: `movel %a1@(28),%d7`
with `%a1` the first link map, then `addl %a2@(4),%d7` with `%a2` the current
dynamic entry), and looks the name up among the loaded objects. The bug is
independently known to other AMIX shared-library work. AMIX's own 1991 ld
writes the names of libraries at the start of `.dynstr`, so the offsets are
small and the read stays inside the first table. GNU ld writes them after
every symbol name: a dependency's NEEDED offset is then near the end of its
own table and can lie past the end of the first one, and the lookup reads
whatever follows it. libnsl's name-to-address code opens `tcpip.so` and
`straddr.so` with `dlopen`, so any network client of a library stack can get
there.

Names first make our objects behave as AMIX's own do, no more: the read stays
in bounds, but the name found there is the first object's, so a dependency's
dependency can still be missing from the handle's list. Only a fix in
`libc.so.1` itself makes the list right.

`toolchain/patches/binutils-dynstr-needed-first.patch` makes ld place every
string named by `DT_NEEDED`, `DT_SONAME`, `DT_RPATH` or `DT_RUNPATH` (and the
rarer `DT_FILTER`, `DT_AUXILIARY`, `DT_AUDIT`, `DT_DEPAUDIT`) at the start of
`.dynstr`, in the order ld met them, before every symbol and version name. It
is done in ld rather than by a tool run after the link, because ld is the one
place every shared object and dynamic program of this toolchain passes
through, whatever the build system's link line looks like, and the change is
small: `elf_finalize_dynstr` marks those strings before `.dynstr` is laid out,
and the string table lays out and writes the marked strings first. ld still
shares the tail of one string with another, with one exception: a library name
is never made the tail of a string that is not one, since its offset would then
follow that string. A program or library with no such clash is the same size
as before; `tools/test-dynstr-order.sh` builds one with a clash
(`zlibdsoa.so.1` beside `libdsoa.so.1`) to test it. Nothing else changes:
only the order of strings in `.dynstr` and the offsets that point at them.

`tools/check-dynstr-order.py` checks the result on any ELF file, whoever
linked it: every library name lies before every other string that the dynamic
section refers to, and inside `DT_STRSZ`. It reads the file through its
program headers as the runtime linker does, so stripped files are checked the
same way. Static programs and objects pass, having no `.dynstr`. AMIX's own
`libc.so.1` fails it, with its `SONAME` as its last string: the runtime linker
never reads a `SONAME` this way, so that is harmless there, but the check holds
our files to the stricter rule. It is meant as a gate for every package that
ships a shared library or a dynamically linked program.

## `sym+N@GOT`: an addend that ld drops

In PIC code a global is reached through its GOT slot: `move.l
sym@GOT(%a5),%a0` loads the slot, which holds `sym`'s address, and an offset
into `sym` is added afterwards. gas records the load as `R_68K_GOT32O`
(`GOT16O` for `-fpic`, `GOT8O` for the byte form). An addend on one of those
has no meaning, and m68k ld drops it without a word (bfd/elf32-m68k.c: "This
relocation does not use the addend"): `ext_rec+2@GOT` and `ext_rec@GOT` link
to the same slot, measured, and the code reads or writes 2 bytes early. GCC 14
has been seen to emit the form for m68k. None was found here: 0 in the 658
objects of the twelve shared X11R6.3 libraries built for the 1.1 trial (615 of
them PIC, 5,467 GOT-offset relocations), 0 in the 486 objects of the earlier
shared Xt trial, and 0 in a set of extern array, struct and loop patterns at
`-O1` to `-O3` and `-Os`, `-fpic` and `-fPIC`, for 68020-60, 68030, 68040 and
68060. So GCC's code generation is left as it is, and the form is caught
instead.

`tools/check-got-addend.py` reads the relocations of objects and archives and
lists every GOT-offset relocation with an addend. Only objects can be
checked: ld zeroes the addend as it links, so even `-Wl,--emit-relocs` shows
nothing, and a linked file is reported as not checkable rather than passed.
`R_68K_GOT32`, `GOT16` and `GOT8` are PC-relative and carry the PC bias as
their addend (the `_GLOBAL_OFFSET_TABLE_@GOTPC` load is a `GOT32` with addend
2), so they are left alone. `tools/test-got-addend.sh` tests it on a
synthetic object with both forms, on this compiler's own PIC code and on the
objects of `tools/test-shared.sh`'s libraries.

## fold-mem-offsets is off

**The fault.** GCC 14.2.0 has a late RTL pass, fold-mem-offsets (on by
default from `-O2`), that moves the constant of an add such as
`d0 = d0 + -4` into the offsets of the memory operands that use `d0` and
deletes the add. It only does so when every use of `d0` is an address it can
adjust, and it counts every instruction it treats as a memory root as one.
On m68k a memory-to-memory move is a root for its *source* operand only, so
a register that indexes its *destination* was taken as handled when it was
not:

```c
a[count - 1] = s->v;            /* move.l 64(%a1),(%a0,%d0.l), d0 = count * 4 */
b[count - 1] = f (count);       /* move.l %d0,-4(%a0) */
```

The `-4` went into the second store and the subtraction was deleted, so the
first store wrote `a[count]`, one element past the end of a block just
`realloc`ed to `count` elements. The pass dump says it plainly: "Memory offset
changed from 0 to -4" for the second store, then "Instruction folded: d0 = d0
+ -4". Found in CDE's DtSvc (`MMDb.c`, `build_file_list`), which writes its
`mtime_list` that way. `-O1`, `-Os` (the pass skips blocks optimised for
size) and `-O2 -fno-fold-mem-offsets` were right.

**Upstream.** No fold-mem-offsets fix on `releases/gcc-14`, `-15` or `-16`
covers it (checked 2026-11-20): after 14.2.0 the pass gained a limit for
highly connected CFGs (PR 117922), a fix to the mode passed to
`memory_address_addr_space_p` (`c37b65b334`, GCC 16) and, on master only, a
rewrite on RTL-SSA with a fix for roots sharing a folded add (PR 126412).
None of them is about memory-to-memory moves; the use check of the master
rewrite still has only the special case for a stored register (read, not
tested). The AmigaPorts
GCC 16 branch fixed it (`1e6714c8f3`, Bernie Innocenti), which is why the
GCC 16 build here carries it as `patches-gcc16/0009`.

**The default.** The specs pass `-fno-fold-mem-offsets` (in `self_spec`,
beside `-malign-int`), so the pass is off at every level, for C and C++, and
for libgcc and libstdc++ as they are built. `-ffold-mem-offsets` turns it
back on. Because the specs reach the runtime's own compiles, `build-cross.sh`
now rebuilds GCC and the runtime when `install-specs.sh` changes (its sum is
in `$TC_PREFIX/.install-specs.sha256`), as it does for a GCC patch. This is the fix the toolchain relies on: the fix that exists is
not GCC's, the pass is new (GCC 14) and little used on m68k, and what it
saves is an add here and there.

**The patch.** `toolchain/patches/gcc-0003-fold-mem-offsets-mem2mem.patch`
is AmigaPorts' check, that a use which is a memory root must have the folded
register as its base, plus one of ours: the register must not also appear in
a memory destination's address, which would keep its old offset for the
same reason. Both only refuse folds. It is there for code built with
`-ffold-mem-offsets`; with it the pass deletes no add in the case above.

**What it changes.** Built from zero on 2026-11-20 in three prefixes -- 1.1 as
released (`c806d49`), with the PR 126121 patches only, and with these as
well -- and compared by `objdump -d`. The specs gain the one flag. In the
whole of `libgcc.a` the pass had deleted two adds, both in this shape, in
the unwinder's DWARF expression evaluator (`unwind-dw2.c`,
`execute_stack_op`): `DW_OP_swap` stored its first value to `stack[n]`
instead of `stack[n - 2]` and `DW_OP_rot` to `stack[n]` instead of
`stack[n - 3]`. The unwind tables GCC writes for ordinary m68k code use
neither operation, so the fault is latent, but it is in every program built
with the 1.1 toolchain that links the unwinder (C++ with exceptions); with
the pass off, or with the patch, that code is right, and nothing else in
`libgcc.a` changes. In `libstdc++.a` and in
`libamixc99.a` the pass had made only correct folds (rebuilt with the
patched pass forced on, `libstdc++.a` is the same code as 1.1's), and
turning it off costs those an add here and there: `libamixc99.a` changes in
`__cxa_finalize` only (one `subq.l #8` more), and so does `libamixrt.so.1`,
which holds the same code. `libsupc++.a`, `libstdc++exp.a`, `amix_init.o`,
`amix_initS.o` and the `crt*.o` are unchanged. The PR 126121 patches, on
their own, change no code in any of them (measured here, as on `next`):
`libamixrt.so.1` is the same file, byte for byte, and the archives differ
only in the build directory recorded in their debug information.

**The test.** `tools/test-wrong-code.sh` checks that the driver passes the
flag at `-O1`, `-O2`, `-O3` and `-Os` for C and C++ and leaves the pass on
when asked; that `tests/wrong-code/fmo.c` is the same code at `-O2` with and
without the flag, and that with `-ffold-mem-offsets` the pass deletes no add
in it; that `tools/check-bset-mem.py` finds nothing in the `byteclr` case or
the runtime libraries; and it builds `fmo` and the PR 126121 `byteclr` case
at `-O1`, `-O2`, `-O3`, `-Os` and `-O2 -ffold-mem-offsets` and runs them on
a 68030, a 68040 and a 68060 in qemu-m68k, checking every stored value. The
cases call no library, so a Linux-style `crt0.s` is all they need there.
With 1.1's compiler it reports 26 failures (the driver checks, `fmo`'s
code, `check-bset-mem.py` on `byteclr`, and every run), with the PR 126121
patches alone 19 (all of them fold-mem-offsets), and with both none. On
this branch these cases stand in for `tests/kernel-codegen/`, which belongs
to the GCC 16 comparison on `next`.

## A narrowed compare keeps its post-increment

**The fault.** combine's `simplify_compare_const` narrows an unsigned
compare of a memory word with a constant whose low bits are all ones or all
zeros to a compare of the high part alone (the block "Narrow non-symmetric
comparison of memory and constant", new in GCC 14). It checks that the
operand is memory and not volatile, but not `mode_dependent_address_p`,
which every other memory narrowing in combine checks. auto_inc_dec runs
before combine, so the address can already be a post-increment, and the
narrowed access then steps by the narrow size:

```c
for (i = 0; i < n; i++)
	if (lo[i] < 0x00200000 || hi[i] > 0x08000000)   /* cmp.w #31,(%a0)+ */
		heap = 0;
```

The loop walks half elements and reads the low half of `lo[0]` as `lo[1]`.
The same happens to `> 0x00ffffff` (`tst.b`), to masks such as
`(x & 0xffff0000) == 0` (`tst.w`), to 16-bit elements (`cmp.b`) and to
64-bit ones (`tst.l` with a four-byte step), at `-O1`, `-O2` and `-Os`;
`-fno-auto-inc-dec` and `-O0` never had it. GCC 16.2.0 has the same block
unchanged, and the GCC 16 build here (`toolchain/build-gcc16.sh`) does not
carry the patch yet; no GCC bug covers it (PR 66087, in reload, is the
same class).

**The patch.** `toolchain/patches/gcc-0004-narrow-compare-autoinc-mem.patch`
adds the one condition. It only refuses a narrowing, so the compare stays
at full width: `move.l (%a0)+,%d0; cmp.l #2097152,%d0`.

**What it changes.** Measured on 2026-12-09 against a prefix built from the
same inputs without it. The runtime is the same code: `libgcc.a`,
`libstdc++.a`, `libsupc++.a`, `libstdc++exp.a`, `libamixc99.a`,
`libamixrt.so.1`, `amix_init*.o` and the `crt*.o` disassemble identically,
and `libstdc++.so.6` has the same instructions and `.text`, its `.rodata`
8 bytes longer for the build directory's name in assertion strings. 2352
userland translation units from 24 packages' build trees (X11R6.3,
Motif, coreutils and CDE among them), compiled at `-O2
-m68020-60 -mno-strict-align` by both compilers, gave 2352 identical
objects. Their 145 byte and word compares through `(%aN)+` are therefore
all genuine byte and word data, not narrowings.

**The test.** `tools/test-wrong-code.sh` compiles `tests/wrong-code/autoinc.c`
at `-O1`, `-O2`, `-O3` and `-Os` and fails on a compare narrower than its
element through `(%aN)+`, and runs it with the other cases on a 68030, a
68040 and a 68060 in qemu-m68k against results read through volatile
accesses, which combine never narrows. Without the patch it reports 15
failures (three levels' code and every run but `-O3`'s); with it none.
