// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// "Drive update": find the install package inside cloud-drive share links attached to release notes (based on YunX's "drive update")
public enum UpdatePackage {
    /// All cloud-drive shares in the release notes (detected line by line; an access code on the same line goes with the link)
    public static func shares(in notes: String) -> [ParsedShare] {
        var seen = Set<String>()
        var out: [ParsedShare] = []
        for line in notes.split(whereSeparator: \.isNewline) {
            // A line may contain several links: split on http and detect each segment (segment = link + the text after it)
            let parts = String(line).components(separatedBy: "http")
            for i in parts.indices.dropFirst() {
                guard let share = ShareLinkParser.parse("http" + parts[i]), share.platform.isResolvable,
                      seen.insert(share.url).inserted else { continue }
                // The access code may also come before the link ("Access code: abcd Xunlei: https://…")
                let pwd = share.pwd ?? ShareLinkParser.textPassword(in: parts[i - 1])
                out.append(ParsedShare(shareId: share.shareId, pwd: pwd, platform: share.platform, url: share.url))
            }
        }
        return out
    }

    /// Find the install package in a share: expand folders level by level (at most maxDepth levels, maxFolders folders) and take the largest .ipa
    public static func findPackage(resolver: ShareResolver, session: ShareSession, extensions: [String] = ["ipa"],
                                   maxDepth: Int = 6, maxFolders: Int = 60) async throws -> ShareFile? {
        var queue: [(id: String, depth: Int)] = [(session.rootId, 0)]
        var visited = 0
        var best: ShareFile?
        while !queue.isEmpty, visited < maxFolders {
            let (id, depth) = queue.removeFirst()
            visited += 1
            for f in try await resolver.list(session, dirId: id) {
                if f.isDirectory {
                    if depth + 1 <= maxDepth { queue.append((f.fid, depth + 1)) }
                } else if extensions.contains(FileNames.fileExtension(f.name).lowercased()), f.size > (best?.size ?? -1) {
                    best = f
                }
            }
        }
        return best
    }
}
