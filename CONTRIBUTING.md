# Contributing

Use the checked-in Xcode project and the shared **PocketScreen** scheme. The build instructions cover simulator setup and personal signing. [Build instructions](README.md#build-and-test) · [PocketScreen repository](https://github.com/timotheegao/PocketScreen)

- For a bug report, include the PocketScreen version, iOS or iPadOS version, Mac model and macOS version, the selected route and rendering mode, and steps to reproduce. Remove account names, network addresses, device identifiers, and credentials from diagnostics.
- Keep changes focused and update both `en.lproj` and `zh-Hans.lproj` when changing app copy. Use the loopback RFB server and UI fixtures when a change needs reproducible connection coverage.
- Run the tests on an iPhone simulator. For layout, input, or presentation changes, also verify on an iPad simulator.
- When modifying project settings or adding files that change the generated project, update `project.yml` as needed, run `xcodegen generate`, and include the generated changes. Review the SwiftPM lockfile and update the [third-party notices](THIRD_PARTY_NOTICES.md) when dependencies change.

PocketScreen is licensed under Apache-2.0. Copyright 2026 timotheegao. [License](LICENSE)
