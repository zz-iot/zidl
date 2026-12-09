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
        fails(generate(oversized, out="fail"), "out of range for discriminant type 'octet'")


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
                typedef octet Byte;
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
                typedef Values::Byte LimitType;
                typedef Values::Shade Tag;
            };
        """)
        consumer = write("constants.idl", """
            import "branch/value_aliases.idl";
            module Consumer {
                const Aliases::Count Limit = 42;
                const Aliases::LimitType Last = 255;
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


        write(consumer, """
            import "branch/value_aliases.idl";
            module Consumer { const Aliases::LimitType TooLarge = 255 + 1; };
        """)
        fails(generate(consumer, out="fail"), "const initializer 256 is out of range for declared type 'octet'")


        write(consumer, """
            import "branch/value_aliases.idl";
            module Consumer { const Aliases::LimitType Wrapped = 2 << 63; };
        """)
        fails(generate(consumer, out="fail"), "cannot evaluate const initializer (Overflow)")


        unsigned = write("wide_values.idl", """
            module Wide {
                typedef unsigned long long Counter;
                const Counter Maximum = 18446744073709551615;
                const Counter HexMaximum = 0xffffffffffffffff;
                const Counter OctalMaximum = 01777777777777777777777;
                const Counter HighBit = 1 << 63;
                const uint64 Complement = ~0;
                const Counter Previous = Maximum - 1;
                const Counter MostSignificant = Maximum >> 63;
                const Counter Remainder = Maximum % 2;
                const Counter Flipped = Maximum ^ 1;
                const Counter Product = HighBit * 1;
                const double Rounded = Maximum;
                const float RoundedSingle = Maximum;
                struct Defaults {
                    @default(-9223372036854775808) long long minimum;
                    @default(Maximum) Counter upper;
                };
                union Choice switch(Counter) {
                    case ~0: long highest;
                    case HighBit: long high;
                    default: long fallback;
                };
            };
        """)
        for backend in ("c", "cpp", "java", "python", "rust", "zig"):
            succeeds(generate(unsigned, backend, f"wide_{backend}"))
        assert "18446744073709551615ULL" in (root / "wide_c" / "wide_values.h").read_text()
        assert "18446744073709551615ULL" in (root / "wide_cpp" / "wide_values_cdr.cpp").read_text()
        java = (root / "wide_java" / "Wide_values.java").read_text()
        assert "0xFFFFFFFFFFFFFFFFL" in java
        assert "18446744073709552000.0;" in java
        assert "18446744073709552000.0f;" in java
        assert "-9223372036854775808L" in java
        assert "this.upper = 0xFFFFFFFFFFFFFFFFL;" in java
        python = (root / "wide_python" / "wide_values.py").read_text()
        assert "Remainder: Final[Wide.Counter] = 1" in python
        assert "Flipped: Final[Wide.Counter] = 18446744073709551614" in python
        assert "Product: Final[Wide.Counter] = 9223372036854775808" in python
        for backend, extension, compiler, standard in (
            ("c", "c", cc, "c11"),
            ("cpp", "cpp", cxx, "c++20"),
        ):
            if compiler:
                subprocess.run(
                    [compiler, f"-std={standard}", "-Werror", "-pedantic-errors",
                     "-fsyntax-only", "-I", cdr_include,
                     root / f"wide_{backend}" / f"wide_values_cdr.{extension}"],
                    cwd=root, check=True,
                )

        write(unsigned, """
            const unsigned long long Maximum = 0xffffffffffffffff;
            const unsigned long long Overflow = Maximum + 1;
        """)
        fails(generate(unsigned, out="fail"), "cannot evaluate const initializer (Overflow)")
        write(unsigned, "const uint64 Overflow = 0xffffffffffffffff * 0xffffffffffffffff;")
        fails(generate(unsigned, out="fail"), "cannot evaluate const initializer (Overflow)")
        write(unsigned, "const long long TooLarge = 0x8000000000000000;")
        fails(generate(unsigned, out="fail"), "out of range for declared type 'long_long'")


        write("shared/text_types.idl", """
            module TextTypes {
                const long Bound = 2;
                typedef string<Bound> ShortText;
                typedef wstring<Bound> ShortWideText;
                const string Source = "é" "x";
            };
        """)
        write("branch/text_aliases.idl", """
            import "text_types.idl";
            module TextAliases {
                typedef TextTypes::ShortText Label;
                typedef TextTypes::ShortWideText WideLabel;
            };
        """)
        bounded = write("bounded.idl", r"""
            import "branch/text_aliases.idl";
            module Consumer {
                const long Bound = 1;
                const TextAliases::Label Exact = TextTypes::Source;
                const TextAliases::WideLabel WideExact = L"\u03A9" L"x";
            };
        """)
        succeeds(generate(bounded))
        write(bounded, """
            import "branch/text_aliases.idl";
            module Consumer { const TextAliases::Label TooLong = "éxy"; };
        """)
        fails(generate(bounded, out="fail"), "3 characters and exceeds the string bound of 2")

        write(bounded, r'const wstring<4> Bad = L"ab" L"\u0000cd";')
        fails(generate(bounded, out="fail"), "string literal must not contain a NUL character")

        for literal, diagnostic in (
            (r'"\q"', "unknown literal escape"),
            (r'"\x"', "needs 1 or 2 hexadecimal digits"),
            (r'"\401"', "octal escape exceeds"),
        ):
            write(bounded, f"const string<1> Bad = {literal};")
            fails(generate(bounded, out="fail"), diagnostic)


        write("shared/float_types.idl", """
            module FloatTypes { typedef float Scale; };
        """)
        write("branch/float_aliases.idl", """
            import "float_types.idl";
            module FloatAliases {
                typedef FloatTypes::Scale Factor;
                const Factor Tie = 16777217.0;
                const Factor IntegerTie = 16777217;
                typedef double DoubleFactor;
                const DoubleFactor DoubleTie = 9007199254740993;
            };
        """)
        floats = write("float_constants.idl", """
            import "branch/float_aliases.idl";
            module Consumer {
                const FloatAliases::Factor Approximation = 0.1;
                const double FromFloat = FloatAliases::Tie;
                const double FromIntegerFloat = FloatAliases::IntegerTie + 1.0;
                const double FromDouble = FloatAliases::DoubleTie - 9007199254740992;
                const double Large = 1e39;
            };
        """)
        succeeds(generate(floats))
        header = (root / "gen" / "float_constants.hpp").read_text()
        assert "FromFloat{16777216.0}" in header
        assert "FromIntegerFloat{16777217.0}" in header
        assert "FromDouble{0.0}" in header
        write(floats, """
            import "branch/float_aliases.idl";
            module Consumer {
                const double Large = 1e39;
                const FloatAliases::Factor TooLarge = Large;
            };
        """)
        fails(generate(floats, out="fail"), "out of range for declared type 'float'")


        write("shared/extended.idl", """
            module Extended {
                typedef long double Precision;
                const Precision Precise = 1.0 + 8.67361737988403547205962240695953369140625e-19;
            };
        """)
        write("branch/extended_import.idl", 'import "extended.idl";')
        extended = write("extended_use.idl", """
            import "branch/extended_import.idl";
            module Consumer {
                const Extended::Precision Delta = Extended::Precise - 1.0;
                const double Narrowed = Delta;
                struct Defaults {
                    @default(Delta) double value;
                    @default(Delta) Extended::Precision namedWide;
                    @default(value=8.67361737988403547205962240695953369140625e-19)
                        Extended::Precision inlineWide;
                    @default(-0.0) Extended::Precision signedZero;
                };
            };
        """)
        for backend in ("c", "cpp", "java", "python", "rust", "zig"):
            succeeds(generate(extended, backend, f"extended_{backend}", ("--no-typesupport",)))
        header = (root / "extended_cpp" / "extended_use.hpp").read_text()
        assert "Delta{8.673617379884035" in header and "e-19L};" in header
        assert "Narrowed{0.0000000000000000008673617379884035}" in header
        java = (root / "extended_java" / "Extended_use.java").read_text()
        assert "this.value = 0.0000000000000000008673617379884035;" in java
        for backend, filename, literal, zero in (
            ("cpp", "extended_use.hpp", "8.673617379884035472059622406959534e-19L", "-0e0L"),
            ("zig", "extended_use.zig", "8.673617379884035472059622406959534e-19", "-0e0"),
            ("java", "Extended_use.java", "0.0000000000000000008673617379884035", "-0.0"),
            ("python", "extended_use.py", "0.0000000000000000008673617379884035", "-0.0"),
            ("rust", "extended_use.rs", "0.0000000000000000008673617379884035_f64", "-0.0_f64"),
        ):
            source = (root / f"extended_{backend}" / filename).read_text()
            lines = source.splitlines()
            named_value = "Delta" if backend in ("cpp", "zig") else literal
            assert any("namedWide" in line and named_value in line for line in lines), backend
            assert any("inlineWide" in line and literal in line for line in lines), backend
            assert any("signedZero" in line and zero in line for line in source.splitlines()), backend

        extended_range = write("extended_range.idl", """
            module ExtendedRange {
                const long double Large = -1e400;
                const long double AboveDoubleMax = 1.7976931348623158e308;
            };
        """)
        for backend in ("c", "cpp", "zig"):
            succeeds(generate(extended_range, backend, f"range_{backend}", ("--no-typesupport",)))
        for backend in ("java", "python", "rust"):
            fails(generate(extended_range, backend, "fail", ("--no-typesupport",)), "LongDoubleOutOfRange")

        for compiler, language, standard, directory, header, constant in (
            (cc, "c", "c11", "range_c", "extended_range.h", "ExtendedRange_Large"),
            (cxx, "c++", "c++20", "range_cpp", "extended_range.hpp", "ExtendedRange::Large"),
        ):
            if not compiler:
                continue
            include = f'#include "{header}"\n'
            command = [compiler, "-x", language, f"-std={standard}", "-I", directory]
            narrow = subprocess.run(
                [*command, "-E", "-"], cwd=root, text=True, capture_output=True,
                input="#include <float.h>\n#undef LDBL_MAX_EXP\n#undef LDBL_MANT_DIG\n"
                      "#define LDBL_MAX_EXP 1024\n#define LDBL_MANT_DIG 53\n" + include,
            )
            assert narrow.returncode != 0
            for name in ("Large", "AboveDoubleMax"):
                assert f"constant ExtendedRange::{name} exceeds the target range" in narrow.stderr
            wide = subprocess.run(
                [*command, "-E", "-"], cwd=root, text=True, capture_output=True,
                input="#include <float.h>\n#undef LDBL_MAX_EXP\n#undef LDBL_MANT_DIG\n"
                      "#define LDBL_MAX_EXP 16384\n#define LDBL_MANT_DIG 64\n" + include,
            )
            assert wide.returncode == 0, wide.stderr
            native = subprocess.run(
                [*command, "-Werror", "-pedantic-errors", "-fsyntax-only", "-"],
                cwd=root, text=True, capture_output=True,
                input="#include <float.h>\n#if LDBL_MAX_EXP > 1329\n" + include
                      + f"long double read_large(void) {{ return {constant}; }}\n"
                      "#else\ntypedef long double native_long_double;\n#endif\n",
            )
            assert native.returncode == 0, native.stderr

        cpp_interface = write("wide_interface.idl", """
            interface WideInterface {
                const long double Large = 1e400;
            };
        """)
        cpp_default = write("wide_default.idl", """
            struct WideDefault {
                @default(1e400) long double value;
            };
        """)
        succeeds(generate(cpp_interface, "cpp", "wide_interface_cpp", ("--no-typesupport", "--generate-interfaces")))
        succeeds(generate(cpp_default, "cpp", "wide_default_cpp", ("--no-typesupport",)))
        succeeds(generate(cpp_default, "cpp", "wide_default_split", ("--no-typesupport", "--split-files")))
        assert "#include <float.h>" in (root / "wide_default_split" / "WideDefault.hpp").read_text()
        if cxx:
            for directory, header, diagnostic in (
                ("wide_interface_cpp", "wide_interface.hpp", "constant WideInterface::Large"),
                ("wide_default_cpp", "wide_default.hpp", "default for value"),
                ("wide_default_split", "WideDefault.hpp", "default for value"),
            ):
                command = [cxx, "-x", "c++", "-std=c++20", "-I", directory]
                include = f'#include "{header}"\n'
                narrow = subprocess.run(
                    [*command, "-E", "-"], cwd=root, text=True, capture_output=True,
                    input="#include <float.h>\n#undef LDBL_MAX_EXP\n#define LDBL_MAX_EXP 1024\n" + include,
                )
                assert narrow.returncode != 0
                assert f"long double {diagnostic} exceeds the target range" in narrow.stderr
                wide = subprocess.run(
                    [*command, "-E", "-"], cwd=root, text=True, capture_output=True,
                    input="#include <float.h>\n#undef LDBL_MAX_EXP\n#define LDBL_MAX_EXP 16384\n" + include,
                )
                assert wide.returncode == 0, wide.stderr
                native = subprocess.run(
                    [*command, "-Werror", "-pedantic-errors", "-fsyntax-only", "-"],
                    cwd=root, text=True, capture_output=True,
                    input="#if !defined(__LDBL_MAX_EXP__) || __LDBL_MAX_EXP__ > 1329\n"
                          + include + "#endif\n",
                )
                assert native.returncode == 0, native.stderr

        limits = write("float_limits.idl", """
            module Floats {
                typedef float Scale;
                const Scale Maximum = 3.4028234663852886e38;
                const Scale Small = -1e-80;
                const Scale Approximation = 0.1;
                const Scale LargeInteger = 2147483647;
                const double SignedZero = -0.0;
                struct Defaults {
                    @default(LargeInteger) Scale large;
                    @default(Small) Scale small;
                    @default(SignedZero) double doubleZero;
                };
            };
        """)
        for backend in ("c", "cpp", "java", "python", "rust", "zig"):
            flags = () if backend == "c" else ("--no-typesupport",)
            succeeds(generate(limits, backend, f"limits_{backend}", flags))
        c_defaults = root / "limits_c" / "float_limits_cdr.c"
        c_source = c_defaults.read_text()
        assert "_v->large = 2147483648.0f;" in c_source
        assert "_v->small = -0.0f;" in c_source
        assert "_v->doubleZero = -0.0;" in c_source
        if cc:
            subprocess.run(
                [cc, "-std=c11", "-Werror", "-pedantic-errors", "-fsyntax-only",
                 "-I", cdr_include, c_defaults], cwd=root, check=True,
            )
        java = (root / "limits_java" / "Float_limits.java").read_text()
        assert "this.large = 2147483648.0f;" in java
        assert "this.small = -0.0f;" in java
        for extension, compiler, language, standard, expression in (
            ("h", cc, "c", "c11", "Floats_Maximum"),
            ("hpp", cxx, "c++", "c++20", "Floats::Maximum"),
        ):
            if compiler:
                backend = "c" if language == "c" else "cpp"
                subprocess.run(
                    [compiler, "-x", language, f"-std={standard}", "-pedantic-errors",
                     "-Werror", "-fsyntax-only", "-I", f"limits_{backend}", "-I", cdr_include, "-"],
                    cwd=root, input=f'#include "float_limits.{extension}"\n'
                    f"float read_maximum(void) {{ return {expression}; }}\n",
                    text=True, check=True,
                )
        subprocess.run(
            [sys.executable, "-B", "-c",
             "import math; from float_limits import Floats; "
             "assert Floats.Maximum > 3e38 and isinstance(Floats.Maximum, float); "
             "assert Floats.Small == 0 and math.copysign(1, Floats.Small) == -1; "
             "defaults = Floats.Defaults(); "
             "assert defaults.large == 2147483648.0; "
             "assert math.copysign(1, defaults.small) == -1"],
            cwd=root / "limits_python", check=True,
        )


if __name__ == "__main__":
    main(*sys.argv[1:])
