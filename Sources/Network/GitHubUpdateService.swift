import CryptoKit
import Foundation

/// GitHub Release API data transfer objects.
struct GitHubReleaseAssetDTO: Codable, Sendable {
    let name: String
    let size: Int64
    let browserDownloadURL: String
    let digest: String?

    enum CodingKeys: String, CodingKey {
        case name
        case size
        case browserDownloadURL = "browser_download_url"
        case digest
    }
}

struct GitHubReleaseDTO: Codable, Sendable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: String
    let draft: Bool
    let prerelease: Bool
    let publishedAt: String?
    let assets: [GitHubReleaseAssetDTO]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case draft
        case prerelease
        case publishedAt = "published_at"
        case assets
    }
}

/// Checks GitHub Releases for `VoiceInput` DMG builds, verifies SHA-256 & code signatures,
/// and atomically replaces & relaunches the running `.app` bundle.
final class GitHubUpdateService: AppUpdateServicing, Sendable {
    let owner: String
    let repo: String
    let currentVersionString: String
    private let session: URLSession

    init(
        owner: String = "hqwuzhaoyi",
        repo: String = "voice-gateway",
        currentVersion: String? = nil,
        session: URLSession = .shared
    ) {
        self.owner = owner
        self.repo = repo
        if let currentVersion, !currentVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.currentVersionString = currentVersion
        } else {
            self.currentVersionString = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
        }
        self.session = session
    }

    func checkLatestRelease() async throws -> AppUpdateRelease? {
        guard let url = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/releases?per_page=20") else {
            throw VoiceInputError.updateFailed("无效的 GitHub Releases 地址。")
        }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("VoiceInput/\(currentVersionString)", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw VoiceInputError.updateFailed("无法连接 GitHub：\(error.localizedDescription)")
        }

        guard let http = response as? HTTPURLResponse else {
            throw VoiceInputError.updateFailed("无效的网络响应。")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw VoiceInputError.updateFailed("GitHub API 返回 HTTP \(http.statusCode)。")
        }

        let releases: [GitHubReleaseDTO]
        do {
            releases = try JSONDecoder().decode([GitHubReleaseDTO].self, from: data)
        } catch {
            throw VoiceInputError.updateFailed("解析发布列表失败：\(error.localizedDescription)")
        }

        guard let currentSemver = AppSemanticVersion(parsing: currentVersionString) else {
            throw VoiceInputError.updateFailed("无法解析当前版本号：\(currentVersionString)")
        }

        return Self.selectLatestUpdate(from: releases, currentVersion: currentSemver)
    }

    /// Pure selection logic exposed for unit testing.
    static func selectLatestUpdate(
        from releases: [GitHubReleaseDTO],
        currentVersion: AppSemanticVersion
    ) -> AppUpdateRelease? {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallbackFormatter = ISO8601DateFormatter()

        var bestRelease: AppUpdateRelease?

        for dto in releases {
            guard !dto.draft, !dto.prerelease else { continue }
            guard let version = AppSemanticVersion(parsing: dto.tagName), version > currentVersion else {
                continue
            }
            guard let asset = selectPreferredDMGAsset(from: dto.assets),
                  let downloadURL = URL(string: asset.browserDownloadURL),
                  let htmlURL = URL(string: dto.htmlURL) else {
                continue
            }

            let expectedSHA = extractSHA256(assetDigest: asset.digest, releaseBody: dto.body)
            let publishedDate: Date?
            if let rawDate = dto.publishedAt {
                publishedDate = isoFormatter.date(from: rawDate) ?? fallbackFormatter.date(from: rawDate)
            } else {
                publishedDate = nil
            }

            let candidate = AppUpdateRelease(
                tagName: dto.tagName,
                version: version,
                title: (dto.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? dto.tagName,
                releaseNotes: (dto.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                htmlURL: htmlURL,
                publishedAt: publishedDate,
                assetName: asset.name,
                downloadURL: downloadURL,
                assetSizeBytes: asset.size,
                expectedSHA256: expectedSHA
            )

            if let existing = bestRelease {
                if candidate.version > existing.version {
                    bestRelease = candidate
                }
            } else {
                bestRelease = candidate
            }
        }

        return bestRelease
    }

    private static func selectPreferredDMGAsset(from assets: [GitHubReleaseAssetDTO]) -> GitHubReleaseAssetDTO? {
        let dmgAssets = assets.filter { asset in
            let lower = asset.name.lowercased()
            return lower.hasPrefix("voiceinput") && lower.hasSuffix(".dmg")
        }
        guard !dmgAssets.isEmpty else { return nil }
        #if arch(arm64)
        if let armAsset = dmgAssets.first(where: { $0.name.localizedCaseInsensitiveContains("arm64") }) {
            return armAsset
        }
        #endif
        return dmgAssets.first
    }

    static func extractSHA256(assetDigest: String?, releaseBody: String?) -> String? {
        if let digest = assetDigest?.trimmingCharacters(in: .whitespacesAndNewlines), !digest.isEmpty {
            let lowered = digest.lowercased()
            let hex = lowered.hasPrefix("sha256:") ? String(lowered.dropFirst("sha256:".count)) : lowered
            if isValidSHA256Hex(hex) {
                return hex
            }
        }

        guard let body = releaseBody, !body.isEmpty else { return nil }
        let pattern = #"\b[a-fA-F0-9]{64}\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(body.startIndex..<body.endIndex, in: body)
        guard let match = regex.firstMatch(in: body, range: range),
              let swiftRange = Range(match.range, in: body) else {
            return nil
        }
        return String(body[swiftRange]).lowercased()
    }

    private static func isValidSHA256Hex(_ string: String) -> Bool {
        guard string.count == 64 else { return false }
        return string.unicodeScalars.allSatisfy { scalar in
            (48...57).contains(scalar.value) || (97...102).contains(scalar.value)
        }
    }

    func downloadAndInstall(
        release: AppUpdateRelease,
        onProgress: @escaping @Sendable (Double) -> Void,
        onStage: @escaping @Sendable (String) -> Void
    ) async throws {
        let targetAppURL = Bundle.main.bundleURL.standardizedFileURL
        guard targetAppURL.pathExtension.lowercased() == "app" else {
            throw VoiceInputError.updateFailed("当前非 .app 包运行环境，请手动从 GitHub 下载安装。")
        }
        if targetAppURL.path.hasPrefix("/Volumes/") {
            throw VoiceInputError.updateFailed("请先将 VoiceInput.app 拖入「应用程序」文件夹后再执行自动更新。")
        }
        let parentDir = targetAppURL.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parentDir.path) else {
            throw VoiceInputError.updateFailed("当前安装目录没有写入权限（\(parentDir.path)），请手动替换或移至「应用程序」。")
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("VoiceInputUpdate-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var scheduledSwap = false
        defer {
            if !scheduledSwap {
                try? fm.removeItem(at: tempDir)
            }
        }

        let dmgURL = tempDir.appendingPathComponent("VoiceInput.dmg")
        try await downloadDMG(from: release.downloadURL, to: dmgURL, expectedSize: release.assetSizeBytes, expectedSHA256: release.expectedSHA256, onProgress: onProgress)

        try Task.checkCancellation()
        onStage("正在挂载并校验新版本…")

        let mountPoint = tempDir.appendingPathComponent("mount", isDirectory: true)
        try fm.createDirectory(at: mountPoint, withIntermediateDirectories: true)

        let stagedDir = tempDir.appendingPathComponent("staged", isDirectory: true)
        try fm.createDirectory(at: stagedDir, withIntermediateDirectories: true)
        let stagedAppURL = stagedDir.appendingPathComponent("VoiceInput.app", isDirectory: true)

        try mountVerifyAndStageApp(dmgURL: dmgURL, mountPoint: mountPoint, stagedAppURL: stagedAppURL)

        try Task.checkCancellation()
        onStage("正在替换应用并重启…")

        try launchDetachedSwapScript(
            stagedAppURL: stagedAppURL,
            targetAppURL: targetAppURL,
            tempDir: tempDir
        )
        scheduledSwap = true
    }

    private func downloadDMG(
        from url: URL,
        to destinationURL: URL,
        expectedSize: Int64,
        expectedSHA256: String?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.setValue("VoiceInput/\(currentVersionString)", forHTTPHeaderField: "User-Agent")

        let asyncBytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (asyncBytes, response) = try await session.bytes(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw VoiceInputError.updateFailed("下载失败：\(error.localizedDescription)")
        }

        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw VoiceInputError.updateFailed("下载失败（HTTP \(code)）。")
        }

        let totalBytes = response.expectedContentLength > 0 ? response.expectedContentLength : expectedSize
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let fileHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? fileHandle.close() }

        var hasher = SHA256()
        var buffer: [UInt8] = []
        buffer.reserveCapacity(16_384)
        var receivedBytes: Int64 = 0
        var lastReportedFraction: Double = 0

        onProgress(0)

        do {
            for try await byte in asyncBytes {
                try Task.checkCancellation()
                buffer.append(byte)
                receivedBytes += 1

                if buffer.count >= 16_384 {
                    let chunk = Data(buffer)
                    try fileHandle.write(contentsOf: chunk)
                    hasher.update(data: chunk)
                    buffer.removeAll(keepingCapacity: true)

                    if totalBytes > 0 {
                        let fraction = min(1.0, Double(receivedBytes) / Double(totalBytes))
                        if fraction - lastReportedFraction >= 0.02 {
                            lastReportedFraction = fraction
                            onProgress(fraction)
                        }
                    }
                }
            }
            if !buffer.isEmpty {
                let chunk = Data(buffer)
                try fileHandle.write(contentsOf: chunk)
                hasher.update(data: chunk)
            }
            try fileHandle.synchronize()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw VoiceInputError.updateFailed("写入安装包失败：\(error.localizedDescription)")
        }

        onProgress(1.0)

        let actualDigest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if let expected = expectedSHA256?.lowercased(), !expected.isEmpty, actualDigest != expected {
            throw VoiceInputError.updateFailed("安装包 SHA-256 校验失败，已中止更新。")
        }
    }

    private func mountVerifyAndStageApp(
        dmgURL: URL,
        mountPoint: URL,
        stagedAppURL: URL
    ) throws {
        try runProcess(
            executablePath: "/usr/bin/hdiutil",
            arguments: ["attach", dmgURL.path, "-nobrowse", "-readonly", "-mountpoint", mountPoint.path, "-quiet"],
            failurePrefix: "挂载 DMG 失败"
        )

        defer {
            let detach = Process()
            detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            detach.arguments = ["detach", mountPoint.path, "-quiet"]
            try? detach.run()
            detach.waitUntilExit()
            if detach.terminationStatus != 0 {
                let forceDetach = Process()
                forceDetach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                forceDetach.arguments = ["detach", mountPoint.path, "-force", "-quiet"]
                try? forceDetach.run()
                forceDetach.waitUntilExit()
            }
        }

        let mountedAppURL = mountPoint.appendingPathComponent("VoiceInput.app", isDirectory: true)
        guard FileManager.default.fileExists(atPath: mountedAppURL.path) else {
            throw VoiceInputError.updateFailed("DMG 内未找到 VoiceInput.app。")
        }

        let plistURL = mountedAppURL.appendingPathComponent("Contents/Info.plist")
        if let plistData = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
           let bundleID = plist["CFBundleIdentifier"] as? String,
           bundleID != "com.shawn.voiceinput" {
            throw VoiceInputError.updateFailed("安装包 Bundle ID 不匹配（\(bundleID)）。")
        }

        try runProcess(
            executablePath: "/usr/bin/ditto",
            arguments: [mountedAppURL.path, stagedAppURL.path],
            failurePrefix: "复制新版本失败"
        )

        // Strip quarantine attribute before code signature verification if present.
        let xattrProc = Process()
        xattrProc.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattrProc.arguments = ["-dr", "com.apple.quarantine", stagedAppURL.path]
        xattrProc.standardOutput = FileHandle.nullDevice
        xattrProc.standardError = FileHandle.nullDevice
        try? xattrProc.run()
        xattrProc.waitUntilExit()

        try runProcess(
            executablePath: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", stagedAppURL.path],
            failurePrefix: "新版本签名校验失败"
        )
    }

    private func launchDetachedSwapScript(
        stagedAppURL: URL,
        targetAppURL: URL,
        tempDir: URL
    ) throws {
        let scriptURL = tempDir.appendingPathComponent("apply_update.sh")
        let script = """
        #!/bin/sh
        set -eu
        OLD_PID="$1"
        STAGED_APP="$2"
        TARGET_APP="$3"
        TEMP_DIR="$4"
        BACKUP_APP="${TARGET_APP}.backup-$$"

        WAITED=0
        while kill -0 "$OLD_PID" 2>/dev/null && [ "$WAITED" -lt 200 ]; do
          sleep 0.1
          WAITED=$((WAITED + 1))
        done

        if [ -e "$TARGET_APP" ]; then
          mv "$TARGET_APP" "$BACKUP_APP"
        fi

        if ! /usr/bin/ditto "$STAGED_APP" "$TARGET_APP"; then
          if [ -e "$BACKUP_APP" ] && [ ! -e "$TARGET_APP" ]; then
            mv "$BACKUP_APP" "$TARGET_APP"
          fi
          exit 1
        fi

        /usr/bin/xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
        rm -rf "$BACKUP_APP" "$TEMP_DIR"
        open -n "$TARGET_APP"
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            scriptURL.path,
            String(ProcessInfo.processInfo.processIdentifier),
            stagedAppURL.path,
            targetAppURL.path,
            tempDir.path
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    private func runProcess(
        executablePath: String,
        arguments: [String],
        failurePrefix: String
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        let stderrPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suffix = errText.isEmpty ? "退出码 \(process.terminationStatus)" : errText
            throw VoiceInputError.updateFailed("\(failurePrefix)：\(suffix)")
        }
    }
}
