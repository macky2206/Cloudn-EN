// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Upload to "My Drive": protocols based on OpenList drivers (AGPL-3.0) and SheltonZhu/115driver
public protocol DriveUploader: Sendable {
    /// Per-file size limit (bytes); nil means the server decides
    var uploadSizeLimit: Int64? { get }
    /// Upload a local file to folderId (the same folder id the "My Drive" list uses)
    func upload(_ file: URL, name: String, to folderId: String, progress: UploadProgress) async throws
}

public extension DriveUploader {
    var uploadSizeLimit: Int64? { nil }
}

public enum UploadPhase: Sendable, Equatable {
    /// Compute checksums (needed for instant upload and chunk verification)
    case hashing
    case uploading
    /// Tell the drive to merge / wait for the drive to finish processing
    case finishing
}

/// Upload progress report: stage + 0...1
public struct UploadProgress: Sendable {
    private let report: @Sendable (UploadPhase, Double) -> Void
    public init(_ report: @escaping @Sendable (UploadPhase, Double) -> Void) { self.report = report }
    public static let ignore = UploadProgress { _, _ in }

    public func callAsFunction(_ phase: UploadPhase, _ fraction: Double) { report(phase, min(1, max(0, fraction))) }

    /// Progress callback while reading the file to compute digests
    public func hashing(total: Int64) -> (Int64) -> Void {
        { done in self(.hashing, total > 0 ? Double(done) / Double(total) : 1) }
    }
}

// MARK: - Request body and transfer

/// Data to upload: a slice in memory, or a slice of a file
public enum UploadBody: Sendable {
    case data(Data)
    case file(URL, offset: Int64, length: Int64)

    var length: Int64 {
        switch self {
        case .data(let d): return Int64(d.count)
        case .file(_, _, let l): return l
        }
    }
}

extension HTTPClient {
    private static let uploader = UploadSession()

    /// Upload with a send-progress callback (bytes sent), timeout relaxed to 10 minutes. A slice from the middle of a file larger than 8MB is cut into a temp file first
    public func upload(_ request: HTTPRequest, body: UploadBody, progress: (@Sendable (Int64) -> Void)? = nil) async throws -> HTTPResponse {
        guard let url = URL(string: request.url) else { throw HTTPError.invalidURL(request.url) }
        var urlRequest = URLRequest(url: url, timeoutInterval: max(request.timeout, 600))
        urlRequest.httpMethod = request.method
        urlRequest.httpShouldHandleCookies = false
        for (k, v) in request.headers { urlRequest.setValue(v, forHTTPHeaderField: k) }
        // Without an explicit Content-Type, CFNetwork adds a form type, and the signature computed over an empty string won't match
        if urlRequest.value(forHTTPHeaderField: "Content-Type") == nil { urlRequest.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type") }
        switch body {
        case .data(let d):
            return try await Self.uploader.run(urlRequest, source: .data(d), progress: progress)
        case .file(let file, let offset, let length):
            let whole = offset == 0 && length == FileChunks.size(of: file)
            if whole { return try await Self.uploader.run(urlRequest, source: .file(file), progress: progress) }
            if length <= 8 << 20 {
                return try await Self.uploader.run(urlRequest, source: .data(try FileChunks.read(file, offset: offset, length: Int(length))), progress: progress)
            }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("cloudn-part-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: temp) }
            try FileChunks.copy(file, offset: offset, length: length, to: temp)
            return try await Self.uploader.run(urlRequest, source: .file(temp), progress: progress)
        }
    }
}

extension FileChunks {
    /// Copy a slice of a file into a new file (1MB at a time)
    static func copy(_ source: URL, offset: Int64, length: Int64, to dest: URL) throws {
        _ = FileManager.default.createFile(atPath: dest.path, contents: nil)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: dest)
        defer { try? output.close() }
        try input.seek(toOffset: UInt64(offset))
        var remaining = length
        while remaining > 0 {
            guard let d = try input.read(upToCount: Int(min(remaining, 1 << 20))), !d.isEmpty else { throw CloudnError("Failed to read file") }
            try output.write(contentsOf: d)
            remaining -= Int64(d.count)
        }
    }
}

/// Delegate-based upload session: gets send progress and receives the response body; cancels the request when the task is cancelled
final class UploadSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Source { case data(Data), file(URL) }

    private final class Handler {
        var data = Data()
        let progress: (@Sendable (Int64) -> Void)?
        let completion: (Result<HTTPResponse, Error>) -> Void
        init(progress: (@Sendable (Int64) -> Void)?, completion: @escaping (Result<HTTPResponse, Error>) -> Void) {
            self.progress = progress
            self.completion = completion
        }
    }

    private let lock = NSLock()
    private var handlers: [ObjectIdentifier: Handler] = [:]
    private var sessions: ProxyAwareSession!

    override init() {
        super.init()
        sessions = ProxyAwareSession { [unowned self] in
            let config = HTTPClient.makeConfiguration()
            config.timeoutIntervalForRequest = 600
            config.timeoutIntervalForResource = 24 * 3600
            return URLSession(configuration: config, delegate: self, delegateQueue: nil)
        }
    }

    func run(_ request: URLRequest, source: Source, progress: (@Sendable (Int64) -> Void)?) async throws -> HTTPResponse {
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<HTTPResponse, Error>) in
                let task: URLSessionUploadTask
                let session = sessions.current
                switch source {
                case .data(let d): task = session.uploadTask(with: request, from: d)
                case .file(let url): task = session.uploadTask(with: request, fromFile: url)
                }
                let handler = Handler(progress: progress) { cont.resume(with: $0) }
                lock.lock(); handlers[ObjectIdentifier(task)] = handler; lock.unlock()
                box.task = task
                if Task.isCancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
    }

    private func handler(_ task: URLSessionTask) -> Handler? {
        lock.lock(); defer { lock.unlock() }
        return handlers[ObjectIdentifier(task)]
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        handler(task)?.progress?(totalBytesSent)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); handlers[ObjectIdentifier(dataTask)]?.data.append(data); lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let h = handlers.removeValue(forKey: ObjectIdentifier(task))
        lock.unlock()
        guard let h else { return }
        if let error {
            h.completion(.failure((error as NSError).code == NSURLErrorCancelled ? CancellationError() : HTTPError.from(error)))
            return
        }
        guard let http = task.response as? HTTPURLResponse, let url = task.originalRequest?.url else {
            h.completion(.failure(HTTPError.network("no response")))
            return
        }
        h.completion(.success(HTTPClient.makeResponse(http, data: h.data, fallbackURL: url)))
    }
}

// MARK: - multipart/form-data

/// multipart/form-data: plain fields + one file field. Large files are written to a temp file before uploading, not held in memory
public struct MultipartForm: Sendable {
    public let boundary = "----CloudnBoundary" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    public var fields: [(String, String)] = []

    public init(fields: [(String, String)] = []) { self.fields = fields }

    public var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    func head(fileField: String, fileName: String, mime: String) -> Data {
        var s = ""
        for (k, v) in fields {
            s += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n"
        }
        s += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(fileName.replacingOccurrences(of: "\"", with: "'"))\"\r\n"
        s += "Content-Type: \(mime)\r\n\r\n"
        return Data(s.utf8)
    }

    var tail: Data { Data("\r\n--\(boundary)--\r\n".utf8) }

    /// Version with file content in memory (chunks, small files)
    public func body(fileField: String, fileName: String, mime: String = "application/octet-stream", content: Data) -> Data {
        head(fileField: fileField, fileName: fileName, mime: mime) + content + tail
    }

    /// Write to a temp file (whole-file upload); the caller deletes it when done
    public func write(fileField: String, fileName: String, mime: String = "application/octet-stream", file: URL) throws -> URL {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("cloudn-form-\(UUID().uuidString)")
        _ = FileManager.default.createFile(atPath: out.path, contents: nil)
        let handle = try FileHandle(forWritingTo: out)
        defer { try? handle.close() }
        try handle.write(contentsOf: head(fileField: fileField, fileName: fileName, mime: mime))
        try FileChunks.scan(file, chunkSize: 1 << 20) { _, d in try handle.write(contentsOf: d) }
        try handle.write(contentsOf: tail)
        return out
    }
}

// MARK: - Signing and small utilities

public enum UploadUtil {
    /// RFC 1123 GMT time (OSS / HTTP Date)
    public static func httpDate(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f.string(from: date)
    }

    /// Simply extract an XML tag's content (<UploadId>…</UploadId>)
    public static func xmlValue(_ tag: String, in text: String) -> String? {
        guard let a = text.range(of: "<\(tag)>"), let b = text.range(of: "</\(tag)>", range: a.upperBound..<text.endIndex) else { return nil }
        return String(text[a.upperBound..<b.lowerBound])
    }

    /// Number of chunks and the range of chunk i (from 0)
    public static func parts(size: Int64, partSize: Int64) -> [(offset: Int64, length: Int64)] {
        guard size > 0 else { return [] }
        let p = max(1, partSize)
        return stride(from: Int64(0), to: size, by: Int(p)).map { ($0, min(p, size - $0)) }
    }

    /// Object name in a URL path: percent-encode each segment, keeping /
    public static func encodePath(_ key: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~/")
        return key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
    }

    /// XML for OSS / S3 multipart completion
    public static func completeXML(_ etags: [String], s3Namespace: Bool = false) -> String {
        var s = s3Namespace ? "<CompleteMultipartUpload xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">" : "<CompleteMultipartUpload>"
        for (i, e) in etags.enumerated() { s += "<Part><PartNumber>\(i + 1)</PartNumber><ETag>\(e)</ETag></Part>" }
        return s + "</CompleteMultipartUpload>"
    }
}

/// Aliyun OSS V1 signature (AccessKey / STS temporary credentials)
public struct OSSSigner: Sendable {
    public let accessKeyId: String
    public let accessKeySecret: String
    public let securityToken: String

    public init(accessKeyId: String, accessKeySecret: String, securityToken: String = "") {
        self.accessKeyId = accessKeyId
        self.accessKeySecret = accessKeySecret
        self.securityToken = securityToken
    }

    static let signedSubResources: Set<String> = ["acl", "uploads", "location", "cors", "logging", "website", "referer", "lifecycle",
                                                  "delete", "append", "tagging", "objectMeta", "uploadId", "partNumber", "security-token",
                                                  "position", "img", "style", "styleName", "replication", "replicationProgress",
                                                  "replicationLocation", "cname", "bucketInfo", "comp", "qos", "live", "status", "vod",
                                                  "startTime", "endTime", "symlink", "x-oss-process", "response-content-type",
                                                  "response-content-language", "response-expires", "response-cache-control",
                                                  "response-content-disposition", "response-content-encoding", "udf", "udfName",
                                                  "udfImage", "udfId", "udfImageDesc", "udfApplication", "udfApplicationLog",
                                                  "restore", "callback", "callback-var", "policy", "stat", "sequential",
                                                  "x-oss-enable-sha1"]

    /// Signed request headers (with x-oss-date, security token, Authorization). query is [(key, value)]; an empty value is written as just the key
    public func headers(method: String, bucket: String, key: String, query: [(String, String)], contentType: String,
                        contentMD5: String = "", extra: [(String, String)] = [], date: Date = Date()) -> [(String, String)] {
        let d = UploadUtil.httpDate(date)
        var all = extra + [("x-oss-date", d)]
        if !securityToken.isEmpty { all.append(("x-oss-security-token", securityToken)) }
        let canonicalHeaders = all.filter { $0.0.lowercased().hasPrefix("x-oss-") }
            .map { ($0.0.lowercased(), $0.1.trimmingCharacters(in: .whitespaces)) }
            .sorted { $0.0 < $1.0 }
            .map { "\($0.0):\($0.1)\n" }.joined()
        let sub = query.filter { Self.signedSubResources.contains($0.0) }.sorted { $0.0 < $1.0 }
            .map { $0.1.isEmpty ? $0.0 : "\($0.0)=\($0.1)" }.joined(separator: "&")
        let resource = "/\(bucket)/\(key)" + (sub.isEmpty ? "" : "?" + sub)
        let toSign = "\(method)\n\(contentMD5)\n\(contentType)\n\(d)\n\(canonicalHeaders)\(resource)"
        let signature = Data(Crypto.hmac(SHA1Hasher.self, key: Array(accessKeySecret.utf8), message: Data(toSign.utf8))).base64EncodedString()
        var out = all
        out.append(("Content-Type", contentType))
        if !contentMD5.isEmpty { out.append(("Content-MD5", contentMD5)) }
        out.append(("Authorization", "OSS \(accessKeyId):\(signature)"))
        return out
    }
}

/// AWS S3 SigV4 (used when Xunlei's object storage uses the S3 protocol)
public struct S3SigV4: Sendable {
    public let accessKeyId: String
    public let secret: String
    public let sessionToken: String
    public let region: String

    public init(accessKeyId: String, secret: String, sessionToken: String = "", region: String) {
        self.accessKeyId = accessKeyId
        self.secret = secret
        self.sessionToken = sessionToken
        self.region = region
    }

    static func rfc3986(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// Returns the headers to add (host is added by URLSession itself and only takes part in signing here)
    public func headers(method: String, host: String, path: String, query: [(String, String)], payload: Data?,
                        date: Date = Date()) -> [(String, String)] {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = f.string(from: date)
        let day = String(amzDate.prefix(8))
        let payloadHash = payload.map { Crypto.hex(SHA256Hasher.digest($0)) } ?? "UNSIGNED-PAYLOAD"
        var signed: [(String, String)] = [("host", host), ("x-amz-content-sha256", payloadHash), ("x-amz-date", amzDate)]
        if !sessionToken.isEmpty { signed.append(("x-amz-security-token", sessionToken)) }
        signed.sort { $0.0 < $1.0 }
        let canonicalQuery = query.map { (Self.rfc3986($0.0), Self.rfc3986($0.1)) }.sorted { $0.0 < $1.0 }
            .map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        let canonical = [method, path, canonicalQuery, signed.map { "\($0.0):\($0.1)\n" }.joined(),
                         signed.map(\.0).joined(separator: ";"), payloadHash].joined(separator: "\n")
        let scope = "\(day)/\(region)/s3/aws4_request"
        let toSign = "AWS4-HMAC-SHA256\n\(amzDate)\n\(scope)\n" + Crypto.hex(SHA256Hasher.digest(Data(canonical.utf8)))
        var k = Crypto.hmacSHA256(key: Array(("AWS4" + secret).utf8), message: day)
        k = Crypto.hmacSHA256(key: k, message: region)
        k = Crypto.hmacSHA256(key: k, message: "s3")
        k = Crypto.hmacSHA256(key: k, message: "aws4_request")
        let signature = Crypto.hex(Crypto.hmacSHA256(key: k, message: toSign))
        var out = signed.filter { $0.0 != "host" }
        out.append(("Authorization", "AWS4-HMAC-SHA256 Credential=\(accessKeyId)/\(scope), SignedHeaders=\(signed.map(\.0).joined(separator: ";")), Signature=\(signature)"))
        return out
    }
}
