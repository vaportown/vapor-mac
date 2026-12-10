# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Regression checks for the return and AST counts in a finalized Swift database."""
import io
from pathlib import Path
import runpy
import tempfile
import unittest


semantics = runpy.run_path(str(Path(__file__).with_name("check-codeql-semantics.py")))
verify = semantics["verify"]
module_paths = runpy.run_path(str(Path(__file__).with_name("check-codeql-module-imports.py")))["verify"]
SOURCE = "Sources/VaporMacCore/AccountHelpers.swift"
HEADER = "source,returns,attached,directReturns,directInFlow,ambiguous\n"


class SwiftSemanticsTests(unittest.TestCase):
    def test_single_platform_counts_follow_the_program(self):
        for counts in ["1,1,1,1,0", "146,146,13,13,0", "145,145,15,15,0", "150,150,15,3,0", "400,400,27,27,0"]:
            verify(io.StringIO(HEADER + f"{SOURCE},{counts}\n"))

    def test_previously_joined_mac_and_iphone_graph_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "52 attached.*2 of 13 direct returns in data flow.*288 ambiguous"):
            verify(io.StringIO(HEADER + f"{SOURCE},146,52,13,2,288\n"))

    def test_each_loss_of_semantics_fails(self):
        for counts in ["0,0,0,0,0", "2,1,1,1,0", "2,2,0,0,0", "2,2,2,0,0", "2,2,1,2,0", "2,2,3,1,0", "2,2,3,3,0", "2,2,2,2,1"]:
            with self.subTest(counts=counts), self.assertRaises(ValueError):
                verify(io.StringIO(HEADER + f"{SOURCE},{counts}\n"))

    def test_missing_wrong_duplicate_or_malformed_input_fails(self):
        row = f"{SOURCE},2,2,2,2,0\n"
        for report in ["", HEADER, HEADER + row * 2, HEADER + row.replace(SOURCE, "copy/" + SOURCE),
                       HEADER + row.replace(",0", ",x"), HEADER + row.replace(",0", ""),
                       HEADER.replace("attached", "unknown") + row]:
            with self.subTest(report=report), self.assertRaises(ValueError):
                verify(io.StringIO(report))

    def test_source_parameter_identity_is_platform_specific(self):
        header = "component,bodies,positions,duplicatePositions,duplicateSelf\n"
        shared = "".join(f"{name},2,1,0,0\n" for name in ["VaporCoreBindings", "VaporMacCore", "VaporUI", "VaporML"])
        phone = "VaporIOS,2,1,0,0\n"
        validate = semantics["verify_parameters"]
        validate(io.StringIO(header + shared + phone), "iphoneos")
        for invalid in [shared, shared + phone + phone, shared + phone.replace("IOS", "App"),
                        shared + phone.replace("2,1,0,0", "2,1,1,0"), shared + phone.replace("2,1,0,0", "2,1,0,1")]:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                validate(io.StringIO(header + invalid), "iphoneos")

    def test_cross_module_call_must_reach_a_source_backed_use(self):
        header = "callerLine,calleeLine\n"
        check = semantics["verify_flow"]
        check(io.StringIO(header + "247,660\n247,663\n"))
        for rows in ["", "247,0\n", "0,660\n"]:
            with self.subTest(rows=rows), self.assertRaises(ValueError):
                check(io.StringIO(header + rows))

    def test_compiler_module_copy_with_identical_bytes_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            build = Path(directory)
            originals = build / "compiler-modules"
            records = build / "Build/Intermediates.noindex"
            originals.mkdir()
            records.mkdir(parents=True)
            for module in ["VaporUI", "VaporMacCore", "VaporML"]:
                output = originals / f"{module}.swiftmodule"
                output.write_bytes(b"swift module")
                # Xcode and standalone Swift drivers use different separators.
                separator = "." if module == "VaporML" else "-"
                (records / f"{module}{separator}emit-module.d").write_text(f"{output} : source.swift\n")
            ui_deps = records / "VaporUI-emit-module.d"
            core = originals / "VaporMacCore.swiftmodule"
            line = f"{originals}/VaporUI.swiftmodule : {core} {originals}/VaporML.swiftmodule\n"
            ui_deps.write_text(line)
            module_paths(build)
            duplicate = build / "Products/VaporMacCore.swiftmodule/arm64-apple-ios.swiftmodule"
            duplicate.parent.mkdir(parents=True)
            duplicate.write_bytes(core.read_bytes())
            ui_deps.write_text(line.replace(str(core), str(duplicate)))
            with self.assertRaisesRegex(ValueError, "loaded a copy"):
                module_paths(build)
            ui_deps.write_text(line.replace(str(core), ""))
            with self.assertRaisesRegex(ValueError, "SwiftUI dependency"):
                module_paths(build)


if __name__ == "__main__":
    unittest.main()
