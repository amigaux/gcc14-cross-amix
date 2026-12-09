# AGENTS.md

Guidance for coding agents and for anyone changing this repository. It is short
on purpose; the substance is in [`docs/TOOLCHAIN.md`](docs/TOOLCHAIN.md).

## What this is

A GCC 14 cross compiler targeting **AMIX** — Amiga UNIX, Commodore's SVR4 for
the Amiga, 1991 — with working C++, plus the parts of a C library that SVR4.0
predates. It exists because AMIX's own compiler is GCC 2.7.2.3: no C++ front
end, no `-m68060`, no C99.

The repository holds build scripts, a small compat layer, probes and
measurements. It does not hold GCC, binutils or anything from AMIX; those are
downloaded or supplied by the person building.

## Read the measurements before changing a flag

`docs/TOOLCHAIN.md` records why each setting is what it is. Several are
load-bearing in ways the flag name does not suggest, and changing one usually
produces a **working binary that behaves wrongly** rather than a build error:

- **`-malign-int` is the ABI, not a tuning flag.** AMIX's `cc` rounds a struct
  to 4 bytes; m68k GCC rounds to 2, making `sizeof(FILE)` 14 where libc's array
  strides by 16. It is set in the specs so it cannot be forgotten in one
  translation unit. The symptom when it is missing: `printf` works, `fprintf`
  writes nothing, and the program stops without a message.
- **`--with-cpu=m68020-60` is a correctness setting and must be the default.**
  libgcc's 64-bit divide built for a 68020 uses instructions the 68060 removed;
  without Motorola's ISP in the kernel they trap fatally. `CFLAGS_FOR_TARGET`
  does not reach libgcc's own compile — measured. Not `--with-cpu=68060`: that
  also makes GCC use the 68040/060-only FPU forms (`fdmove`, `fsadd`...), and
  the runtime then dies with SIGSYS on a 68030 + 68882.
  `tools/check-68060-safe.py --68881` checks both.
- **The target is `m68k-elf`, not `m68k-linux-gnu`.** The Debian m68k compiler
  looks like a shortcut: its `libgcc_eh.a` asks a dynamic loader
  (`_dl_find_object`) for exception tables and locks with pthreads, and AMIX has
  neither. An `elf` target builds the registry unwinder instead.
- **`-mno-strict-align` is a default, and it has a kernel condition.** It is
  speed, not ABI (layout unchanged, measured): 1.6x Dhrystone on a 68060. On
  a 68040, a misaligned access across a page boundary wedges a kernel older
  than the 040/060 port's 68040-260728-26.
- **`-fno-fold-mem-offsets` is a default, for correctness.** GCC 14.2.0's
  fold-mem-offsets pass (on from `-O2`) deleted an add whose register a
  memory-to-memory move's destination still used: `a[n - 1] = s->v` stored
  `a[n]`. The specs turn it off at every level; a third GCC patch,
  `gcc-0003-fold-mem-offsets-mem2mem.patch`, fixes the case for anyone who
  turns it back on. `tools/test-wrong-code.sh` runs that case and the PR
  126121 ones under qemu-m68k; run it after any change to the specs or the
  GCC patches.
- **A narrowed compare must not keep a post-increment.** GCC 14.2.0's
  combine narrowed `lo[i] < 0x00200000` in a loop to `cmp.w #31,(%a0)+`,
  which steps two bytes per four-byte element, at `-O1`, `-O2` and `-Os`.
  `gcc-0004-narrow-compare-autoinc-mem.patch` adds the
  `mode_dependent_address_p` check; `tests/wrong-code/autoinc.c` (in
  `tools/test-wrong-code.sh`) checks its code and runs it.
- **`export MAKEINFO=true`**, or binutils dies in `doc/bfd.info` minutes in.
- **The C++ linkage wrappers are generated, never committed.** AMIX's C headers
  predate C++ and declare no linkage, so a C++ file including `<stdio.h>` gets a
  mangled `printf`. They are built from whatever the local sysroot actually has.
- **`-z norelro`, and `-U__linux__ -U__gnu_linux__ -Ulinux`.** The code
  generator is a Linux cross compiler; portable sources otherwise take Linux
  paths AMIX cannot satisfy.
- **The return convention is patched into GCC: `toolchain/amix-abi.h`.**
  m68k-elf returns a pointer in `%d0` only and small structs in `%d0`/`%d1`.
  AMIX returns pointers in `%a0` (and `%d0`), and the caller reads `%a0`;
  structs always go through a buffer at `%a0`. Code that crosses between
  compilers reads the wrong register and runs on. Any GCC 14 library built
  before the header has to be rebuilt. This bullet used to say "do not add
  `-fpcc-struct-return`, the address goes in `%a1`". That was measured on
  Debian's `m68k-linux-gnu` compiler and is wrong for `m68k-elf` — a
  measurement belongs to the compiler it was taken with.
- **binutils carries two patches: `toolchain/patches/binutils-*`.** Unpatched
  m68k-elf gas writes a `-fPIC` relocation against an exported symbol defined
  in the same file as section+offset, so a shared library's pointer to its own
  exported data cannot follow an executable's `R_68K_COPY` of it. A shared
  xterm crashes on libXt's class records; `tools/test-pic-globals.sh` checks
  the fix. Unpatched ld writes the `DT_NEEDED`, `DT_SONAME` and `DT_RPATH`
  names after every symbol name in `.dynstr`, and AMIX's runtime linker reads
  a dependency's NEEDED offsets in another object's string table when
  `dlopen` loads it, so it reads past that table; ld now puts them first, and
  `tools/check-dynstr-order.py` checks any file (`tools/test-dynstr-order.sh`).
  `build-cross.sh` rebuilds binutils, and relinks `libamixrt.so.1`, when the
  patches change.
- **`sym+N@GOT` is linked to the wrong address, silently.** m68k ld drops the
  addend of a GOT-offset relocation, so the code gets `sym`, not `sym+N`.
  GCC 14 has been seen to emit it; `tools/check-got-addend.py` finds it in
  objects (only there: a linked file no longer shows it). Run it on the PIC
  objects of anything built shared.
- **GCC carries two patches: `toolchain/patches/gcc-*.patch`.** GCC PR
  target/126121: `bset`/`bclr %dN,<mem>` use `%dN & 7` and unpatched GCC
  assumed all of `%dN`, so a bit number of 8 or more changed the wrong bit
  (0001, upstream's). With that alone, `*p &= ~(1 << n)` on a byte becomes
  a `bfclr` at offset `7 - n` that reaches the byte before for `n` >= 8;
  0002 (ours, not reported upstream) lets the memory bit-field patterns
  take only constant offsets. GCC 16 carries both as 0008 and 0010.
  `build-cross.sh` applies the patches in number order to a fresh tree and
  rebuilds GCC when one changes (`.gcc-inputs.sha256`).
  `tools/check-bset-mem.py` flags both forms in objects or `-S` output;
  `tests/kernel-codegen/byteclr.c` runs them. A scan that decodes nothing
  must fail, never pass: a change to how it finds code or skips switch
  tables gets a case in `tests/check-bset-mem/` (`tools/test-check-bset-mem.sh`).
- **A shared library takes what `libc.so.1` lacks from `libamixrt.so.1`.**
  AMIX has `gettimeofday`, `select` and others only as non-PIC static members
  of `usr/ccs/lib/libc.so`; `libamixrt` holds our own PIC versions plus
  `libamixc99`, and `gcc -shared` links it `--as-needed`. It must define
  nothing `libc.so.1` exports, have no `DT_INIT` and no `DT_NEEDED`, and keep
  default visibility so a program's own copy wins. Add a function only when a
  library needs it, with the rest of its libc group, behaving as libc's
  member does. Its assembly sets `errno` through the GOT and never calls
  into another object through a PLT entry with an argument in a register:
  the lazy binder changes `%d0`. `environ` is the program's (the specs export
  it from every program), never `libamixrt`'s. `tools/test-amixrt.sh`
  checks all of it; `docs/TOOLCHAIN.md` has the reasons.
- **The shared C++ runtime is `libstdc++.so.6`, in a directory of its own.**
  `toolchain/build-cxx-shared.sh` builds it from GCC's build tree: libstdc++
  and libgcc compiled `-fPIC`, the unwinder exported from it. `g++ -shared`
  links it, so a C++ library carries no copy of the runtime; a program takes
  it only with `g++ -shared-libgcc`, so a program linked the default way is
  byte-identical to before. Mixing the two is fatal at start-up, by design:
  exceptions cannot cross two runtimes. `tools/test-cxx-shared.sh` checks it;
  `docs/TOOLCHAIN.md`, "The shared C++ runtime", has the reasons.
- **Every program carries the constructor runner, in `amix_init.o`, and
  exports it.** It runs shared libraries' constructors after libc is
  consistent, dependencies first, at start-up and, through the specs'
  `--wrap=dlopen`, after each `dlopen`. It cannot move into a library: a
  library reached only through another one, or opened with `dlopen`, must
  still find it.
- **The vendor's 1991 X archives need repairing before they can be linked.**
  Every object in `libX11.a` has `sh_link` on its `.rela` section pointing at
  itself; modern `ld` silently drops those relocations and the program jumps to
  address 0 on first use. `tools/fix-x-libraries.sh` writes repaired copies and
  leaves the originals alone.

## Nothing from AMIX, nothing private

- The **AMIX sysroot** — headers, libraries, `crt*.o`, `libc.so` — is
  Commodore's, taken from a checkout of amigaux/amix-system or a mounted AMIX
  disk (README.md, "Building"). It lives outside the repository, named by
  `AMIX_SYSROOT` in `config.sh`, and must never be committed.
- `config.sh` and `local/secrets.env` are machine-local and gitignored;
  `*.example` files are the committed templates.
- Check what is staged before committing, because `.gitignore` here is partly a
  whitelist and a new file can be invisible:

```sh
git add -A && git status --short
git diff --cached | grep -inE "AMIX_PASS=|password|secret"
```

## Probes, not debugging sessions

`probe/` holds standalone programs that each ask one question and print the
answer, flushed, in an order where a crash names the step it died in. Every
fact in `docs/TOOLCHAIN.md` was established this way. Add a probe rather than
reasoning about what the machine probably does.

Four lessons from the probes that already exist:

- **Run the same battery on the host where the code is portable**
  (`tools/test-compat-host.sh`). The formatter's tests passed natively and died
  on the Amiga, and that difference is what localised the fault.
- **Make a probe prove what you think it proves.** The first 64-bit probe
  divided by the constant 10, which GCC folds into a multiply — so it cleared
  libgcc's divide routine without ever calling it, and sent the hunt the wrong
  way for an hour. If a probe is meant to exercise a library routine, make the
  operands `volatile`.
- **A C probe has to ask for the compat layer by name: `-lamixc99`.**
  `amix-cc.sh` adds it for C++, but the C path links only `-lgcc -lc`, and the
  functions SVR4.0 predates live in the compat library — `usleep` among them.
  The symptom is `undefined reference to 'usleep'` from a file that compiles
  without a warning and whose call links cleanly from C++, which reads as a
  problem in the source rather than in the link line.
- **`amix-cc.sh` passes no `-O`, so a probe is built at `-O0` unless it asks.**
  A probe built that way measures its own loop, not the machine, and it does so
  plausibly enough to be believed. A memory-bandwidth probe here reported
  8.5 MB/s at `-O0` and 13.7 MB/s at `-O2` for the same loop on the same
  hardware; worse, a proposed optimisation looked worthless at `-O0` and 12%
  faster at `-O2`, so the two builds gave opposite answers to the question the
  probe existed to settle. The tell is a probe whose numbers do not line up
  with the optimised program it is supposed to explain: if the probe is slower
  than the real thing, suspect the probe's flags before the machine.

## Running things on a real machine

Optional, and only needed to verify against hardware. `tools/hw.py` runs
commands over telnet and `tools/push-run.sh` moves a binary across by TFTP and
runs it. Both read the address and login from `local/secrets.env`.

Four traps worth knowing before blaming the machine. Each of them answers
without an error, which is what makes them expensive:

- **A command longer than 256 characters is silently dropped**, not run — that
  is the terminal's canonical-mode line limit. It produces no error and the
  command still echoes back, so it looks like a machine that accepted the work
  and hung. `hw.py` splits long commands across a file to avoid it. The tell,
  if you meet it elsewhere: a `cp` on the same line leaves no file behind, and
  no amount of machine slowness explains that.
- **Wait for a process to exit, not for text in its log.** A wait loop grepping
  for a marker matches the marker inside the *echoed* command, long before that
  command has produced anything.
- **This `grep` has no `-E` and no `\|`.** Alternation is a GNU extension, so
  `grep "amiwm\|twm"` matches nothing at all and exits quietly. The output is
  an empty list that looks like an answer: it was read here as "no window
  manager is running" while one was. Use one `grep` per pattern.
- **`awk "{print \$2}"` never reaches awk.** In double quotes the *remote*
  shell expands `$2` — an unset positional parameter — to nothing, leaving the
  program `{print }`, which prints the whole line. So
  ``kill `ps -ef | grep X | awk "{print \$2}"` `` hands `kill` an entire `ps`
  line. Here it answered `invalid id`; the dangerous case is the one where it
  fails silently and the process is assumed killed. Quote the awk program with
  single quotes, or skip awk: `... | while read user pid rest; do kill $pid;
  done`.
