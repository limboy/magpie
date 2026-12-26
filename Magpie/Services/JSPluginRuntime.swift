import CommonCrypto
import CryptoKit
import Foundation
import JavaScriptCore
import os

/// Sandboxed `JavaScriptCore` runtime for a single track-resolver plugin.
/// Executes all JS on a dedicated serial queue and bridges `fetch`, `host.spawn`,
/// and timers asynchronously via Promises so the JS event loop never blocks.
nonisolated final class JSPluginRuntime: @unchecked Sendable {
    private struct MutableState {
        var settings: [String: String]
        var storage: [String: String]
        var allowProcess: Bool
        var isInvalidated = false
    }

    private struct PendingCall {
        let continuation: CheckedContinuation<String, Error>
        let timeout: DispatchWorkItem
    }

    let manifest: PluginManifest
    let directoryURL: URL

    private let jsQueue: DispatchQueue
    private let stateLock: OSAllocatedUnfairLock<MutableState>
    private let onStorageChange: (@Sendable ([String: String]) -> Void)?

    // Owned exclusively by `jsQueue`.
    private var vm: JSVirtualMachine?
    private var context: JSContext?
    private var nextCallID: UInt64 = 1
    private var pendingCalls: [UInt64: PendingCall] = [:]
    private var timers: [UInt64: DispatchWorkItem] = [:]
    private var nextTimerID: UInt64 = 1
    private var exportedFunctions: Set<String> = []

    private static let maxFetchBytes = 8 * 1024 * 1024
    private static let maxProcessOutputBytes = 2 * 1024 * 1024
    private static let commandSearchPaths: [String] = {
        let home = NSHomeDirectory()
        return [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.deno/bin",
            "/usr/bin",
            "/bin",
        ]
    }()

    static func isCommandAvailable(_ command: String) -> Bool {
        let fm = FileManager.default
        if command.hasPrefix("/") {
            return fm.isExecutableFile(atPath: command)
        }
        return commandSearchPaths.contains { dir in
            fm.isExecutableFile(atPath: URL(fileURLWithPath: dir).appendingPathComponent(command).path)
        }
    }

    init(
        manifest: PluginManifest,
        directoryURL: URL,
        initialState: PluginStateRecord,
        onStorageChange: (@Sendable ([String: String]) -> Void)? = nil
    ) throws {
        self.manifest = manifest
        self.directoryURL = directoryURL
        self.jsQueue = DispatchQueue(label: "com.limboy.magpie.plugin.\(manifest.id)")
        self.stateLock = OSAllocatedUnfairLock(initialState: MutableState(
            settings: initialState.settings,
            storage: initialState.storage,
            allowProcess: initialState.allowProcess
        ))
        self.onStorageChange = onStorageChange

        let entryURL = directoryURL.appendingPathComponent(manifest.main).standardizedFileURL
        let basePath = directoryURL.standardizedFileURL.path
        guard entryURL.path.hasPrefix(basePath + "/") || entryURL.path == basePath,
              FileManager.default.fileExists(atPath: entryURL.path) else {
            throw PluginHostError.entryFileNotFound(manifest.main)
        }
        let source = try String(contentsOf: entryURL, encoding: .utf8)
        try jsQueue.sync {
            try self.setupContext(source: source, fileName: manifest.main)
        }
    }

    deinit {
        invalidate()
    }

    func updateState(_ record: PluginStateRecord) {
        stateLock.withLock { state in
            state.settings = record.settings
            state.allowProcess = record.allowProcess
            state.storage = record.storage
        }
    }

    func currentSettingsAndStorage() -> (settings: [String: String], storage: [String: String]) {
        stateLock.withLock { ($0.settings, $0.storage) }
    }

    func invalidate() {
        let alreadyInvalidated = stateLock.withLock { state -> Bool in
            if state.isInvalidated { return true }
            state.isInvalidated = true
            return false
        }
        guard !alreadyInvalidated else { return }
        jsQueue.async { [weak self] in
            guard let self else { return }
            for (_, timer) in self.timers { timer.cancel() }
            self.timers.removeAll()
            let calls = self.pendingCalls
            self.pendingCalls.removeAll()
            for (_, pending) in calls {
                pending.timeout.cancel()
                pending.continuation.resume(throwing: CancellationError())
            }
            self.context = nil
            self.vm = nil
        }
    }

    func hasFunction(_ name: String) -> Bool {
        !stateLock.withLock { $0.isInvalidated } && exportedFunctions.contains(name)
    }

    /// Invokes an exported plugin function (`search`, `stream`, etc.) with a JSON object
    /// argument and resolves its returned value (sync or Promise) as a JSON string.
    func call(function name: String, argumentJSON: String, timeout seconds: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            jsQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard !self.stateLock.withLock({ $0.isInvalidated }), let ctx = self.context else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let callID = self.nextCallID
                self.nextCallID &+= 1

                let timeoutItem = DispatchWorkItem { [weak self] in
                    guard let self, let pending = self.pendingCalls.removeValue(forKey: callID) else { return }
                    pending.continuation.resume(throwing: PluginHostError.timeout(name))
                }
                self.pendingCalls[callID] = PendingCall(continuation: continuation, timeout: timeoutItem)
                self.jsQueue.asyncAfter(deadline: .now() + seconds, execute: timeoutItem)

                guard let invoke = ctx.objectForKeyedSubscript("__magpieInvoke"), !invoke.isUndefined else {
                    if let pending = self.pendingCalls.removeValue(forKey: callID) {
                        pending.timeout.cancel()
                        pending.continuation.resume(throwing: PluginHostError.scriptError("Runtime bootstrap missing"))
                    }
                    return
                }
                invoke.call(withArguments: [String(callID), name, argumentJSON])
                if let exception = ctx.exception {
                    ctx.exception = nil
                    if let pending = self.pendingCalls.removeValue(forKey: callID) {
                        pending.timeout.cancel()
                        pending.continuation.resume(throwing: PluginHostError.scriptError(exception.toString() ?? "Unknown JS error"))
                    }
                }
            }
        }
    }

    // MARK: Context Bootstrap (runs on `jsQueue`)

    private func setupContext(source: String, fileName: String) throws {
        let vm = JSVirtualMachine()
        guard let ctx = JSContext(virtualMachine: vm) else {
            throw PluginHostError.scriptError("Failed to create JavaScriptCore context")
        }
        var lastException: String?
        ctx.exceptionHandler = { _, value in
            lastException = value?.toString() ?? "JavaScript exception"
        }

        installBridges(on: ctx)

        ctx.evaluateScript(Self.bootstrapScript, withSourceURL: URL(string: "magpie://bootstrap.js"))
        if let err = lastException {
            throw PluginHostError.scriptError(err)
        }

        let wrapped = Self.wrapModuleSource(source)
        ctx.evaluateScript(wrapped, withSourceURL: directoryURL.appendingPathComponent(fileName))
        if let err = lastException {
            throw PluginHostError.scriptError(err)
        }

        // Cache exported function names once at boot so `hasFunction` never needs `jsQueue.sync`.
        if let namesVal = ctx.evaluateScript("Object.keys(globalThis.__magpiePlugin || {}).filter(function(k) { return typeof globalThis.__magpiePlugin[k] === 'function'; })"),
           let names = namesVal.toArray() as? [String] {
            self.exportedFunctions = Set(names)
        }

        // Clear boot-time error capture so runtime exceptions are logged per call instead.
        ctx.exceptionHandler = { _, _ in }
        self.vm = vm
        self.context = ctx
    }

    private func installBridges(on ctx: JSContext) {
        let callResolve: @convention(block) (String, String) -> Void = { [weak self] idStr, resultJSON in
            guard let self, let id = UInt64(idStr),
                  let pending = self.pendingCalls.removeValue(forKey: id) else { return }
            pending.timeout.cancel()
            pending.continuation.resume(returning: resultJSON)
        }
        ctx.setObject(callResolve, forKeyedSubscript: "__nativeCallResolve" as NSString)

        let callReject: @convention(block) (String, String) -> Void = { [weak self] idStr, errorMsg in
            guard let self, let id = UInt64(idStr),
                  let pending = self.pendingCalls.removeValue(forKey: id) else { return }
            pending.timeout.cancel()
            pending.continuation.resume(throwing: PluginHostError.scriptError(errorMsg))
        }
        ctx.setObject(callReject, forKeyedSubscript: "__nativeCallReject" as NSString)

        let settingGet: @convention(block) (String) -> String = { [weak self] key in
            self?.stateLock.withLock { $0.settings[key] ?? "" } ?? ""
        }
        ctx.setObject(settingGet, forKeyedSubscript: "__nativeSetting" as NSString)

        let storageGet: @convention(block) (String) -> Any = { [weak self] key in
            guard let value = self?.stateLock.withLock({ $0.storage[key] }) else { return NSNull() }
            return value
        }
        ctx.setObject(storageGet, forKeyedSubscript: "__nativeStorageGet" as NSString)

        let storageSet: @convention(block) (String, String) -> Void = { [weak self] key, value in
            guard let self else { return }
            let updated = self.stateLock.withLock { state -> [String: String] in
                state.storage[key] = value
                return state.storage
            }
            self.onStorageChange?(updated)
        }
        ctx.setObject(storageSet, forKeyedSubscript: "__nativeStorageSet" as NSString)

        let storageRemove: @convention(block) (String) -> Void = { [weak self] key in
            guard let self else { return }
            let updated = self.stateLock.withLock { state -> [String: String] in
                state.storage.removeValue(forKey: key)
                return state.storage
            }
            self.onStorageChange?(updated)
        }
        ctx.setObject(storageRemove, forKeyedSubscript: "__nativeStorageRemove" as NSString)

        let md5Hex: @convention(block) (String) -> String = { text in
            Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        ctx.setObject(md5Hex, forKeyedSubscript: "__nativeMD5" as NSString)

        let aes128EcbEncryptHex: @convention(block) (String, String) -> String = { plaintext, key in
            Self.aes128EcbEncryptHex(plaintext: plaintext, key: key) ?? ""
        }
        ctx.setObject(aes128EcbEncryptHex, forKeyedSubscript: "__nativeAES128ECBEncryptHex" as NSString)

        let aes128EcbDecryptHex: @convention(block) (String, String) -> String = { hexCiphertext, key in
            Self.aes128EcbDecryptHex(hexCiphertext: hexCiphertext, key: key) ?? ""
        }
        ctx.setObject(aes128EcbDecryptHex, forKeyedSubscript: "__nativeAES128ECBDecryptHex" as NSString)

        let base64Encode: @convention(block) (String) -> String = { text in
            Data(text.utf8).base64EncodedString()
        }
        ctx.setObject(base64Encode, forKeyedSubscript: "__nativeBtoa" as NSString)

        let base64Decode: @convention(block) (String) -> String = { text in
            guard let data = Data(base64Encoded: text) else { return "" }
            return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        }
        ctx.setObject(base64Decode, forKeyedSubscript: "__nativeAtob" as NSString)

        let setTimer: @convention(block) (Double) -> String = { [weak self] delayMs in
            guard let self else { return "0" }
            let id = self.nextTimerID
            self.nextTimerID &+= 1
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.timers.removeValue(forKey: id)
                self.context?.objectForKeyedSubscript("__magpieFireTimer")?.call(withArguments: [String(id)])
            }
            self.timers[id] = item
            let clamped = max(0, min(delayMs, 30_000))
            self.jsQueue.asyncAfter(deadline: .now() + clamped / 1000.0, execute: item)
            return String(id)
        }
        ctx.setObject(setTimer, forKeyedSubscript: "__nativeSetTimer" as NSString)

        let clearTimer: @convention(block) (String) -> Void = { [weak self] idStr in
            guard let self, let id = UInt64(idStr) else { return }
            self.timers.removeValue(forKey: id)?.cancel()
        }
        ctx.setObject(clearTimer, forKeyedSubscript: "__nativeClearTimer" as NSString)

        let nativeFetch: @convention(block) (String, String, String) -> Void = { [weak self] reqID, urlString, optionsJSON in
            self?.performFetch(reqID: reqID, urlString: urlString, optionsJSON: optionsJSON.isEmpty ? nil : optionsJSON)
        }
        ctx.setObject(nativeFetch, forKeyedSubscript: "__nativeFetch" as NSString)

        let nativeSpawn: @convention(block) (String, String, String) -> Void = { [weak self] reqID, command, argsJSON in
            self?.performSpawn(reqID: reqID, command: command, argsJSON: argsJSON.isEmpty ? nil : argsJSON)
        }
        ctx.setObject(nativeSpawn, forKeyedSubscript: "__nativeSpawn" as NSString)

        let envInfo: [String: String] = [
            "platform": "darwin",
            "arch": Self.currentArch,
            "dir": directoryURL.path,
            "pluginId": manifest.id,
        ]
        ctx.setObject(envInfo, forKeyedSubscript: "__nativeEnv" as NSString)
    }

    // MARK: Async Host Bridges

    private func performFetch(reqID: String, urlString: String, optionsJSON: String?) {
        let settings = stateLock.withLock { $0.settings }
        let allowedPatterns = manifest.permissions.network

        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            settleAsync(reqID: reqID, resultJSON: nil, error: "Invalid URL: \(urlString)")
            return
        }
        guard PluginPolicy.isHostAllowed(url.host, patterns: allowedPatterns, settings: settings) else {
            settleAsync(
                reqID: reqID,
                resultJSON: nil,
                error: PluginHostError.networkPermissionDenied(url.host ?? urlString).localizedDescription
            )
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Magpie (https://github.com/limboy/magpie)", forHTTPHeaderField: "User-Agent")

        if let optionsJSON, let optData = optionsJSON.data(using: .utf8),
           let opts = try? JSONSerialization.jsonObject(with: optData) as? [String: Any] {
            if let method = opts["method"] as? String, !method.isEmpty {
                request.httpMethod = method.uppercased()
            }
            if let headers = opts["headers"] as? [String: Any] {
                for (key, value) in headers {
                    request.setValue(String(describing: value), forHTTPHeaderField: key)
                }
            }
            if let body = opts["body"] as? String {
                request.httpBody = Data(body.utf8)
            }
        }

        let originHost = url.host?.lowercased()
        let originScheme = scheme
        Task.detached { [weak self] in
            let delegate = PluginFetchRedirectDelegate(
                allowedPatterns: allowedPatterns,
                settings: settings,
                originHost: originHost,
                originScheme: originScheme
            )
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            do {
                let (data, response) = try await session.data(for: request)
                if let blockedHost = delegate.blockedRedirectHost {
                    self?.settleAsync(
                        reqID: reqID,
                        resultJSON: nil,
                        error: PluginHostError.networkPermissionDenied(blockedHost).localizedDescription
                    )
                    return
                }
                guard data.count <= Self.maxFetchBytes else {
                    self?.settleAsync(reqID: reqID, resultJSON: nil, error: "Response exceeded 8 MB limit")
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    self?.settleAsync(reqID: reqID, resultJSON: nil, error: "Non-HTTP response")
                    return
                }
                var headersMap: [String: String] = [:]
                for (k, v) in http.allHeaderFields {
                    headersMap[String(describing: k).lowercased()] = String(describing: v)
                }
                let bodyText = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
                let payload: [String: Any] = [
                    "status": http.statusCode,
                    "ok": (200..<300).contains(http.statusCode),
                    "url": http.url?.absoluteString ?? urlString,
                    "headers": headersMap,
                    "body": bodyText,
                ]
                let jsonData = try JSONSerialization.data(withJSONObject: payload)
                let json = String(data: jsonData, encoding: .utf8) ?? "{}"
                self?.settleAsync(reqID: reqID, resultJSON: json, error: nil)
            } catch {
                self?.settleAsync(reqID: reqID, resultJSON: nil, error: error.localizedDescription)
            }
        }
    }

    private func performSpawn(reqID: String, command: String, argsJSON: String?) {
        let allowProcess = stateLock.withLock { $0.allowProcess }
        guard allowProcess, PluginPolicy.isCommandAllowed(command, patterns: manifest.permissions.process) else {
            settleAsync(
                reqID: reqID,
                resultJSON: nil,
                error: PluginHostError.processPermissionDenied(command).localizedDescription
            )
            return
        }
        guard let executableURL = resolveExecutable(command) else {
            settleAsync(reqID: reqID, resultJSON: nil, error: "Command not found: \(command)")
            return
        }
        var args: [String] = []
        if let argsJSON, let data = argsJSON.data(using: .utf8),
           let parsed = try? JSONDecoder().decode([String].self, from: data) {
            args = parsed
        }

        Task.detached { [weak self] in
            let process = Process()
            process.executableURL = executableURL
            process.arguments = args
            var env = ProcessInfo.processInfo.environment
            let existingPath = env["PATH"] ?? ""
            var pathEntries = Self.commandSearchPaths
            // Include any nvm node bin if present so yt-dlp JS challenges work from GUI launches.
            let nvmDir = "\(NSHomeDirectory())/.nvm/versions/node"
            if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmDir) {
                for ver in versions.sorted().reversed().prefix(2) {
                    pathEntries.append("\(nvmDir)/\(ver)/bin")
                }
            }
            if !existingPath.isEmpty {
                pathEntries.append(contentsOf: existingPath.split(separator: ":").map(String.init))
            }
            var dedupedPath: [String] = []
            var seenPath = Set<String>()
            for entry in pathEntries where !entry.isEmpty && seenPath.insert(entry).inserted {
                dedupedPath.append(entry)
            }
            env["PATH"] = dedupedPath.joined(separator: ":")
            process.environment = env
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            do {
                try process.run()
            } catch {
                self?.settleAsync(reqID: reqID, resultJSON: nil, error: error.localizedDescription)
                return
            }

            let timedOut = OSAllocatedUnfairLock(initialState: false)
            let killer = DispatchWorkItem {
                if process.isRunning {
                    timedOut.withLock { $0 = true }
                    process.terminate()
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: killer)

            let outData = Self.readBounded(stdoutPipe.fileHandleForReading, limit: Self.maxProcessOutputBytes)
            let errData = Self.readBounded(stderrPipe.fileHandleForReading, limit: Self.maxProcessOutputBytes)
            process.waitUntilExit()
            killer.cancel()

            if timedOut.withLock({ $0 }) {
                self?.settleAsync(reqID: reqID, resultJSON: nil, error: PluginHostError.timeout("command \(command)").localizedDescription)
                return
            }

            let payload: [String: Any] = [
                "status": Int(process.terminationStatus),
                "stdout": String(data: outData, encoding: .utf8) ?? "",
                "stderr": String(data: errData, encoding: .utf8) ?? "",
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let json = String(data: data, encoding: .utf8) {
                self?.settleAsync(reqID: reqID, resultJSON: json, error: nil)
            } else {
                self?.settleAsync(reqID: reqID, resultJSON: nil, error: "Failed to encode command output")
            }
        }
    }

    private func settleAsync(reqID: String, resultJSON: String?, error: String?) {
        jsQueue.async { [weak self] in
            guard let self, !self.stateLock.withLock({ $0.isInvalidated }), let ctx = self.context else { return }
            if let error {
                ctx.objectForKeyedSubscript("__magpieRejectAsync")?.call(withArguments: [reqID, error])
            } else {
                ctx.objectForKeyedSubscript("__magpieResolveAsync")?.call(withArguments: [reqID, resultJSON ?? "null"])
            }
        }
    }

    private func resolveExecutable(_ command: String) -> URL? {
        let fm = FileManager.default
        if command.contains("/") {
            let candidate = command.hasPrefix("/")
                ? URL(fileURLWithPath: command).standardizedFileURL
                : directoryURL.appendingPathComponent(command).standardizedFileURL
            if !command.hasPrefix("/") {
                let root = directoryURL.standardizedFileURL.path
                guard candidate.path.hasPrefix(root + "/") else { return nil }
            }
            return fm.isExecutableFile(atPath: candidate.path) ? candidate : nil
        }
        for dir in Self.commandSearchPaths {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(command)
            if fm.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private static func readBounded(_ handle: FileHandle, limit: Int) -> Data {
        var result = Data()
        while result.count < limit {
            let chunk = (try? handle.read(upToCount: min(65536, limit - result.count))) ?? Data()
            if chunk.isEmpty { break }
            result.append(chunk)
        }
        return result
    }

    private static func aes128EcbEncryptHex(plaintext: String, key: String) -> String? {
        let keyData = Data(key.utf8)
        let inputData = Data(plaintext.utf8)
        guard keyData.count == kCCKeySizeAES128 else { return nil }
        let outCapacity = inputData.count + kCCBlockSizeAES128
        var outBytes = [UInt8](repeating: 0, count: outCapacity)
        var outLength = 0
        let status = keyData.withUnsafeBytes { keyPtr in
            inputData.withUnsafeBytes { inPtr in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode),
                    keyPtr.baseAddress,
                    keyData.count,
                    nil,
                    inPtr.baseAddress,
                    inputData.count,
                    &outBytes,
                    outCapacity,
                    &outLength
                )
            }
        }
        guard status == kCCSuccess else { return nil }
        return outBytes.prefix(outLength).map { String(format: "%02X", $0) }.joined()
    }

    private static func aes128EcbDecryptHex(hexCiphertext: String, key: String) -> String? {
        let keyData = Data(key.utf8)
        guard keyData.count == kCCKeySizeAES128, let inputData = Self.dataFromHex(hexCiphertext) else { return nil }
        let outCapacity = inputData.count + kCCBlockSizeAES128
        var outBytes = [UInt8](repeating: 0, count: outCapacity)
        var outLength = 0
        let status = keyData.withUnsafeBytes { keyPtr in
            inputData.withUnsafeBytes { inPtr in
                CCCrypt(
                    CCOperation(kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode),
                    keyPtr.baseAddress,
                    keyData.count,
                    nil,
                    inPtr.baseAddress,
                    inputData.count,
                    &outBytes,
                    outCapacity,
                    &outLength
                )
            }
        }
        guard status == kCCSuccess else { return nil }
        return String(bytes: outBytes.prefix(outLength), encoding: .utf8)
    }

    private static func dataFromHex(_ hex: String) -> Data? {
        let chars = Array(hex.trimmingCharacters(in: .whitespacesAndNewlines))
        guard chars.count % 2 == 0 else { return nil }
        var data = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            let pair = String(chars[i...i + 1])
            guard let byte = UInt8(pair, radix: 16) else { return nil }
            data.append(byte)
            i += 2
        }
        return data
    }

    private static var currentArch: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "unknown"
        #endif
    }

    // MARK: Module Preprocessing & JS Bootstrap

    /// Adapts both CommonJS (`module.exports = ...`) and lightweight ESM
    /// (`export async function search(...)`, `export function stream(...)`, `export default ...`).
    static func wrapModuleSource(_ raw: String) -> String {
        var transformed = raw
        var exportedNames: [String] = []

        // `export async function foo(` -> `async function foo(`
        transformed = transformed.replacing(/(?m)^(\s*)export\s+((?:async\s+)?function\s+([A-Za-z_$][A-Za-z0-9_$]*))/) { match in
            exportedNames.append(String(match.output.3))
            return "\(match.output.1)\(match.output.2)"
        }

        // `export const/let/var foo =` -> `const/let/var foo =`
        transformed = transformed.replacing(/(?m)^(\s*)export\s+((?:const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*))/) { match in
            exportedNames.append(String(match.output.3))
            return "\(match.output.1)\(match.output.2)"
        }

        // `export default ...` -> `module.exports = ...`
        transformed = transformed.replacing(/(?m)^(\s*)export\s+default\s+/) { match in
            "\(match.output.1)module.exports = "
        }

        let autoExports = exportedNames
            .map { "if (typeof \($0) !== 'undefined') exports.\($0) = \($0);" }
            .joined(separator: "\n")

        return """
        (function() {
          var module = { exports: {} };
          var exports = module.exports;
          \(transformed)
          \(autoExports)
          globalThis.__magpiePlugin = module.exports;
        })();
        """
    }

    private static let bootstrapScript = """
    (function() {
      var asyncCallbacks = Object.create(null);
      var asyncSeq = 1;
      var timerCallbacks = Object.create(null);

      globalThis.__magpieResolveAsync = function(id, json) {
        var cb = asyncCallbacks[id];
        if (!cb) return;
        delete asyncCallbacks[id];
        try {
          cb.resolve(JSON.parse(json));
        } catch (e) {
          cb.reject(e);
        }
      };

      globalThis.__magpieRejectAsync = function(id, message) {
        var cb = asyncCallbacks[id];
        if (!cb) return;
        delete asyncCallbacks[id];
        cb.reject(new Error(message || "Host call failed"));
      };

      globalThis.__magpieFireTimer = function(id) {
        var fn = timerCallbacks[id];
        if (!fn) return;
        delete timerCallbacks[id];
        try { fn(); } catch (_) {}
      };

      globalThis.setTimeout = function(fn, delay) {
        var args = Array.prototype.slice.call(arguments, 2);
        var id = __nativeSetTimer(Number(delay) || 0);
        timerCallbacks[id] = function() { fn.apply(null, args); };
        return id;
      };

      globalThis.clearTimeout = function(id) {
        delete timerCallbacks[String(id)];
        __nativeClearTimer(String(id));
      };

      globalThis.btoa = function(s) { return __nativeBtoa(String(s)); };
      globalThis.atob = function(s) { return __nativeAtob(String(s)); };

      globalThis.console = {
        log: function() {},
        warn: function() {},
        error: function() {},
        info: function() {}
      };

      function URLSearchParams(init) {
        this._entries = [];
        if (typeof init === "string") {
          var s = init.charAt(0) === "?" ? init.slice(1) : init;
          if (s) {
            var parts = s.split("&");
            for (var i = 0; i < parts.length; i++) {
              if (!parts[i]) continue;
              var eq = parts[i].indexOf("=");
              var k = eq >= 0 ? parts[i].slice(0, eq) : parts[i];
              var v = eq >= 0 ? parts[i].slice(eq + 1) : "";
              this._entries.push([decodeURIComponent(k.replace(/\\+/g, " ")), decodeURIComponent(v.replace(/\\+/g, " "))]);
            }
          }
        } else if (init && typeof init === "object") {
          var keys = Object.keys(init);
          for (var j = 0; j < keys.length; j++) {
            this._entries.push([String(keys[j]), String(init[keys[j]])]);
          }
        }
      }
      URLSearchParams.prototype.append = function(k, v) { this._entries.push([String(k), String(v)]); };
      URLSearchParams.prototype.set = function(k, v) {
        var key = String(k), val = String(v), replaced = false, next = [];
        for (var i = 0; i < this._entries.length; i++) {
          if (this._entries[i][0] === key) {
            if (!replaced) { next.push([key, val]); replaced = true; }
          } else {
            next.push(this._entries[i]);
          }
        }
        if (!replaced) next.push([key, val]);
        this._entries = next;
      };
      URLSearchParams.prototype.get = function(k) {
        for (var i = 0; i < this._entries.length; i++) {
          if (this._entries[i][0] === String(k)) return this._entries[i][1];
        }
        return null;
      };
      URLSearchParams.prototype.delete = function(k) {
        this._entries = this._entries.filter(function(e) { return e[0] !== String(k); });
      };
      URLSearchParams.prototype.toString = function() {
        return this._entries.map(function(e) {
          return encodeURIComponent(e[0]) + "=" + encodeURIComponent(e[1]);
        }).join("&");
      };
      globalThis.URLSearchParams = URLSearchParams;

      function URL(input, base) {
        var raw = String(input);
        if (base && !/^[a-zA-Z][a-zA-Z0-9+.-]*:\\/\\//.test(raw)) {
          var b = String(base).replace(/\\/+$/, "");
          raw = raw.charAt(0) === "/" ? b + raw : b + "/" + raw;
        }
        var m = raw.match(/^([a-zA-Z][a-zA-Z0-9+.-]*:)\\/\\/([^\\/?#]+)([^?#]*)(\\?[^#]*)?(#.*)?$/);
        if (!m) throw new TypeError("Invalid URL: " + raw);
        this.protocol = m[1].toLowerCase();
        this.host = m[2];
        var colon = this.host.lastIndexOf(":");
        this.hostname = colon >= 0 ? this.host.slice(0, colon) : this.host;
        this.port = colon >= 0 ? this.host.slice(colon + 1) : "";
        this.origin = this.protocol + "//" + this.host;
        this.pathname = m[3] || "/";
        this.hash = m[5] || "";
        this.searchParams = new URLSearchParams(m[4] || "");
      }
      Object.defineProperty(URL.prototype, "search", {
        get: function() { var q = this.searchParams.toString(); return q ? "?" + q : ""; },
        set: function(v) { this.searchParams = new URLSearchParams(String(v || "")); }
      });
      URL.prototype.toString = function() {
        return this.origin + this.pathname + this.search + this.hash;
      };
      globalThis.URL = URL;

      globalThis.fetch = function(url, options) {
        return new Promise(function(resolve, reject) {
          var id = String(asyncSeq++);
          asyncCallbacks[id] = {
            resolve: function(res) {
              var headersObj = res.headers || {};
              resolve({
                ok: !!res.ok,
                status: res.status || 0,
                url: res.url || String(url),
                headers: {
                  get: function(name) { return headersObj[String(name).toLowerCase()] || null; }
                },
                text: function() { return Promise.resolve(res.body || ""); },
                json: function() {
                  try { return Promise.resolve(JSON.parse(res.body || "null")); }
                  catch (e) { return Promise.reject(e); }
                }
              });
            },
            reject: reject
          };
          var optsJSON = options ? JSON.stringify(options) : "";
          __nativeFetch(id, String(url), optsJSON);
        });
      };

      globalThis.host = {
        platform: __nativeEnv.platform,
        arch: __nativeEnv.arch,
        dir: __nativeEnv.dir,
        setting: function(key) { return __nativeSetting(String(key)); },
        storage: {
          get: function(key) {
            var v = __nativeStorageGet(String(key));
            if (v === null || typeof v === "undefined") return null;
            try { return JSON.parse(v); } catch (_) { return v; }
          },
          set: function(key, value) {
            __nativeStorageSet(String(key), typeof value === "string" ? value : JSON.stringify(value));
          },
          remove: function(key) { __nativeStorageRemove(String(key)); }
        },
        crypto: {
          md5: function(text) { return __nativeMD5(String(text)); },
          aes128EcbEncryptHex: function(plaintext, key) { return __nativeAES128ECBEncryptHex(String(plaintext), String(key)); },
          aes128EcbDecryptHex: function(hexCiphertext, key) { return __nativeAES128ECBDecryptHex(String(hexCiphertext), String(key)); }
        },
        spawn: function(command, args) {
          return new Promise(function(resolve, reject) {
            var id = String(asyncSeq++);
            asyncCallbacks[id] = { resolve: resolve, reject: reject };
            __nativeSpawn(id, String(command), JSON.stringify(Array.isArray(args) ? args.map(String) : []));
          });
        }
      };

      globalThis.__magpieInvoke = function(callID, fnName, argJSON) {
        try {
          var plugin = globalThis.__magpiePlugin || {};
          var fn = plugin[fnName];
          if (typeof fn !== "function") {
            __nativeCallReject(callID, "Plugin does not export " + fnName + "()");
            return;
          }
          var arg = JSON.parse(argJSON);
          Promise.resolve(fn(arg)).then(
            function(value) {
              try {
                __nativeCallResolve(callID, JSON.stringify(typeof value === "undefined" ? null : value));
              } catch (e) {
                __nativeCallReject(callID, "Return value is not JSON serializable");
              }
            },
            function(err) {
              __nativeCallReject(callID, err && err.message ? String(err.message) : String(err));
            }
          );
        } catch (err) {
          __nativeCallReject(callID, err && err.message ? String(err.message) : String(err));
        }
      };
    })();
    """
}

/// Enforces `permissions.network` across HTTP redirects and strips sensitive headers on cross-origin hops.
nonisolated private final class PluginFetchRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private static let sensitiveHeaders: Set<String> = ["cookie", "authorization", "referer"]

    private let allowedPatterns: [String]
    private let settings: [String: String]
    private let originHost: String?
    private let originScheme: String?
    private let blocked = OSAllocatedUnfairLock<String?>(initialState: nil)

    var blockedRedirectHost: String? { blocked.withLock { $0 } }

    init(allowedPatterns: [String], settings: [String: String], originHost: String?, originScheme: String?) {
        self.allowedPatterns = allowedPatterns
        self.settings = settings
        self.originHost = originHost
        self.originScheme = originScheme
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let nextHost = request.url?.host
        guard PluginPolicy.isHostAllowed(nextHost, patterns: allowedPatterns, settings: settings) else {
            blocked.withLock { $0 = nextHost ?? request.url?.absoluteString ?? "unknown" }
            completionHandler(nil)
            return
        }
        var next = request
        if nextHost?.lowercased() != originHost || request.url?.scheme?.lowercased() != originScheme {
            for key in (next.allHTTPHeaderFields ?? [:]).keys where Self.sensitiveHeaders.contains(key.lowercased()) {
                next.setValue(nil, forHTTPHeaderField: key)
            }
        }
        completionHandler(next)
    }
}
