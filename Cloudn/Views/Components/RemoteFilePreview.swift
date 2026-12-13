// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI

/// Preview for document files in a drive (PDF, Office, ebooks…): download to a temp directory first, then open with the local previewer; deleted on close
struct RemoteFileItem: Identifiable {
    let id = UUID()
    let url: String
    let headers: [String: String]
    let name: String
    let size: Int64

    /// Above this size, don't preview — suggest downloading instead
    static let limit: Int64 = 200 << 20
}

struct RemoteFilePreview: View {
    let item: RemoteFileItem
    @Environment(\.dismiss) private var dismiss
    @State private var local: URL?
    @State private var received: Int64 = 0
    @State private var failure: String?

    var body: some View {
        if let local {
            FilePreviewView(url: local)
                .onDisappear { try? FileManager.default.removeItem(at: local.deletingLastPathComponent()) }
        } else {
            VStack(spacing: 14) {
                FileIcon(name: item.name, isDirectory: false)
                Text(item.name)
                    .font(.headline)
                    .foregroundStyle(Color.ink)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                if let failure {
                    Text(failure).font(.footnote).foregroundStyle(Color.clayInk).multilineTextAlignment(.center)
                    Button("Retry") { self.failure = nil; Task { await fetch() } }
                        .buttonStyle(PillButtonStyle(kind: .secondary, height: 38))
                } else {
                    if item.size > 0 {
                        ProgressLine(value: min(1, Double(received) / Double(item.size)))
                            .frame(maxWidth: 220)
                        Text("\(ByteFormat.string(received)) / \(ByteFormat.string(item.size))")
                            .font(.figuresSmall)
                            .foregroundStyle(Color.ink3)
                            .contentTransition(.numericText())
                    } else {
                        Spinner(size: 22)
                    }
                    Text("Loading preview…").font(.footnote).foregroundStyle(Color.ink2)
                }
                Button("Cancel") { dismiss() }
                    .buttonStyle(PillButtonStyle(kind: .secondary, height: 38))
                    .padding(.top, 8)
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.paper)
            .task { await fetch() }
        }
    }

    private func fetch() async {
        guard let url = URL(string: item.url) else { failure = "Invalid link"; return }
        var request = URLRequest(url: url)
        for (k, v) in item.headers { request.setValue(v, forHTTPHeaderField: k) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("preview/\(item.id.uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let target = dir.appendingPathComponent(FileNames.sanitize(item.name))
            let config = URLSessionConfiguration.ephemeral
            NetworkProxy.apply(to: config)
            let session = URLSession(configuration: config)
            defer { session.finishTasksAndInvalidate() }
            let (bytes, response) = try await session.bytes(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                failure = "Failed to load (HTTP \(http.statusCode)); the link may have expired"
                return
            }
            FileManager.default.createFile(atPath: target.path, contents: nil)
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            var buffer = Data()
            buffer.reserveCapacity(1 << 20)
            var count: Int64 = 0
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= 1 << 20 {
                    try handle.write(contentsOf: buffer)
                    count += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    received = count
                }
            }
            try handle.write(contentsOf: buffer)
            received = count + Int64(buffer.count)
            local = target
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
        }
    }
}

enum OnlinePreview {
    /// Drive files that open directly in preview when tapped (the rest still download); videos the system player can't play, such as MKV and AVI, also download
    static func supports(_ name: String) -> Bool {
        switch FileNames.kind(of: name) {
        case .video, .audio: return FilePreviewView.playable.contains(FileNames.fileExtension(name).lowercased())
        case .image, .text, .document: return true
        default: return false
        }
    }
}
