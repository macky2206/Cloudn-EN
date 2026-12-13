// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import CryptoKit
import SwiftUI
import UIKit

/// Downloads page long press → "Debug Info": a single task's URL, request headers, segments, errors and related logs, copyable in full for the developer.
/// Cookie / token request headers only show the first few characters; direct link query strings are kept as-is (stripped before copying)
struct DownloadDebugView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let itemId: UUID
    @State private var sha256: String?
    @State private var hashing = false
    @State private var logLines: [String] = []
    /// File whose checksum can be computed (completed and not a folder); checked once when the task completes, not on every UI refresh
    @State private var hashTarget: URL?

    private var item: DownloadItem? { app.downloads.items.first { $0.id == itemId } }

    var body: some View {
        NavigationStack {
            Group {
                if let item {
                    content(item)
                } else {
                    EmptyStateCard(icon: .warning, title: "Task Deleted")
                        .padding(16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.paper)
                }
            }
            .navigationTitle("Debug Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if let item {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Copy") {
                            // Goes through Clipboard: so the Resolve page won't treat the copied URL as a new link and prompt
                            Clipboard.copy(Self.snapshot(item, sha256: sha256, log: logLines))
                            app.show("Debug info copied")
                        }
                    }
                }
            }
        }
        .task { logLines = await Self.relatedLog(item?.request.fileName ?? "") }
        .task(id: item?.status == .completed ? (item?.outputPath ?? item?.exportedTo ?? "") : nil) {
            guard let item, item.status == .completed, let url = app.downloads.fileURL(item) else { hashTarget = nil; return }
            hashTarget = DownloadsView.isDirectory(url) ? nil : url
        }
    }

    private func content(_ item: DownloadItem) -> some View {
        Form {
            Group {
                ForEach(Self.sections(item), id: \.title) { section in
                    Section(section.title) {
                        ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                            infoRow(row.0, row.1)
                        }
                    }
                }
                if !item.chunks.isEmpty {
                    Section {
                        ForEach(Array(item.chunks.prefix(64).enumerated()), id: \.offset) { i, chunk in
                            Text(Self.chunkLine(i, chunk))
                                .font(.monoSmall)
                                .foregroundStyle(chunk.isDone ? Color.ink3 : Color.ink)
                        }
                        if item.chunks.count > 64 {
                            Text("…\(item.chunks.count - 64) more segments; copy to see them all").font(.footnote).foregroundStyle(Color.ink3)
                        }
                    } header: {
                        Text("Segments (\(item.chunks.filter(\.isDone).count)/\(item.chunks.count) done)")
                    }
                }
                if item.status == .completed, let url = hashTarget {
                    Section {
                        if let sha256 {
                            Text(sha256).font(.monoSmall).textSelection(.enabled)
                        } else {
                            Button {
                                Task { await computeHash(url) }
                            } label: {
                                HStack {
                                    Text(hashing ? "Computing…" : "Compute SHA-256")
                                    Spacer()
                                    if hashing { Spinner(size: 18) }
                                }
                            }
                            .disabled(hashing)
                        }
                    } header: {
                        Text("File Checksum")
                    } footer: {
                        Text("Compare with the checksum the publisher provides to confirm the file is complete and untampered.")
                    }
                }
                Section {
                    if logLines.isEmpty {
                        Text("No records of this task in the diagnostic log").font(.footnote).foregroundStyle(Color.ink3)
                    } else {
                        Text(logLines.joined(separator: "\n"))
                            .font(.monoSmall)
                            .textSelection(.enabled)
                    }
                } header: {
                    Text("Related Logs")
                }
            }
            .listRowBackground(Color.surface)
        }
        .paperList()
    }

    private func infoRow(_ key: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(key).font(.caption).foregroundStyle(Color.ink3)
            Text(value).font(.monoSmall).foregroundStyle(Color.ink).textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }

    private func computeHash(_ url: URL) async {
        hashing = true
        defer { hashing = false }
        sha256 = await Task.detached(priority: .userInitiated) { () -> String? in
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            var hasher = SHA256()
            while let data = try? handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
                hasher.update(data: data)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value ?? "Failed to read the file"
    }

    // MARK: - Content

    struct InfoSection {
        let title: String
        let rows: [(String, String)]
    }

    static func sections(_ item: DownloadItem) -> [InfoSection] {
        let r = item.request
        let date = Date.FormatStyle(date: .numeric, time: .standard)
        var basic: [(String, String)] = [
            ("File name", r.fileName),
            ("Task ID", item.id.uuidString),
            ("Status", statusText(item)),
            ("Source / type", "\(r.source) · \(kindText(r.kind))"),
            ("Created", item.createdAt.formatted(date))
        ]
        if !r.folder.isEmpty { basic.append(("Subfolder", r.folder)) }
        if let group = r.group { basic.append(("Group", group.title)) }
        if let finished = item.finishedAt {
            let seconds = max(1, finished.timeIntervalSince(item.createdAt))
            basic.append(("Finished", finished.formatted(date)))
            basic.append(("Time / average speed", "\(Duration.seconds(seconds).formatted(.time(pattern: .hourMinuteSecond))) · \(ByteFormat.speed(Double(item.receivedBytes) / seconds))"))
        }

        var progress: [(String, String)] = [
            ("Size", item.totalBytes > 0 ? "\(ByteFormat.string(item.totalBytes)) (\(item.totalBytes) bytes)" : "Unknown"),
            ("Downloaded", "\(ByteFormat.string(item.receivedBytes)) (\(item.receivedBytes) bytes)")
        ]
        if item.status == .running { progress.append(("Current speed", ByteFormat.speed(item.speed))) }
        if item.segmentsTotal > 0 { progress.append(("Segments", "\(item.segmentsDone)/\(item.segmentsTotal) (stage \(item.phase))")) }
        if item.backgrounded { progress.append(("Background", "Handed to system background download")) }
        if case .torrent = r.kind { progress.append(("Peers", "\(item.peers) connected · \(item.knownPeers) known")) }
        if let note = item.note, !note.isEmpty { progress.append(("Note", note)) }
        if let error = item.errorMessage, !error.isEmpty { progress.append(("Failure reason", error)) }

        var request: [(String, String)] = [("Download URL", r.url)]
        if case .dash(let audio) = r.kind { request.append(("Audio URL", audio)) }
        for (i, m) in (r.mirrors ?? []).enumerated() { request.append(("Mirror \(i + 1)", m.url)) }
        if !r.headers.isEmpty {
            let lines = r.headers.sorted { $0.key.lowercased() < $1.key.lowercased() }.map { "\($0.key): \(maskHeader($0.key, $0.value))" }
            request.append(("Request headers", lines.joined(separator: "\n")))
        }
        request.append(("When the direct link expires", r.canRefresh ? "Link can be re-fetched" : "Link can't be re-fetched (resolve again)"))
        if let cleanup = r.cleanup { request.append(("Cleanup after download", "\(cleanup.platform) temporary save")) }

        var output: [(String, String)] = []
        if let path = item.outputPath { output.append(("Saved to", path)) }
        if let exported = item.exportedTo { output.append(("Moved to", exported)) }

        return [InfoSection(title: "Task", rows: basic), InfoSection(title: "Progress", rows: progress),
                InfoSection(title: "Request", rows: request), InfoSection(title: "File", rows: output)].filter { !$0.rows.isEmpty }
    }

    static func chunkLine(_ i: Int, _ c: DownloadChunk) -> String {
        let end = c.end >= 0 ? "\(c.end)" : "?"
        let length = c.end >= 0 ? c.end - c.start + 1 : 0
        let mark = c.isDone ? "✓" : (c.received > 0 ? "…" : "·")
        return "#\(i) \(c.start)-\(end)  \(ByteFormat.string(c.received))\(length > 0 ? "/" + ByteFormat.string(length) : "")  \(mark)"
    }

    /// Credential request headers only show the first few characters and the length, so copying to others doesn't hand over the login state
    static func maskHeader(_ key: String, _ value: String) -> String {
        let k = key.lowercased()
        let sensitive = ["cookie", "authorization", "token", "x-csrf", "sign"].contains { k.contains($0) }
        guard sensitive, value.count > 8 else { return value }
        return "\(value.prefix(6))… (\(value.count) characters)"
    }

    static func statusText(_ item: DownloadItem) -> String {
        switch item.status {
        case .queued: return "Queued"
        case .running: return "Downloading"
        case .paused: return "Paused"
        case .merging: return "Merging"
        case .completed: return "Completed"
        case .failed: return "Failed"
        }
    }

    static func kindText(_ kind: DownloadKind) -> String {
        switch kind {
        case .file: return "Regular file"
        case .hls: return "m3u8 (HLS)"
        case .dash: return "Separate audio/video (DASH)"
        case .torrent(let files): return files.map { "BT (\($0.count) files selected)" } ?? "BT (all files)"
        }
    }

    /// The last few dozen lines of the diagnostic log mentioning this file name
    static func relatedLog(_ fileName: String) async -> [String] {
        guard !fileName.isEmpty, let url = Log.fileURL else { return [] }
        return await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: url) else { return [] }
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.contains(fileName) }
            return lines.suffix(40).map(String.init)
        }.value
    }

    /// Full text (for copying): signatures in direct link query strings are removed, so pasting it doesn't let others download directly
    static func snapshot(_ item: DownloadItem, sha256: String?, log: [String]) -> String {
        var out = ["Cloudn \(AppModel.currentVersion) download debug info"]
        for section in sections(item) {
            out.append("\n[\(section.title)]")
            for (k, v) in section.rows { out.append("\(k): \(stripQuery(v))") }
        }
        if !item.chunks.isEmpty {
            out.append("\n[Segments]")
            out += item.chunks.enumerated().map { chunkLine($0.offset, $0.element) }
        }
        if let sha256 { out.append("\nSHA-256: \(sha256)") }
        if !log.isEmpty {
            out.append("\n[Related logs]")
            out += log
        }
        return out.joined(separator: "\n")
    }

    static func stripQuery(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"(https?://[^\s?]+)\?\S*"#) else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1?…")
    }
}
