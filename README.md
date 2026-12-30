# zidl — An OMG IDL Parser and Code Generator

An OMG IDL 4.2 parser and code generator written in Zig.
zidl generates language bindings and type support (CDR serialization, TypeObject/TypeIdentifier)
for all supported targets.

## Goals

- Parse IDL 4.2 per OMG formal/18-01-05
- Generate correct output for (in priority order):
  - Zig — type definitions + CDR serialization + TypeObjects/TypeIdentifier (primary target, implemented)
  - C — type definitions + serialization + TypeObjects (embedded FFI and standalone use, implemented)
  - C++11 — type definitions + serialization + TypeObjects (formal/25-03-03 v1.0, IDL4-native, implemented)
  - Java — type definitions + serialization + TypeObjects (formal/21-08-01 v1.0, desktop/server only, implemented)
  - Python 3.10+ — type definitions + serialization + TypeObjects (implemented)
  - C# / .NET — planned
  - Rust — type definitions + serialization + TypeObjects (implemented)
- Generate DCPS abstract API from IDL for bootstrapping a Zig DDS runtime (`--generate-interfaces`)
- Extend any backend with [subprocess plugins](docs/plugins.md), including the zzdds topic generator
- Extensible backend interface so new mappings can be added cleanly
- Hand-written recursive descent parser (no parser generator, no combinator library)
- Ship companion runtime packages (`zidl-cdr`, `zidl-bindings`, `zidl-xtypes`)

## Build

Requires Zig 0.17.1.

```sh
zig build                         # build the zidl binary (output: zig-out/bin/zidl)
zig build -Doptimize=ReleaseFast  # optimised release build
```

## Generate a keyed type

Save this as `sensor.idl` in the checkout.

```idl
module demo {
    struct Reading {
        @key long id;
        double value;
    };
};
```

```sh
mkdir -p generated
zig-out/bin/zidl -b zig -o generated sensor.idl
zig-out/bin/zidl -b java --split-files --type-prefix Demo -o generated sensor.idl
```

The first command generates `sensor.zig` with `demo.Reading`. The second
generates `DemoReading.java` and `SensorCdrUtils.java`. Compile both Java
files with the [Java runtime JAR](packages/zidl-cdr-java/README.md) on
the classpath. See the [backend table](docs/overview.md#what-zidl-generates)
for the other languages and their runtimes.

## Common CLI options

Run `zig-out/bin/zidl --help` for the full list, including language-specific
options and plugin configuration.

| Option | Purpose |
|---|---|
| `<file> [<file>...]` | Input IDL file(s) |
| `-o <dir>` | Output directory |
| `-b <backend>` | Target language (`c`, `cpp`, `java`, `python`, `rust`, `zig`) |
| `-I <dir>` | Preprocessor include path (repeatable) |
| `-D <MACRO>[=value]` | Define preprocessor macro (repeatable) |
| `-E` | Preprocess only; emit expanded IDL |
| `--default-extensibility <final\|appendable\|mutable>` | Default extensibility (spec default: `final`) |
| `--no-typesupport` | Suppress CDR serialization output |
| `--experimental-typesupport-library` | Emit experimental Zig wire-library descriptors ([contract and build recipe](packages/zidl-typesupport/README.md)) |
| `--no-typeobject-support` | Suppress TypeObject/TypeIdentifier output (all backends) |
| `--generate-views` | Generate view and builder types for C, C++ or Zig |
| `--generate-interfaces` | Emit binding layer for IDL `interface` declarations |
| `--plugin <name>` | Run `zidl-gen-<name>` to generate companion files ([plugin options](docs/plugins.md)) |
| `--split-files` | Split output by backend conventions (for example, Java types or Zig modules) |
| `--single-file` | Default layout per input (C and C++ still separate headers and codecs) |
| `--type-prefix <pfx>` | Prefix prepended to all generated type names (all backends) |
| `--profile <full\|xrce>` | `full` (default) or `xrce` (XCDR1+@final+bounded only) |
| `--c-header-guard-prefix <pfx>` | Include guard prefix (C, C++ backends) |
| `--c-export-macro <macro>` | DLL export macro for function declarations (C, C++ backends) and C's TypeObject arrays |
| `--c-pragma-once` | `#pragma once` instead of `#ifndef` guards (C, C++ backends) |
| `--c-extern-c` | Wrap header in `extern "C" {}` (C backend) |
| `--cpp-namespace <ns>` | Wrap all output in an outer namespace (C++ backend) |
| `--java-package <pkg>` | Java package prefix (Java backend) |
| `--java-jni-library <name>` | `System.loadLibrary()` name for JNI bridge (Java backend) |
| `--zig-generate-c-api` | Emit Zig-backend C ABI exports for generated interface operations |
| `--zig-pl-cdr` | Generate PL_CDR functions for `@mutable` types (Zig backend) |
| `--zig-generate-toml-config` | Emit `applyToml(alloc, table: anytype) !void` per struct (Zig backend) |
| `--version` / `--help` | Standard |

## Documentation

Full documentation, specification references, and a complete document index are in
[`docs/overview.md`](docs/overview.md).

Quick links:
- [Zig backend](docs/backend_zig.md) · [C backend](docs/backend_c.md) · [C++ backend](docs/backend_cpp.md) · [Java backend](docs/backend_java.md)
- [Testing guide](docs/testing.md) · [Feature inventory](docs/features.md)
- [Architecture](docs/architecture.md) · [DDS ecosystem](docs/ecosystem.md)
