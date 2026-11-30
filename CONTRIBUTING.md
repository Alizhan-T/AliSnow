# Contributing to AliSnow

Build on macOS 14 or newer with Xcode 16 or newer. Open the shared AliSnow scheme and choose My Mac. Install the Metal toolchain if your Xcode installation offers it separately.

Run the same checks as CI:

    brew install swiftlint xcodegen
    swiftlint lint --strict
    xcodebuild -project AliSnow.xcodeproj -scheme AliSnow -destination 'platform=macOS' -enableCodeCoverage YES test

Use the system Swift formatter with the repository configuration to format touched files:

    xcrun swift-format format --in-place path/to/Changed.swift

When changing targets, files or resources, edit project.yml and run xcodegen generate. Commit the resulting project and shared scheme. Keep translations in AliSnow/Localizable.xcstrings in sync with changes to visible strings.

For rendering changes, check pause/resume, at least one Retina or external display, and the affected weather modes. See [performance measurements](docs/performance.md). Use the pull request template to record what you verified.
