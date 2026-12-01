# Contributing

This project is maintained by [Matt Stein](https://github.com/mattstein111).

## Bug Reports

If you find a bug, please [open an issue](https://github.com/mattstein111/control4-frigate/issues/new?template=bug_report.md) with as much detail as possible — your Control4 OS version, Frigate version, driver version, and any relevant logs from the Composer Pro Lua tab.

## Feature Requests

Feature requests are welcome. Please [open an issue](https://github.com/mattstein111/control4-frigate/issues/new?template=feature_request.md) describing the use case before starting any work.

## Pull Requests

PRs are welcome, but please discuss your proposed change in an issue first. This avoids duplicate effort and ensures the change fits the project direction.

- **Target `main`**, unless a maintainer asks you to target a feature branch.
- **One feature or fix per PR.** Small PRs get reviewed and merged sooner.
- **Keep CI and build changes** (`.github/`, `build.sh`) in their own PR.
- **Leave `CHANGELOG.md` and version numbers alone.** The maintainer writes the changelog and sets `<version>`, `<modified>` and `DRIVER_RELEASE` at release time. Contributors are credited through git authorship and the release notes.
- **Say what changes for existing installs** in the PR description: new defaults, removed or renamed events and variables, anything a dealer would notice.
- **Add tests** to the existing harnesses. They run under LuaJIT, which matches the Control4 runtime:

  ```bash
  luajit test/driver_test.lua camera-driver/driver.lua
  luajit test/nvr_test.lua nvr-driver/driver.lua
  ```

Every PR is reviewed line by line before any of its code is run. The driver auto-updates on other people's systems, so that review is not optional.

## Building

Driver packages (`.c4z` files) are built using the included build script:

```bash
./build.sh all
```

Output goes to `dist/`. See the [README](README.md#building-from-source) for details.
