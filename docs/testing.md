# zidl — Testing Guide

---

## Test Suites

### Unit and golden tests

```sh
zig build test
```

Sequence, known-answer, and typesupport-host success output is checked by the
build runner instead of printed. Nonzero exits and failed checks still report their diagnostics. For more
detail:

```sh
zig build test --summary all             # build/test results, including cached steps
zig build test -Dverbose-tests=true      # successful C/C++/Java and library-host output
zig build integration-test --summary all # also shows optional Java/JNI skip steps
```

The Java known-answer fixture compiles with unchecked warnings treated as errors.
Generated constructors suppress only the unavoidable generic-array conversion.
Missing optional JDK tools/headers are recorded as skip steps for the integration
suite, rather than warnings during every build.

Runs:
- **Library unit tests** (678): parser, lexer, preprocessor, semantic analysis, IR builder, backend codegen, and backend interface utilities.
- **CLI unit test** (1): smoke test of the CLI entry point.
- **Zig integration tests** (8): compile the committed `test/golden/zig/types.zig` against the canonical runtime modules and run CDR round-trip and vtable tests.
- **Golden output comparison**: regenerates all backends into `build-tmp/golden-check/` and compares byte-for-byte against `test/golden/`. Any added, removed, or changed file is a failure.

Also runs the canonical codec and binding tests through `zig build test-runtime-packages`.
Run the package suites separately with:

```sh
(cd packages/zidl-cdr && zig build test)
(cd packages/zidl-bindings && zig build test)
(cd packages/zidl-cdr/c-api && zig build test)
# Temporary independent C codec reference:
(cd packages/zidl-cdr/c-api && zig build test -Dshared-primitives=false)
```

### Coverage collection

CI builds coverage executables with `zig build emit-tests -Dcoverage=true`,
including the same command in `packages/zidl-cdr`, `packages/zidl-bindings`,
and `packages/zidl-cdr/c-api`.
This selects LLVM for those executables: kcov instrumentation of the default
x86 backend's debug line addresses crashes during the lexer tests. Ordinary
builds and tests keep the default compiler backend.

The coverage job builds unmodified kcov v42 against stock elfutils. Ubuntu 24.04
has no kcov package, so that small build is cached. LLVM-built Zig 0.17 coverage
binaries work with its unpatched libdw 0.190. The default x86 backend still produces
debug information that stock libdw cannot read correctly; the old ULEB128 patch addresses that parsing problem,
but does not prevent the subsequent instrumentation crash. Selecting LLVM for
coverage removes the need to build or patch elfutils in CI. See
[the coverage job](../.github/workflows/ci.yml) for collection commands. Collector
failures and upload errors fail the job rather than publishing partial results.

Zig 0.17 also exposes compiler instrumentation through `Module.fuzz` (inline
counters and program-counter tables) and `sanitize_coverage_trace_pc_guard` for
third-party fuzzers. These are not a built-in LCOV/Cobertura reporting pipeline.
The default fuzz test runner requires Zig's server protocol, and Zig's fuzzer
coverage format is not the sanitizer `.sancov` format consumed by kcov's `--clang`
engine. Using that route would require a separate runtime/export adapter or a
coverage tool built around those counters; simply enabling it is not a replacement
for this job.

`emit-tests` also installs the static typesupport test in `zig-out/tests/`,
and the C/Zig loader hosts and three shared providers in
`zig-out/coverage-typesupport/`. CI collects the CLI's opt-in generation path
and both hosts with these providers, covering the ABI helper and callbacks
alongside the generator unit tests.

Integration tests that generate code run the zidl executable as a build step,
which kcov only measures when it runs it, so CI also runs every such step
under kcov into the same report:

```sh
zig build coverage-generators -Dcoverage=true -j1 \
  -Dkcov-generators="$PWD/coverage" -Dkcov-root="$PWD"
```

`coverage-generators` depends on every code-generation step, and only those.
With `-Dkcov-generators`, each runs under kcov and re-runs on every build, so
a cached step cannot skip its coverage. `-j1` keeps one kcov run at a time,
since each merges into the one report. Codegen paths that only integration
tests exercise therefore count as covered.

### Integration tests

```sh
zig build integration-test
```

Compiles and runs the generated C, C++, and Java code against the committed golden files:

- **C**: links `test/golden/c/types_cdr.c` with the shared native `libzidl_cdr.a`, compiles with `-std=c99 -Wall -Werror` using Zig's bundled clang. No external toolchain needed.
- **C++**: links `test/golden/cpp/types_cdr.cpp` with the shared native `libzidl_cdr.a`, compiles with `-std=c++17` using Zig's bundled clang++. No external toolchain needed.
- **Java**: compiles `test/golden/java/Types.java` + `test/integration/java/Test.java` with `javac`, then runs with `java`. Recorded as a skip step if `javac`/`java` is not on `PATH`.

### Decoder allocation validation

`zig build test-cdr-validation` compiles generated C and C++ codecs and checks
sequence schema bounds and wire extents before container allocation, using both
XCDR versions and byte orders. Rejected-input checks count C allocator and C++
STL allocations, including nested sequences, struct elements, truncated strings,
and XCDR2 collection boundaries. The suite also checks partial-decode cleanup,
wide-string spans, and patch error propagation. It is included in `zig build test`.

### C++11

`zig build test-cpp11` compiles generated C++ and `zidl_cdr.h` with `-std=c++11
-pedantic-errors` and runs it: a fixture with `long double` members, in single and split
output, and the canonical key vectors. The other C++ tests use C++17 or later. It is included in
`zig build test`.

### C++ codec allocation failures

`zig build test-cpp-codec-allocation` injects `std::bad_alloc` and
`std::length_error` into valid STL and PMR decodes. It checks error translation,
cleanup, reader limits, hash-output preservation and retry after failure, and
compiles/runs a separate smoke test with exceptions and RTTI disabled. Included
in `zig build test`. See the [contract](design/cpp-codec-allocation.md).

### CDR interop tests

```sh
zig build interop-test
```

Runs 10 Zig tests against committed CDR byte vectors in `interop/zig_interop_test.zig`. No Cyclone DDS installation required — the expected bytes are hardcoded and were generated by the Cyclone DDS harness.

---

## Golden Files

### What they are

`test/golden/types.idl` is the canonical test IDL. zidl generates output from it for all backends in two modes:

| Directory | Mode |
|---|---|
| `test/golden/zig/` | Zig, single-file |
| `test/golden/zig-split/` | Zig, `--split-files` |
| `test/golden/c/` | C, single-file |
| `test/golden/c-split/` | C, `--split-files` |
| `test/golden/cpp/` | C++, single-file |
| `test/golden/cpp-split/` | C++, `--split-files` |
| `test/golden/java/` | Java, single-file |
| `test/golden/java-split/` | Java, `--split-files` |

All files in these directories are committed and checked into git. They serve two purposes:
1. Regression detection — `zig build test` fails if any output changes.
2. Readability reference — reading a golden file shows exactly what a user would get for a non-trivial IDL.

### Regenerating golden files

After intentional changes to a backend, regenerate and commit:

```sh
zig build regen-goldens
git diff test/golden/         # review the diff
git add test/golden/ && git commit -m "..."
```

`regen-goldens` runs all four backends in both single-file and split-file modes and writes directly into `test/golden/`.

### Reviewing a diff

`zig build check-goldens` regenerates into `build-tmp/golden-check/` and compares with `check_goldens` (a bidirectional directory diff tool). The check is integrated into `zig build test` — a mismatch fails the build. To inspect the diff without failing:

```sh
diff -r test/golden/c build-tmp/golden-check/c
```

---

## Cyclone DDS Interop Harness

The `interop/` directory contains the harness used to generate the committed CDR byte vectors. Running it requires a Cyclone DDS checkout.

### Setup

```sh
make -C interop regen CYCLONE=/path/to/cyclonedds
```

This compiles zidl-generated C code alongside Cyclone DDS, serializes sample values with Cyclone, and writes the resulting byte arrays into `interop/zig_interop_test.zig`. Commit the updated file to record the new expected values.

### What's validated

The committed byte vectors test:
- Encap header byte values (`CDR1_LE = 0x0001`, `CDR2_LE = 0x0007`).
- Primitive type encoding (all IDL primitive types).
- String encoding (length-prefixed, NUL-terminated).
- Struct member layout and padding.
- `@appendable` DHEADER framing.
- TypeObject EquivalenceHash byte values (confirmed matching Cyclone's computed hash).

### Running without Cyclone

The committed byte vectors in `interop/zig_interop_test.zig` are sufficient for day-to-day development:

```sh
zig build interop-test   # no Cyclone needed
```

Only regenerate if `types.idl` or `interop/cyclone_dump.c` changes.

---

## Native and C ABI agreement

`packages/zidl-cdr/c-api` runs the C ABI contract and byte-agreement tests against
the canonical Zig codec. The default archive shares that implementation, so this
checks adapters rather than independently maintained codec correctness. Use
`-Dshared-primitives=false` to compare the retained C reference instead.
Independent known-answer vectors and Cyclone DDS interoperability checks remain
necessary for wire-format validation.

Coverage includes primitives, strings, sequences, DHEADER and ParameterList
framing, key hashing, malformed/truncated input and allocation cleanup.

---

## XRCE MicroZig Fixture

The XRCE profile fixture in `test/xrce-microzig/` is generated and tested in CI. A companion allocating fixture exercises `sequence<string>` decoding, generated cloning, and runtime `cloneOwned`, with leak checking. These fixtures are not part of `zig build test`:

```sh
# Regenerate:
zig build run -- -b zig --profile xrce \
  -o test/xrce-microzig/generated test/xrce-microzig/types.idl
zig build run -- -b zig \
  -o test/xrce-microzig/generated test/xrce-microzig/allocations.idl

# Compile and test:
cd test/xrce-microzig && zig build test
```

### Experimental typesupport library hosts (Linux)

`zig build test-typesupport-library` generates and independently builds three
wire typesupport libraries, loads them through C and Zig hosts, and checks static
descriptor consumption. It covers equivalent/conflicting exports, shared metadata,
ABI errors, dependency integrity, malformed/bounded samples and full/key-only keys.
The step is included in `zig build test` on Linux. Other platforms are not yet
qualified for these hosts. See
[`packages/zidl-typesupport/README.md`](../packages/zidl-typesupport/README.md).

Java string, frame, member, and collection validation can also be run independently with
`zig build test-java-cdr-validation`. It checks single-file, named split, and default-package split
output and runs under the main test step when `java` and `javac` are available.

`zig build test-java-runtime` exercises Java CDR APIs 1 and 2 through the runtime JAR.
`zig build java-runtime` installs the versioned JAR under `zig-out/share/java/`.
`python3 packages/zidl-cdr-java/test.py --zidl zig-out/bin/zidl` checks JAR
reproducibility, source rebuilds, and fresh native-free consumption with prebuilt
zidl in all three Java output modes. The normal Java integration targets add the
built JAR to both compiler and JVM classpaths automatically.

`zig build test-python-runtime` (also run under `zig build test` when `python3` is
available) runs `packages/zidl-cdr-python/test.py`, checking standalone pure-Python
CDR API 1 against independent wire vectors (`xcdr_known_answer/vectors.txt`,
exact 31-digit BCD fixed-point, XCDR1/XCDR2 framing and optionals, canonical key
hashes, negative inputs) plus reproducible wheel and source-archive rebuilds.
`zig build test-python-cdr` tests generated `-b python` codecs against the shared
`xcdr_known_answer` vectors and feature/negative fixtures (`test/integration/python_cdr/`).
`zig build test-python-interfaces` compiles and runs generated `Py_LIMITED_API` (`abi3`)
C extensions (`test/integration/python/test_entity.py`, `test_rich.py`) when Python C
headers (and `python3.lib` on Windows) are available.
`zig build python-runtime` installs the versioned `py3-none-any` wheel under
`zig-out/share/python/`.

`zig build test-rust-runtime` (also run under `zig build test` when `cargo` is
available) runs `cargo test --offline` on `packages/zidl-cdr-rust/` in both default
(`std`) and `--no-default-features` (`no_std + alloc`) modes, including independent
wire vectors, negative input checks, and compile-fail lifetime/API-level doctests.
`zig build test-rust-cdr` compiles and runs generated `-b rust` codecs against the
shared `xcdr_known_answer` vectors, feature/negative fixtures
(`test/integration/rust_cdr/test_features.rs`), `--no-typesupport` (zero `zidl_cdr`
dependency), and `--split-files`.
`zig build test-rust-interfaces` compiles and runs generated `-b rust --generate-interfaces`
C-ABI wrappers against native C (`test/integration/rust/test_entity.rs`, `test_rich.rs`),
including handle retirement, foreign-thread panic-contained callbacks, and C-vs-Rust
`sizeof`/`offsetof` ABI layout probes.
