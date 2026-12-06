"""Exercise recursive IDL imports through the zidl CLI."""

import subprocess
import sys
import tempfile
from pathlib import Path


def main(zidl, cdr_include, cc="", cxx="", *coverage_command):
    zidl = str(Path(zidl).resolve())
    cdr_include = str(Path(cdr_include).resolve())
    if coverage_command:
        *options, report_dir = coverage_command
        coverage_command = (*options, str(Path(report_dir).resolve()))
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)

        def write(name, source):
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(source, encoding="utf-8")
            return name

        def generate(name, backend="cpp", out="gen", flags=()):
            return subprocess.run(
                [*coverage_command, zidl, "-b", backend, "-I", "shared", "-o", out, *flags, name],
                cwd=root, capture_output=True, text=True,
            )

        def succeeds(result):
            assert result.returncode == 0, result.stderr

        def fails(result, message):
            assert result.returncode != 0, result.stdout
            assert message in result.stderr, result.stderr
            assert not list((root / "fail").glob("*"))

        leaf = write("shared/foundation.idl", """
            module Types { module Nested { struct Leaf { long value; }; }; };
        """)
        left = write("branch/left.idl", """
            import "foundation.idl";
            module Types { module Nested { struct Left { Leaf entry; }; }; };
        """)
        right = write("branch/right.idl", """
            import "../shared/./foundation.idl";
            module Types { module Nested { struct Right { Leaf entry; }; }; };
        """)
        top = write("root.idl", """
            import "branch/left.idl";
            import "branch/right.idl";
            module Types { module Nested {
                struct Root { Left lhs; Right rhs; Leaf entry; };
            }; };
        """)

        for backend, extension, compiler, standard in (
            ("c", "h", cc, "c11"),
            ("cpp", "hpp", cxx, "c++20"),
        ):
            for name in (leaf, left, right, top):
                succeeds(generate(name, backend, backend))
            header = root / backend / f"root.{extension}"
            contents = header.read_text(encoding="utf-8")
            assert contents.count(f'#include "foundation.{extension}"') == 1
            assert f'#include "left.{extension}"' in contents
            assert f'#include "right.{extension}"' in contents
            if compiler:
                language = "c" if backend == "c" else "c++"
                type_name = "Types_Nested_Root" if backend == "c" else "Types::Nested::Root"
                subprocess.run(
                    [compiler, "-x", language, f"-std={standard}", "-fsyntax-only",
                     "-I", backend, "-I", cdr_include, "-"],
                    cwd=root, input=f'#include "root.{extension}"\n'
                    f"int read_value({type_name} *v) {{ return v->lhs.entry.value; }}\n",
                    text=True, check=True,
                )

        # Exercise the native includes emitted for concrete C++ and Python bindings.
        api = write("api.idl", """
            import "branch/left.idl";
            module Api { interface Service { long result(); }; };
        """)
        succeeds(generate(api, "cpp", "impl", ("--generate-interfaces", "--cpp-generate-impl")))
        succeeds(generate(api, "python", "python", ("--generate-interfaces",)))
        assert '#include "foundation_impl.hpp"' in (root / "impl" / "api_impl.hpp").read_text()
        assert any(
            '#include "foundation.h"' in native.read_text()
            for native in (root / "python").glob("*.c")
        )

        write(right, """
            #if !ENABLE_RIGHT || RIGHT_MEMBER != 3
            #error missing command-line definitions
            #endif
            import "../shared/foundation.idl";
            module Types { module Nested {
                struct Right { Leaf entry; long values[RIGHT_MEMBER]; };
            }; };
        """)
        succeeds(generate(top, flags=("-DENABLE_RIGHT", "-DRIGHT_MEMBER=3")))
        fails(generate(top, out="fail"), "missing command-line definitions")

        write(right, "module ;")
        fails(generate(top, out="fail"), "right.idl:1:8: error: expected identifier")

        # The right branch must resolve references using its own imports.
        write(right, """
            import "../shared/foundation.idl";
            module Types { module Nested { struct Right { Left lhs; }; }; };
        """)
        fails(generate(top, out="fail"), "'Left' is not declared")

        write(right, 'import "missing.idl";')
        fails(generate(top, out="fail"), "right.idl': imported file 'missing.idl' not found")

        write(right, 'import ".././root.idl";')
        cycle = generate(top, out="fail")
        fails(cycle, "import cycle:")
        chain = next(line for line in cycle.stderr.splitlines() if "import cycle:" in line)
        assert [Path(path).name for path in chain.removeprefix("error: import cycle: ").split(" -> ")] == [
            "root.idl", "right.idl", "root.idl",
        ], cycle.stderr

        self_import = write("self.idl", 'import "./self.idl";')
        fails(generate(self_import, out="fail"), "import cycle: self.idl -> ")


        write("shared/tags.idl", """
            module Base { typedef long Scalar; typedef float Fraction; };
        """)
        write("branch/tag_aliases.idl", """
            import "tags.idl";
            module Aliases { typedef Base::Scalar Tag; typedef Base::Fraction BadTag; };
        """)
        valid_union = write("valid_union.idl", """
            import "branch/tag_aliases.idl";
            module Consumer {
                union Choice switch(Aliases::Tag) { case 1: long value; };
            };
        """)
        succeeds(generate(valid_union))
        invalid_union = write("invalid_union.idl", """
            import "branch/tag_aliases.idl";
            module Consumer {
                union Choice switch(Aliases::BadTag) { case 1: long value; };
            };
        """)
        fails(generate(invalid_union, out="fail"), "union discriminant 'BadTag' must be")


        write("shared/colours.idl", """
            module Palette { enum Colour { red, blue }; };
            module Other { enum Colour { red, blue }; };
        """)
        write("branch/colour_aliases.idl", """
            import "colours.idl";
            module Aliases { typedef Palette::Colour Tag; };
        """)
        enum_union = write("enum_union.idl", """
            import "branch/colour_aliases.idl";
            module Consumer {
                union Choice switch(Aliases::Tag) { case Palette::red: long value; };
            };
        """)
        succeeds(generate(enum_union))
        write(enum_union, """
            import "branch/colour_aliases.idl";
            module Consumer {
                union Choice switch(Aliases::Tag) { case Other::red: long value; };
            };
        """)
        fails(generate(enum_union, out="fail"), "must belong to the discriminant enum")


        write(enum_union, """
            import "branch/colour_aliases.idl";
            module Consumer {
                union Choice switch(Aliases::Tag) {
                    case Palette::red: long first;
                    case Palette::blue: long second;
                    default: long fallback;
                };
            };
        """)
        fails(generate(enum_union, out="fail"), "union default label is unreachable")

        empty_union = write("empty_union.idl", "union Empty switch(long) {};")
        fails(generate(empty_union, out="fail"), "union definition requires at least one case")

        oversized = write("oversized.idl", """
            union Choice switch(octet) { case 18446744073709551616: long value; };
        """)
        fails(generate(oversized, out="fail"), "invalid or oversized integer literal")
        write(oversized, """
            union Choice switch(octet) { case 0x8000000000000000: long value; };
        """)
        fails(generate(oversized, out="fail"), "exceeds the supported signed 64-bit range")


        signed_minimum = write("signed_minimum.idl", """
            const long long Min = -9223372036854775808;
            union Extreme switch(long long) { case Min: long value; };
        """)
        for backend, extension, compiler, standard in (
            ("c", "c", cc, "c11"),
            ("cpp", "cpp", cxx, "c++20"),
        ):
            out = f"minimum_{backend}"
            succeeds(generate(signed_minimum, backend, out))
            source = root / out / f"signed_minimum_cdr.{extension}"
            assert "case (-9223372036854775807LL - 1):" in source.read_text()
            header_extension = "h" if backend == "c" else "hpp"
            header = root / out / f"signed_minimum.{header_extension}"
            assert "(-9223372036854775807LL - 1)" in header.read_text()
            if compiler:
                subprocess.run(
                    [compiler, f"-std={standard}", "-Werror", "-pedantic-errors",
                     "-fsyntax-only", "-I", cdr_include, source],
                    cwd=root, check=True,
                )


        constants = write("shared/values.idl", """
            module Values {
                enum Colour { red, blue };
                typedef Colour Shade;
                typedef long Number;
                const Shade Favourite = red;
            };
        """)
        for backend in ("c", "java", "python", "rust", "zig"):
            succeeds(generate(constants, backend, f"const_{backend}", ("--no-typesupport",)))
        succeeds(generate(constants, "zig", "const_zig_idiomatic",
                          ("--no-typesupport", "--zig-idiomatic-enums")))
        reopened = write("reopened.idl", """
            import "values.idl";
            module Values { const Colour Backup = blue; };
        """)
        succeeds(generate(reopened, "python", "const_python", ("--no-typesupport",)))
        subprocess.run(
            [sys.executable, "-B", "-c",
             "import reopened, values; from typing import get_type_hints; "
             "assert reopened.Values.Backup is values.Values.Colour.blue; "
             "assert get_type_hints(reopened.Values)['Backup'].__args__ == (values.Values.Colour,)"],
            cwd=root / "const_python", check=True,
        )

        overflow = write("overflow.idl", "const double Huge = 1e308 * 1e308;")
        fails(generate(overflow, out="fail"), "cannot evaluate const initializer (Overflow)")

        aliases = write("branch/value_aliases.idl", """
            import "values.idl";
            module Aliases {
                typedef Values::Number Count;
                typedef Values::Shade Tag;
            };
        """)
        consumer = write("constants.idl", """
            import "branch/value_aliases.idl";
            module Consumer {
                const Aliases::Count Limit = 42;
                const Aliases::Tag Chosen = Values::Favourite;
                union Selection switch(Aliases::Tag) { case Chosen: long pick; };
            };
        """)
        for name in (constants, aliases, consumer):
            succeeds(generate(name, out="const_cpp"))
        assert "Chosen" in (root / "const_cpp" / "constants.hpp").read_text()
        if cxx:
            subprocess.run(
                [cxx, "-std=c++20", "-fsyntax-only", "-I", cdr_include,
                 root / "const_cpp" / "constants_cdr.cpp"],
                cwd=root, check=True,
            )

        write(consumer, """
            import "branch/value_aliases.idl";
            module Consumer { const Aliases::Count Limit = "hello"; };
        """)
        fails(generate(consumer, out="fail"), "const initializer value is not compatible")


        write(consumer, """
            import "branch/value_aliases.idl";
            module Consumer {
                enum Colour { red, blue };
                const Aliases::Tag Chosen = blue;
            };
        """)
        fails(generate(consumer, out="fail"), "const initializer value is not compatible")


if __name__ == "__main__":
    main(*sys.argv[1:])
