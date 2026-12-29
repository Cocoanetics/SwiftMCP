# A patched swift-nio for Windows

On Windows, swift-nio 2.106.1 can pass a socket it has already closed to
`WSAPoll`. That ends the event loop and, in a debug build, the whole process
([#468](https://github.com/Cocoanetics/SwiftMCP/issues/468)). The fix is open as
[apple/swift-nio#3706](https://github.com/apple/swift-nio/pull/3706). Other
platforms use other selectors and don't have the fault.

Only builds with the `Server` trait are affected. Client-only and core builds have no
swift-nio in their graph and need none of this.

Until a release has the fix, a Windows build can use this reviewed commit:

| | |
| --- | --- |
| Repository | `https://github.com/Cocoanetics/swift-nio` |
| Commit | `6a23dd095b82511c483a7eb377e87b090103bc11` |
| Contents | swift-nio 2.106.1, the change of PR 3706, and a selector test from PR 3835 |

With it, `stopUnderConnectionChurn` passed 100 of 100 separate runs on Windows.
Without it, 9 of 100 crashed
([measurement](https://github.com/Cocoanetics/swift-nio/actions/runs/52488960729)).

## Use it

`Package.swift` does not mention the commit: a dependency on a branch or a
revision would stop packages from depending on a SwiftMCP version. Nobody gets the
patched swift-nio without asking for it.

In a SwiftMCP checkout on Windows, with Git, Swift and Python 3:

```text
python scripts/use-patched-swift-nio.py
```

SwiftPM reads mirrors only from the package being built, so an app that depends on
SwiftMCP needs its own. Run the script from a SwiftMCP checkout:

```text
python scripts/use-patched-swift-nio.py --package-path C:\path\to\app
```

The script keeps the commit in a local repository below `.swiftpm`, tagged 2.106.1,
and mirrors both spellings of swift-nio's URL to it. Packages that bring in
swift-nio themselves, such as swift-nio-extras, get the same one. It then checks the
commit in `Package.resolved` and in the checkout. `--verify` repeats only that check,
`--remove` undoes everything.

- The local repository has no other version. If a package needs a newer swift-nio,
  resolution fails instead of using an unpatched one.
- Don't commit the `Package.resolved` it leaves. SwiftPM can't read that pin on a
  machine without the mirror.
- Never commit `.swiftpm/configuration/mirrors.json` or `.swiftpm/patched/` either:
  the mirror is a path on this machine, so no other checkout could resolve swift-nio.
  The script lists both in the repository's `.git/info/exclude`. If the app already
  tracks a `mirrors.json`, that has no effect, and the script prints a warning.
- `stopUnderConnectionChurn` is skipped on Windows unless
  `SWIFTMCP_PATCHED_SWIFT_NIO` is `1`. Set it only after `--verify` has passed. CI
  does both.

## Remove it

When a swift-nio release contains PR 3706 or an equivalent fix
([#474](https://github.com/Cocoanetics/SwiftMCP/issues/474)):

1. Raise the minimum swift-nio version in `Package.swift` to that release.
2. In `.github/workflows/swift.yml`, delete the two steps that call the script and
   `SWIFTMCP_PATCHED_SWIFT_NIO`.
3. In `HTTPTransportLifecycleTests.swift`, delete `selectorPollsClosedSockets` and
   the `.disabled` trait that uses it.
4. Delete the script, this page and its link in the README.
5. Run `stopUnderConnectionChurn` 100 times on Windows with that release.

Run `--remove` in existing checkouts before the script is gone.
