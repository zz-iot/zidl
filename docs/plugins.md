# Subprocess Plugins

`zidl` supports `protoc`-style subprocess plugins so middleware layers (such as
`zzdds` topic wrappers, ROS 2 `rmw` adapters, or custom RPC generators) can
emit companion files without baking middleware-specific code into `zidl` core.

## CLI Usage

```sh
zidl -b <lang> -o <dir> --plugin <name> [options] <file.idl>
```

| Flag | Description |
|---|---|
| `--plugin <name>` | Run plugin executable `zidl-gen-<name>` (repeatable). |
| `--plugin-path <name>=<exe>` | Explicit executable path for `<name>` (repeatable). |
| `--plugin-opt <name>:<k>[=<v>]` | Pass a key/value option to `<name>` (`=<v>` defaults to `"true"`, repeatable). |
| `--plugin-only` | Skip core backend output; run plugins only. |
| `--dump-plugin-request` | Print the JSON `PluginRequest` for the first input file to stdout and exit without spawning plugins. |

### Executable Discovery Order
1. Explicit `--plugin-path <name>=<exe>`
2. Sibling directory of the `zidl` executable (`<zidl-dir>/zidl-gen-<name>[.exe]`)
3. System `PATH` (`zidl-gen-<name>[.exe]`)

## Wire Protocol (`protocol_version: 1`)

`zidl` writes a UTF-8 JSON `PluginRequest` to the plugin's **stdin** and reads a
UTF-8 JSON `PluginResponse` from **stdout**. Any plugin output on **stderr** is
forwarded to `zidl`'s stderr.

### `PluginRequest` (stdin)
- `protocol_version`: `1`
- `zidl_version`: `zidl` version string
- `language`: target backend id (`"c"`, `"cpp"`, `"java"`, `"python"`, `"rust"`, `"zig"`)
- `input_stem`, `input_path`: source IDL stem and path
- `options`: core codegen options (`profile`, `default_extensibility`, `split_files`, `type_prefix`, `cpp_namespace`, `java_package`, etc.)
- `plugin_options`: JSON object `{ "<key>": "<value>" }` from `--plugin-opt`
- `core_files`: sorted relative paths of files emitted by the core backend (empty when `--plugin-only`)
- `spec`: resolved IDL IR containing:
  - `imports`, `import_files`, `import_stems`
  - `items`: top-level modules, declarations, and constants in source order
  - `type_table`: flat `qualified_name -> TypeDecl` lookup map (including imported types)

Every struct carries `has_key`, `has_field_mask` and `has_type_metadata`.

`has_field_mask` tells plugins when they can request individual fields with
the backend's 64-bit selective decoder. It requires type support and a final
or appendable, non-nested struct with no base and 1–64 members. It is false
inside interfaces and for Python fields that shadow selection helpers.
When false or missing, use full decoding. Some backends still emit helpers
that fall back to full decoding for layouts that cannot use a mask.

`has_type_metadata`
says whether the core backend emits the struct's XTypes TypeInformation and
TypeObjects constants, which a wrapper registers with the type's support. It
is false:
- with `--no-typeobject-support` or `--profile xrce`
- outside Zig, with `--no-typesupport`
- for a struct declared inside an interface
- for a type XTypes 1.3 cannot describe

A derived struct can be false while its base is true. Some backends then hide
the inherited constants, so check the field instead of looking the constants
up by name. For an imported type, the field describes the imported file's
output with the same options. The same rule applies to `has_field_mask`.
With `--plugin-only` both flags describe a core backend run with the same
options. Treat either missing flag from older zidl releases as false.

Every struct member, union case, and typedef carries both `type` (as written)
and `resolved_type` (with dimensionless typedef chains expanded). Integer
constants/labels use decimal strings so 64-bit and 128-bit values never lose
precision in JSON parsers.

### `PluginResponse` (stdout)
```json
{
  "protocol_version": 1,
  "error": null,
  "diagnostics": [
    { "severity": "warning", "message": "optional note" }
  ],
  "files": [
    { "path": "sample_companion.h", "content": "// generated\n" }
  ]
}
```

### Safety Rules
- Plugins do not write to disk directly; `zidl` writes every file under `-o <dir>`.
- File paths must be strictly relative with forward slashes (no leading `/`, no `..`, no drive letters, no backslashes, no duplicate paths).
- A plugin cannot overwrite a core generated file or a file emitted by an earlier plugin.
- A non-zero exit code or non-null `error` fails the `zidl` invocation.

## zzdds migration

Install the zzdds SDK and invoke its compiler with the plugin enabled.
For example, `zidl -b cpp --plugin zzdds -o generated sensor.idl` emits
the normal C++ codec and a pair of wrapper files. If you use a separate
compiler, add `--plugin-path zzdds=/path/to/zidl-gen-zzdds`.

| Backend | Consuming a topic defined in `sensor.idl` |
|---|---|
| C / C++ | Include `sensor_zzdds.h` or `sensor_zzdds.hpp` and compile the corresponding `_zzdds.c` or `_zzdds.cpp` alongside the codec. |
| Zig | Use `sensor_zzdds.zig` as the topic module root. It re-exports the core types. |
| Java | Compile the generated TypeSupport, DataWriter and DataReader files alongside the topic classes. |
| Python | Import data types from `sensor` and wrappers from `sensor_zzdds`. |
| Rust | Declare both `sensor` and `sensor_zzdds` modules and import wrappers from the latter. |

The plugin owns middleware field lookup. Core codecs still provide key
hashing and serialization. All six backends also emit selective decoding
for final and appendable topics. Decoding a projection can skip fields and
does not validate the whole sample.

### Python field selection

Use a single mask to read several members of a full serialized sample.
For a topic with a `width` member, the following reads its keys and width.

```python
index = CameraFrame.field_index("width")
if index < 0:
    frame = CameraFrame.from_cdr(payload)
else:
    reader = zidl_cdr.CdrReader.from_bytes(payload)
    mask = CameraFrame.KEY_FIELD_MASK | (1 << index)
    frame = CameraFrame.deserialize_selected(reader, mask)
```

Indices start at zero in declaration order and use the original IDL names.
Unknown names return `-1`. Keyless topics have a zero key mask. The reader
advances over one complete value even for a zero mask. Skipped fields retain
their dataclass defaults. Selecting a nested member reads that whole member.

Inherited, empty and wider-than-64-member topics use full decoding for
`deserialize_selected` and return `-1` for all indices. Mutable and nested
types do not generate selection helpers. If a field would shadow a selection
helper, the generator preserves the field and omits the helpers.

On eligible topics, `compute_key_hash_from_cdr` and `project_key_from_cdr`
can skip non-key values. Use `process_sample_from_cdr` for checked processing
and `deserialize_key` for an actual key-only wire payload.

### Rust field selection

For final and appendable topics, `field_index` returns an `Option<u32>`.
The index is the zero-based declaration position of the original IDL name.
Combine field bits in a `u64` mask to read several members in one pass.

```rust
let mut reader = zidl_cdr::CdrReader::from_bytes(payload)?;
let frame = match CameraFrame::field_index("width") {
    Some(index) => {
        let mask = CameraFrame::KEY_FIELD_MASK | (1u64 << index);
        CameraFrame::deserialize_selected(&mut reader, mask)?
    }
    None => CameraFrame::deserialize(&mut reader)?,
};
```

Unknown names return `None`. Inherited, empty and wider-than-64-member
topics return `None` for every name and use full decoding for every mask.
Keyless topics have a zero key mask. On the selective path, unselected
members retain their defaults and the reader advances over one complete
sample. Skipping an imported type may invoke its full decoder for
compatibility with previously generated modules.

Full-sample key hashing and projection can skip non-key fields. Use
`process_sample_from_cdr` for checked processing. A key-only wire payload
has a different layout and still requires `deserialize_key`.
