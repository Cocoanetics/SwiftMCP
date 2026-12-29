#!/usr/bin/env python3
"""Fail CI if XCTest sources are added while its discovery is disabled.

Scan every test source, including platform/trait-conditional code. This check is
deliberately conservative: even a commented-out XCTest import needs review.
Run once in the Windows job, which already requires Python, for the whole matrix.
"""
import re
import sys
from pathlib import Path


def main():
    root = Path(__file__).resolve().parent.parent
    # Include scoped imports such as `import class XCTest.XCTestCase`.
    xctest = re.compile(r"\bimport\s+(?:(?:class|struct|enum|protocol|typealias|func|let|var)\s+)?`?XCTest\b|\bXCTestCase\b")
    failures = []
    for source in sorted((root / "Tests").rglob("*.swift")):
        text = source.read_text(encoding="utf-8")
        for match in xctest.finditer(text):
            line = text.count("\n", 0, match.start()) + 1
            failures.append(f"{source.relative_to(root)}:{line}: XCTest source requires CI discovery support")
    if failures:
        print("\n".join(failures), file=sys.stderr)
        print("CI uses --disable-xctest with indexing disabled. Restore XCTest discovery "
              "and coverage in the affected jobs before adding XCTest tests.", file=sys.stderr)
        return 1
    print("All test sources are compatible with Swift Testing-only CI.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
