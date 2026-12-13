// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on yt-dlp's (Unlicense) YouTube signature / n-parameter solving (jsc/_builtin/ejs.py + yt-dlp/ejs solver scripts).
import Foundation
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif

/// Two kinds of JS challenges in YouTube playback URLs:
/// - sig: the encrypted signature `s` in `signatureCipher`, which once solved is added back to the URL as the `sp` (default signature) parameter;
/// - n: the `n` parameter in the URL; without transforming it you get throttled or even a straight 403.
///
/// Same approach as yt-dlp's current EJS solver: download the player base.js, parse it into a syntax tree with the embedded meriyah,
/// remove top-level side-effect calls, find the URL-processing function containing `X.set("alr","yes")`, then run the whole player
/// in JavaScriptCore and use it to transform challenge values into results. The preprocessed player is cached in memory per player version,
/// so each version is parsed only once. Platforms without JavaScriptCore (Linux) report unsupported directly.
enum YouTubeSignature {
    struct Solution: Sendable, Equatable {
        var sig: [String: String] = [:]
        var n: [String: String] = [:]
    }

    static let cache = YouTubePlayerCache()

    static var isSupported: Bool {
        #if canImport(JavaScriptCore)
        return true
        #else
        return false
        #endif
    }

    static let unsupportedError = VideoParseError(.unsupported, "JavaScript can't run on this platform, so the YouTube playback URL signature can't be solved")

    /// Solve a batch of challenges. When `playerJS` is empty, the cache must already hold the preprocessed player for that version.
    static func solve(playerID: String, playerJS: String?, sig: [String], n: [String]) async throws -> Solution {
        let sigs = Array(Set(sig)).sorted()
        let ns = Array(Set(n)).sorted()
        if sigs.isEmpty && ns.isEmpty { return Solution() }
        guard isSupported else { throw unsupportedError }

        var player = ""
        var preprocessed = false
        if let cached = cache.preprocessed(for: playerID) {
            player = cached
            preprocessed = true
        } else if let js = playerJS, !js.isEmpty {
            player = js
        } else {
            throw VideoParseError(.unknown, "Missing the YouTube player script; can't solve the signature")
        }

        let (request, types) = requestJSON(sig: sigs, n: ns)
        let output = try await evaluate(playerID: playerID, player: player, preprocessed: preprocessed, request: request)
        let parsed = try parseOutput(output, types: types)
        if !preprocessed, !parsed.preprocessed.isEmpty {
            cache.storePreprocessed(parsed.preprocessed, for: playerID)
        }
        return parsed.solution
    }

    // MARK: Pure logic

    /// The request passed to the solver script (without the player itself); returns the JSON text and the order of request types
    static func requestJSON(sig: [String], n: [String]) -> (String, [String]) {
        var requests: [[String: Any]] = []
        var types: [String] = []
        if !sig.isEmpty {
            requests.append(["type": "sig", "challenges": sig])
            types.append("sig")
        }
        if !n.isEmpty {
            requests.append(["type": "n", "challenges": n])
            types.append("n")
        }
        let data = JSON.serialize(["requests": requests])
        return (String(decoding: data, as: UTF8.self), types)
    }

    /// Parse the solver script's output: `{"type":"result","responses":[{"type":"result","data":{challenge:result}}|{"type":"error",...}],"preprocessed_player":"..."}`
    static func parseOutput(_ text: String, types: [String]) throws -> (solution: Solution, preprocessed: String) {
        guard let json = JSON(text: text) else { throw VideoParseError(.unknown, "Couldn't parse the YouTube signature solver output") }
        if json["type"].string == "error" {
            throw VideoParseError(.unknown, "YouTube signature solving failed: \(String(json["error"].string.prefix(200)))")
        }
        var solution = Solution()
        let responses = json["responses"].array
        for (i, type) in types.enumerated() where i < responses.count {
            let response = responses[i]
            guard response["type"].string == "result" else { continue }
            let data = response["data"]
            var map: [String: String] = [:]
            for key in data.keys {
                let value = data[key].string
                if !value.isEmpty { map[key] = value }
            }
            if type == "sig" { solution.sig = map } else { solution.n = map }
        }
        return (solution, json["preprocessed_player"].string)
    }

    /// Glue executed in JS: equivalent to what yt-dlp pipes to deno/node's stdin, except inputs go through globals instead of source concatenation
    static let glueScript = #"""
    var __cloudnInput = JSON.parse(__cloudnRequest);
    if (__cloudnPreprocessed === "1") {
        __cloudnInput.type = "preprocessed";
        __cloudnInput.preprocessed_player = __cloudnPlayer;
    } else {
        __cloudnInput.type = "player";
        __cloudnInput.player = __cloudnPlayer;
        __cloudnInput.output_preprocessed = true;
    }
    JSON.stringify(jsc(__cloudnInput));
    """#

    private static let queue = DispatchQueue(label: "cloudn.youtube.jsc", qos: .userInitiated)
    #if canImport(JavaScriptCore)
    nonisolated(unsafe) private static var sharedContext: JSContext?
    #endif

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    }

    /// JS execution is synchronous and CPU-heavy (first parse of base.js takes about 1–3 seconds), so it runs on a dedicated serial queue, off the cooperative thread pool;
    /// the JSContext with the solver libraries (meriyah / astring) loaded is reused, and if the same version finished preprocessing while queued, that result is reused
    static func evaluate(playerID: String, player: String, preprocessed: Bool, request: String) async throws -> String {
        try Task.checkCancellation()
        let flag = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                queue.async {
                    if flag.isCancelled {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        var activePlayer = player
                        var isPreprocessed = preprocessed
                        if !isPreprocessed, let cached = cache.preprocessed(for: playerID) {
                            activePlayer = cached
                            isPreprocessed = true
                        }
                        let text = try YouTubeSignature.evaluateSync(player: activePlayer, preprocessed: isPreprocessed, request: request)
                        cont.resume(returning: text)
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    #if canImport(JavaScriptCore)
    private static func preparedContext() throws -> JSContext {
        if let cached = sharedContext {
            cached.exception = nil
            return cached
        }
        guard let context = JSContext() else { throw VideoParseError(.unknown, "Couldn't create a JavaScript runtime") }
        let setup = YouTubeSolverScripts.lib + "\nObject.assign(globalThis, lib);\n" + YouTubeSolverScripts.core
        _ = context.evaluateScript(setup)
        if let e = context.exception {
            throw VideoParseError(.unknown, "Failed to load the YouTube signature solver script: \(e.toString() ?? "")")
        }
        sharedContext = context
        return context
    }

    static func evaluateSync(player: String, preprocessed: Bool, request: String) throws -> String {
        let context = try preparedContext()
        defer {
            context.setObject(nil, forKeyedSubscript: "__cloudnPlayer" as NSString)
            context.setObject(nil, forKeyedSubscript: "__cloudnRequest" as NSString)
            context.setObject(nil, forKeyedSubscript: "__cloudnInput" as NSString)
        }
        context.setObject(player, forKeyedSubscript: "__cloudnPlayer" as NSString)
        context.setObject(preprocessed ? "1" : "0", forKeyedSubscript: "__cloudnPreprocessed" as NSString)
        context.setObject(request, forKeyedSubscript: "__cloudnRequest" as NSString)
        let value = context.evaluateScript(glueScript)
        if let e = context.exception {
            let message = String((e.toString() ?? "").prefix(200))
            sharedContext = nil
            throw VideoParseError(.unknown, "YouTube signature solving failed (the player structure may have changed): \(message)")
        }
        guard let value, value.isString, let text = value.toString() else {
            sharedContext = nil
            throw VideoParseError(.unknown, "The YouTube signature solver script produced no output")
        }
        return text
    }
    #else
    static func evaluateSync(player: String, preprocessed: Bool, request: String) throws -> String {
        throw unsupportedError
    }
    #endif
}

/// Player script cache: only the most recent version is kept (base.js and the preprocessed result are about 2–3 MB each)
final class YouTubePlayerCache: @unchecked Sendable {
    private let lock = NSLock()
    private var playerID = ""
    private var js: String?
    private var preprocessed: String?
    private var timestamp = 0

    func playerJS(for id: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return id == playerID ? js : nil
    }

    func preprocessed(for id: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return id == playerID ? preprocessed : nil
    }

    func signatureTimestamp(for id: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return id == playerID && timestamp > 0 ? timestamp : nil
    }

    func storePlayer(_ code: String, timestamp sts: Int, for id: String) {
        lock.lock(); defer { lock.unlock() }
        if id != playerID {
            playerID = id
            preprocessed = nil
        }
        js = code
        timestamp = sts
    }

    /// Once the preprocessed result is in hand the original base.js is no longer needed (the signature timestamp is stored separately), so release it
    func storePreprocessed(_ code: String, for id: String) {
        lock.lock(); defer { lock.unlock() }
        if id != playerID {
            playerID = id
            timestamp = 0
        }
        preprocessed = code
        js = nil
    }
}
