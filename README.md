# VoiceInput

Native macOS push-to-talk voice input app powered by [voice-gateway](https://github.com/hqwuzhaoyi/voice-gateway).

## Local Build & Test

Requires macOS 14.0+, Xcode 15+, and [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```bash
xcodegen generate
xcodebuild -project VoiceInput.xcodeproj -scheme VoiceInput -destination 'platform=macOS' test CODE_SIGNING_ALLOWED=NO
```

## CI/CD & Automatic Releases

- **CI (`.github/workflows/ci.yml`)**: Runs unit tests on `macos-15` for every push and PR to `main`.
- **Release (`.github/workflows/release.yml`)**: Pushing a version tag (`v*`, e.g. `git tag v0.1.11 && git push origin v0.1.11`) automatically tests, builds, packages `VoiceInput-<version>-arm64.dmg`, and publishes a GitHub Release with SHA-256 notes for the built-in auto-updater.

### Optional Signing Secrets

Without secrets, Release builds use ad-hoc Hardened Runtime signing (`codesign --sign - -o runtime`). To preserve macOS TCC permissions (`麦克风` / `辅助功能` / `输入监控`) seamlessly across auto-updates, configure these repository secrets:

- `MACOS_SIGNING_CERT_P12_BASE64` — Base64-encoded Developer ID or Apple Development `.p12` certificate
- `MACOS_SIGNING_CERT_PASSWORD` — Password for the `.p12` file
- `MACOS_DEVELOPMENT_TEAM` — Apple Developer Team ID
