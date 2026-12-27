from pathlib import Path
import subprocess,tempfile,sys
exe=Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix='zidl-diagnostics-') as root:
 root=Path(root);source=root/'shapes.idl';source.write_text('module M { struct S { long double value; }; };\n')
 for lang in ['java']:
  for split in [False,True]:
   out=root/(lang+str(split));out.mkdir();args=[str(exe),'-b',lang,'-o',str(out),str(source)]
   if split:args.insert(1,'--split-files')
   result=subprocess.run(args,capture_output=True,text=True)
   assert result.returncode==0 and list(out.iterdir()),(args,result.stderr)
   out_decl=Path(tempfile.mkdtemp(dir=root))
   result=subprocess.run([str(exe),'--no-typesupport','-b',lang,'-o',str(out_decl),str(source)]+(['--split-files'] if split else []),capture_output=True,text=True)
   assert result.returncode==0 and list(out_decl.iterdir()),(args,result.stderr)
  # The JNI bridge passes a long double inside a struct, not on its own.
  for idl,refused in [(source.read_text(),False),('module M { interface Calc { void f(in long double x); }; };',True)]:
   bare=root/'bare.idl';bare.write_text(idl)
   for split in [False,True]:
    for decl in [False,True]:
     out=Path(tempfile.mkdtemp(dir=root))
     args=[str(exe),'--generate-interfaces','-b',lang,'-o',str(out),str(bare)]
     if split:args.insert(1,'--split-files')
     if decl:args.insert(1,'--no-typesupport')
     result=subprocess.run(args,capture_output=True,text=True)
     if refused:
      assert result.returncode and 'Java: M::Calc::f.x: the C ABI does not pass a long double on its own yet' in result.stderr,(args,result.stderr)
      assert not list(out.iterdir()),(args,list(out.iterdir()))
     else:
      assert result.returncode==0 and list(out.iterdir()),(args,result.stderr)
 for idl in [
  'module M { typedef sequence<long double> Wide; struct S { @optional Wide values[2]; }; };',
  'module M { typedef sequence<long double> WideValues; interface Calc { readonly attribute WideValues samples; }; };',
  'module M { @callback interface Notice { void update(in long double x); }; };',
 ]:
  source.write_text(idl)
  for flag in ['--no-typesupport','--split-files']:
   out=Path(tempfile.mkdtemp(dir=root))
   result=subprocess.run([str(exe),'-b','zig','--generate-interfaces','--zig-generate-c-api',flag,'-o',str(out),str(source)],capture_output=True,text=True)
   assert result.returncode and 'UnsupportedLongDoubleCdrValue' in result.stderr,result.stderr
   assert not list(out.iterdir())
 # A struct holding binary128 crosses in its mirror (test/integration/c_abi_mirrors).
 source.write_text('module M { struct Payload { long double value; }; interface Calc { void update(inout Payload input); }; };')
 for flag in ['--no-typesupport','--split-files']:
  out=Path(tempfile.mkdtemp(dir=root))
  result=subprocess.run([str(exe),'-b','zig','--generate-interfaces','--zig-generate-c-api',flag,'-o',str(out),str(source)],capture_output=True,text=True)
  assert result.returncode==0,result.stderr
 for key in ['string<4>','wstring','wstring<4>']:
  source.write_text(f'module M {{ typedef {key} Key; struct S {{ map<Key,long> values; }}; }};\n')
  for split in [False,True]:
   for decl in [False,True]:
    out=root/(key.replace('<','').replace('>','')+str(split)+str(decl));out.mkdir()
    args=[str(exe),'-b','zig','-o',str(out),str(source)]
    if split:args.insert(1,'--split-files')
    if decl:args.insert(1,'--no-typesupport')
    result=subprocess.run(args,capture_output=True,text=True)
    assert result.returncode and 'UnsupportedZigMapKey' in result.stderr,(args,result.stderr)
    assert not list(out.iterdir())
print('28 CLI diagnostics/declaration cases passed, including split output with no partial files')


def check_member_collision(root, member, fields, split):
    source = root / "names.idl"
    source.write_text(
        "module Earlier { struct Good { long x; }; };\n"
        f"module clash {{ struct Bad {{ long {member}; {fields} }}; }};\n"
    )
    out = Path(tempfile.mkdtemp(dir=root))
    args = [str(exe), "-b", "zig", "-o", str(out)]
    if split:
        args.append("--split-files")
    # A generation failure should stop before even resolving a plugin.
    args.extend(["--plugin", "missing", "--plugin-path", f"missing={root / 'absent'}", str(source)])
    result = subprocess.run(args, capture_output=True, text=True)
    assert result.returncode and str(source) in result.stderr, result.stderr
    assert f"Zig: clash::Bad.{member} conflicts with generated" in result.stderr, result.stderr
    assert "Rename the IDL member" in result.stderr, result.stderr
    assert not list(out.iterdir()), list(out.iterdir())


with tempfile.TemporaryDirectory(prefix="zidl-names-") as directory:
    for split in (False, True):
        for member in ("KEY_FIELD_MASK", "fieldIndex", "deserializeSelected", "serialize", "has_key"):
            check_member_collision(Path(directory), member, "long b;", split)
        # A full-read fallback still declares the selection helpers.
        check_member_collision(Path(directory), "fieldIndex", "".join(f"long f{i};" for i in range(64)), split)

with tempfile.TemporaryDirectory(prefix="zidl-split-") as directory:
    root = Path(directory)
    source = root / "sample.idl"
    source.write_text("module First { struct S { long id; }; }; module sample { struct Reading { long id; }; };")
    existing = root / "sample.zig"
    existing.write_text("keep")
    result = subprocess.run([str(exe), "-b", "zig", "--split-files", "-o", directory, str(source)],
                            capture_output=True, text=True)
    assert result.returncode and "split root 'sample.zig'" in result.stderr, result.stderr
    assert "--single-file" in result.stderr, result.stderr
    assert existing.read_text() == "keep" and not (root / "First.zig").exists()

with tempfile.TemporaryDirectory(prefix="zidl-bitset-abi-") as directory:
    root = Path(directory)
    source = root / "layout.idl"
    values = ("module First { struct Good { long id; }; }; "
              "bitset Pair { bitfield<4> a; bitfield<4> b; }; struct S { Pair flags; octet tail; }; ")
    for annotation, flags in (("", ["--generate-interfaces", "--zig-generate-c-api"]), ("@callback", [])):
        source.write_text(values + annotation + " interface Sink { void put(in S item); };")
        for mode in ("--single-file", "--split-files"):
            out = Path(tempfile.mkdtemp(dir=root))
            result = subprocess.run([str(exe), "-b", "zig", mode, "--no-typesupport", *flags,
                                     "-o", str(out), str(source)], capture_output=True, text=True)
            assert result.returncode and "'Sink' exposes a bitset through the C ABI" in result.stderr, result.stderr
            assert not list(out.iterdir()), list(out.iterdir())


with tempfile.TemporaryDirectory(prefix="zidl-java-names-") as directory:
    root = Path(directory)
    source = root / "reading.idl"
    java = [str(exe), "-b", "java", "-o", directory]

    for member, extra, flags in (
        ("KEY_FIELD_MASK", "long b;", []),
        ("KEY_FIELD_MASK", "".join(f"long f{i};" for i in range(64)), []),
        ("KEY_HASH_FORCE_MD5", "@key long id;", []),
        ("HAS_KEY", "", []),
        ("serialVersionUID", "", ["--no-typesupport"]),
    ):
        source.write_text("struct Earlier { long x; }; "
                          f"module clash {{ struct Bad {{ long {member}; {extra} }}; }};")
        for mode in ("--single-file", "--split-files"):
            result = subprocess.run([*java, mode, *flags, "--plugin", "missing",
                                     "--plugin-path", f"missing={root / 'absent'}", str(source)],
                                    capture_output=True, text=True)
            assert result.returncode and str(source) in result.stderr, result.stderr
            assert f"Java: clash::Bad.{member} conflicts with generated" in result.stderr, result.stderr
            assert "Rename the IDL member" in result.stderr, result.stderr
            assert list(root.iterdir()) == [source], list(root.iterdir())

    for member, declaration in (
        ("serialVersionUID", "union U switch(long) { case 0: long serialVersionUID; };"),
        ("discriminator", "union U switch(long) { case 0: long discriminator; };"),
        ("value", "enum E { value, other };"),
    ):
        source.write_text("struct Earlier { long x; }; " + declaration)
        for mode in ("--single-file", "--split-files"):
            for flags in ([], ["--no-typesupport"]):
                result = subprocess.run([*java, mode, *flags, str(source)], capture_output=True, text=True)
                assert result.returncode and f".{member} conflicts with generated" in result.stderr, result.stderr
                assert list(root.iterdir()) == [source], list(root.iterdir())

    source.write_text("struct Reading { long id; };")
    result = subprocess.run([*java, str(source)], capture_output=True, text=True)
    assert result.returncode and "enclosing type 'Reading'" in result.stderr, result.stderr
    assert "--split-files" in result.stderr and list(root.iterdir()) == [source]
    subprocess.run([*java, "--split-files", str(source)], check=True)
    assert "public class Reading " in (root / "Reading.java").read_text()
