import Foundation
import Darwin
import MLX
import Cmlx
import MLXAudioSTT
import SmallMGEMM
import VellaWorkerSupport
import VellaWire

enum InjectedFault: Error { case load, optimized, stock }

/// A transcription request's own settings (the API's `language`, `prompt` and `vocabulary`), sent as `options`.
/// Absent fields keep the defaults: the language as spoken, no context, the user's vocabulary.json.
/// `words`: vocabulary words added for this request only (on top of vocabulary.json, or alone when it is off).
struct RequestOptions: Equatable {
    var language: String?
    var prompt: String?
    var vocabulary = true
    var words: [String] = []

    /// nil when `value` is absent; throws when it is not an object of known, well-typed fields.
    init?(json value: Any?) throws {
        guard let value else { return nil }
        guard let object = value as? [String: Any], Set(object.keys).isSubset(of: ["language", "prompt", "vocabulary", "words"]) else { throw RequestError.invalid }
        if let raw = object["language"] {
            guard let code = raw as? String, (1...16).contains(code.count) else { throw RequestError.invalid }
            language = code
        }
        if let raw = object["prompt"] {
            guard let text = raw as? String, text.utf8.count <= 16 * 1024 else { throw RequestError.invalid }
            prompt = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }
        if let raw = object["vocabulary"] {
            guard let flag = raw as? Bool else { throw RequestError.invalid }
            vocabulary = flag
        }
        if let raw = object["words"] {
            guard let list = raw as? [String], list.count <= 64,
                list.allSatisfy({ !$0.isEmpty && $0.count <= 64 && $0.allSatisfy(\.isLetter) })
            else { throw RequestError.invalid }
            words = list
        }
    }
    init(language: String? = nil, prompt: String? = nil, vocabulary: Bool = true, words: [String] = []) {
        self.language = language; self.prompt = prompt; self.vocabulary = vocabulary; self.words = words
    }

    /// The vocabulary this request uses: vocabulary.json (or none when off) plus its own words, new ones only. Words
    /// that would go past the file's 128-word limit refuse the request; they are never dropped.
    func effectiveVocabulary(base: ParakeetVocabulary) throws -> ParakeetVocabulary {
        var out = vocabulary ? base : ParakeetVocabulary()
        for word in words where !out.words.contains(where: { $0.lowercased() == word.lowercased() }) {
            out.words.append(word)
        }
        guard out.words.count <= 128 else { throw RequestError.invalid }
        return out
    }

    /// Which settings an architecture can apply. The app refuses the rest before any work (`TranscriptionControls`);
    /// the worker refuses them too, so no option is ever silently dropped.
    static func unsupported(_ options: RequestOptions, architecture: Architecture?) -> String? {
        let language: Bool, prompt: Bool
        switch architecture {
        case .whisper?, .qwen3ASR?: (language, prompt) = (true, false)
        case .nemotronTranscribe?, .stub?: (language, prompt) = (true, true)
        default: (language, prompt) = (false, false)
        }
        if options.language != nil, !language { return "language" }
        if options.prompt != nil, !prompt { return "prompt" }
        if !options.words.isEmpty, !(architecture == .parakeet || architecture == .nemotronTranscribe || architecture == .stub) { return "words" }
        // Nemotron's prompt replaces the word list, so added words would never reach it.
        if !options.words.isEmpty, options.prompt != nil { return "words with prompt" }
        // Qwen3-ASR and Nemotron's prompt take the language's English name; a code without one cannot be applied.
        if let code = options.language, architecture == .qwen3ASR || architecture == .nemotronTranscribe,
            NemotronTranscribePrompt.languageName(code) == nil
        {
            return "language \(code)"
        }
        return nil
    }
    /// Whisper's tokens are base codes: "pt-BR" → "pt".
    static func baseCode(_ code: String) -> String {
        String(code.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? Substring(code))
    }
}

/// Exactly one stock attempt. Errors in preparation or stock propagate; neither can re-enter optimized execution.
enum StockFallback {
    static func run<T>(optimized: () throws -> T, prepareStock: (Error) throws -> Void, stock: () throws -> T) throws -> T {
        do { return try optimized() } catch {
            try prepareStock(error)
            return try stock()
        }
    }
}

/// One worker process serves one model at a time. The app runs one process per loaded model, so unloading is
/// normally the process exiting; `unload` also works in place (load → unload returns MLX memory to baseline).
/// Every change pushes one `{"status": …}` line before its response.
final class Worker {
    var model: (any STTGenerationModel)?
    var path: URL?
    var push: (([String: Any]) -> Void)?
    private var architecture: Architecture?
    private var vocabularyError: String?
    private var loadSeconds: Double?
    /// nil = optimized path active; otherwise why the model runs on stock MLX.
    private var stockReason: String? = "No model loaded."
    private var optimizations: [String: Bool] = [:]
    /// Tolerant components the gate left off for this model (component → why its self-test failed).
    private var disabledComponents: [String: String] = [:]
    private var gateURL: URL?
    #if VELLA_QUALIFICATION
        var qualificationRetirement: [String: Any] = [:]
    #endif
    // MLX 0.32.2's compile cache is thread_local, not process-global. Async
    // requests can migrate between Swift executor threads. Retain weak handles
    // to every cache actually used, then clear those exact caches on retirement.
    private var compilationCaches: [UInt64: mlx_compile_cache] = [:]
    private func clearCompilationCaches() {
        for cache in compilationCaches.values {
            mlx_detail_compile_clear_cache(cache)
            mlx_compile_cache_free(cache)
        }
        compilationCaches.removeAll()
    }
    private func trackCompilationCache() {
        var threadID: UInt64 = 0
        pthread_threadid_np(nil, &threadID)
        guard compilationCaches[threadID] == nil else { return }
        // Bounded even under executor thread churn; no generation is in flight here.
        if compilationCaches.count == 64 { clearCompilationCaches() }
        var cache = mlx_compile_cache_new()
        mlx_detail_compile_cache(&cache)
        compilationCaches[threadID] = cache
    }
    /// After each successful transcription request: keep MLX's buffer cache for the next request instead of clearing
    /// it, which made every request re-allocate its buffers. Exact; Parakeet Ultra BF16 v2-mini 464.2 → 485.4×,
    /// segment p50 15.1 → 14.4 ms, GPU J equal (lab/models/Parakeet/L3-keepcache.md). The idle cache is at most
    /// `cacheBytes`: the allocator's own limit can be overshot by the last buffer freed, so `cleanup` trims it
    /// (`BufferCache.bound`). A failed request, load, unload and `trim` still clear it;
    /// `VELLA_DICTATION_KEEP_CACHE=0` restores the per-request clear.
    static let keepCacheBetweenRequests = keepCache(environment: ProcessInfo.processInfo.environment)
    static func keepCache(environment: [String: String]) -> Bool { environment["VELLA_DICTATION_KEEP_CACHE"] != "0" }
    func cleanup(keepCache: Bool = false) throws {
        try withError {
            Stream.gpu.synchronize()
            if keepCache { BufferCache.bound(limit: cacheBytes) } else { Memory.clearCache() }
        }
    }
    func release() throws {
        #if VELLA_QUALIFICATION
            let references = qualificationReferences(model)
            let cacheThreads = Array(compilationCaches.keys)
        #endif
        model = nil; path = nil; architecture = nil; loadSeconds = nil; gateURL = nil; vocabularyError = nil
        stockReason = "No model loaded."; optimizations = [:]; disabledComponents = [:]
        try withError {
            Stream.gpu.synchronize()
            STTRuntime.clearModelIndependentCaches()
            clearCompilationCaches()
        }
        try cleanup()
        #if VELLA_QUALIFICATION
            var thread: UInt64 = 0; pthread_threadid_np(nil, &thread)
            qualificationRetirement = [
                "activeBytes": Memory.activeMemory, "cacheBytes": Memory.cacheMemory, "thread": thread, "capturedCacheThreads": cacheThreads,
                "retained": references.compactMap { name, reference -> [String: Any]? in
                    guard let object = reference.value else { return nil }
                    return ["name": name, "bytes": (object as? MLXArray)?.nbytes ?? 0]
                }
            ]
        #endif
    }

    /// The runtime of an admitted architecture (the stub is a test hook of this helper).
    static func runtime(_ architecture: Architecture) -> (any DictationModelRuntime.Type)? {
        architecture == .stub ? StubRuntime.self : ModelRuntimeRegistry.dictation(architecture)
    }
    /// Stock load, no fast path configured.
    func loadStock(_ path: URL, architecture: Architecture) async throws -> any STTGenerationModel {
        guard let runtime = Self.runtime(architecture) else { throw RequestError.invalid }
        let derived = try DerivedPrecision.resolve(path)
        do { return try await runtime.loadStock(path, derived: derived) } catch ModelRuntimeError.unsupported { throw RequestError.invalid }
    }
    /// Load, then enable the optimized path only if the gate qualified it for this exact key.
    func load(_ path: URL, architecture: Architecture) async throws -> any STTGenerationModel {
        trackCompilationCache()
        defer { trackCompilationCache() }
        if FaultHooks.loadFails(path) { throw InjectedFault.load }
        let runtime = Self.runtime(architecture)
        var verdict: FastPathGate.Verdict?
        if let runtime, runtime.hasFastPath { verdict = await FastPathGate.qualifyInBackground(path, runtime: runtime) }
        gateURL = runtime.flatMap { try? FastPathGate.statusURL(path, revision: $0.gateRevision) }
        let loaded = try await loadStock(path, architecture: architecture)
        self.architecture = architecture
        optimizations = [:]; disabledComponents = [:]
        if let capable = loaded as? any FastPathCapable, let verdict {
            switch verdict {
            case .fast(let disabled):
                // Two-stage gate: a tolerant component whose own self-test failed stays off; the rest is optimized.
                disabledComponents = disabled
                // Optimized · Exact: every inexact component stays off too (its own self-test verdict, FastPathGate.key).
                capable.fastPathDisabledComponents = Set(disabled.keys).union(FastPathGate.exactOnly ? capable.fastPathTolerantComponents : [])
                do {
                    guard try withError({ capable.configureFastPath(enabled: true, component: "both") }) else {
                        throw FastPathNonFinite.invalid
                    }
                    stockReason = nil; optimizations = capable.fastPathComponents
                } catch {
                    // Configuration may already have changed weights/caches. Reload clean stock rather than use a
                    // partially configured model after a Metal pipeline or command-buffer error.
                    if let gateURL { FastPathGate.persist("stock", to: gateURL, model: path, reason: "optimized configuration failed") }
                    stockReason = "The optimized path could not be configured; using stock MLX."
                    optimizations = capable.fastPathComponents.mapValues { _ in false }
                    return try await loadStock(path, architecture: architecture)
                }
            case .stock(let reason):
                stockReason = reason
                optimizations = capable.fastPathComponents.mapValues { _ in false }
            }
        } else if let nemotron = loaded as? NemotronTranscribeModel {
            // Its one lever is the decoder's draft-and-verify (no self-test child; see NemotronTranscribeRuntime).
            stockReason = nemotron.plainDecodingReason
            optimizations = ["mtp": nemotron.usesMTP]
        } else {
            stockReason = "No optimized path for this model yet."
        }
        return loaded
    }
    private var optimizedFault: String? { FaultHooks.optimized() }
    private var stockFault: Bool { ProcessInfo.processInfo.environment["VELLA_TEST_STOCK_FAULT"] == "1" }
    private func runStock(_ model: any STTGenerationModel, _ input: MLXArray, _ parameters: STTGenerateParameters) throws -> STTOutput {
        if stockFault { throw InjectedFault.stock }
        return try withError { model.generate(audio: input, generationParameters: parameters) }
    }
    static func validateOptimizedOutput(_ text: String, finite: Bool) throws {
        guard finite else { throw FastPathNonFinite.invalid }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw FastPathNonFinite.empty }
    }
    private func runOptimized(_ model: any STTGenerationModel, _ capable: any FastPathCapable, _ input: MLXArray, _ parameters: STTGenerateParameters) throws -> STTOutput {
        if optimizedFault == "throw" { throw InjectedFault.optimized }
        let output = try withError { model.generate(audio: input, generationParameters: parameters) }
        // Silence is valid on stock; an empty optimized result first gets one stock check so a broken decoder
        // cannot silently mark speech as completed. Stock remains authoritative, including an empty transcript.
        try Self.validateOptimizedOutput(
            optimizedFault == "empty" ? "" : output.text,
            finite: optimizedFault != "nonfinite" && capable.fastPathFinite)
        return output
    }
    /// Runtime fallback: the optimized path throws or returns non-finite values → the whole request reruns on stock.
    /// Once optimized execution fails, stock stays selected even if the stock attempt also fails. That error
    /// propagates once; the app retains the recording and a manual Retry also runs stock.
    /// What the last request actually applied, echoed in its reply as `applied` (agents can check what was sent).
    private(set) var applied: [String: Any] = [:]

    func infer(_ audio: Audio, options: RequestOptions = RequestOptions()) throws -> String {
        guard let model else { throw RequestError.invalid }
        if RequestOptions.unsupported(options, architecture: architecture) != nil { throw RequestError.invalid }
        return try autoreleasepool {
            try withError {
                trackCompilationCache()
                let input = (architecture.flatMap(Self.runtime)?.input ?? { $0 })(MLXArray(audio.samples))
                // Whisper takes the code; Qwen3-ASR and Nemotron's prompt take the English name ("Turkish").
                let name = options.language.flatMap(NemotronTranscribePrompt.languageName)
                let language = model is WhisperModel ? options.language.map(RequestOptions.baseCode) : name
                let parameters = STTGenerateParameters(maxTokens: 1024, verbose: false, language: language, chunkDuration: 30)
                applied = ["language": options.language as Any? ?? NSNull(), "vocabulary": options.vocabulary]
                if let parakeet = model as? ParakeetModel {
                    if !options.words.isEmpty {
                        // A request's own words must reach the model or fail the request: no fallback to an earlier list.
                        let base = options.vocabulary ? try ParakeetVocabulary.read() : ParakeetVocabulary()
                        try parakeet.setVocabulary(options.effectiveVocabulary(base: base))
                    } else if options.vocabulary {
                        do {
                            try parakeet.setVocabulary(ParakeetVocabulary.read())
                            vocabularyError = nil
                        } catch { vocabularyError = "Invalid vocabulary.json; retaining the previous vocabulary." }
                    } else {
                        // This request only: the next one reads vocabulary.json again.
                        try parakeet.setVocabulary(ParakeetVocabulary())
                    }
                    applied["vocabulary_words"] = parakeet.contextualVocabulary.words.count
                }
                if let nemotron = model as? NemotronTranscribeModel {
                    // The same list as Parakeet's, words only: acoustic entries and variants never reach the prompt.
                    if !options.words.isEmpty {
                        let base = options.vocabulary ? try ParakeetVocabulary.read() : ParakeetVocabulary()
                        nemotron.vocabularyWords = try options.effectiveVocabulary(base: base).words
                    } else if options.vocabulary {
                        do {
                            nemotron.vocabularyWords = try ParakeetVocabulary.read().words
                            vocabularyError = nil
                        } catch { vocabularyError = "Invalid vocabulary.json; retaining the previous vocabulary." }
                    } else {
                        nemotron.vocabularyWords = []
                    }
                    nemotron.languageName = name
                    nemotron.context = options.prompt
                }
                var output: STTOutput
                if stockReason == nil, let capable = model as? any FastPathCapable {
                    var checkingEmpty = false
                    var committed = false
                    func commitStock() {
                        // One request records one fallback, however many of its steps fail.
                        guard !committed else { return }
                        committed = true
                        optimizations = optimizations.mapValues { _ in false }
                        if let gateURL { FastPathGate.persistRuntimeFallback(to: gateURL, model: path) }
                        // Unknown (no verdict file, or the write lost its lock): the next load decides; never claim final.
                        let left = gateURL.flatMap(FastPathGate.runtimeFallbacks).map { FastPathGate.runtimeFallbackLimit - $0 } ?? 1
                        stockReason =
                            "Runtime fallback: the optimized path failed while running; stock MLX"
                            + (left > 0 ? " until the next load tests it again." : " from now on (it failed \(FastPathGate.runtimeFallbackLimit) times).")
                        push?(status("fallback"))
                    }
                    do {
                        output = try StockFallback.run(
                            optimized: { try runOptimized(model, capable, input, parameters) },
                            prepareStock: { error in
                                if case .empty? = error as? FastPathNonFinite { checkingEmpty = true }
                                // Ordinary failures are sticky before recovery. Empty text is compared with stock first:
                                // a confirmed silent segment must not permanently disqualify a healthy optimized model.
                                if !checkingEmpty { commitStock() }
                                try withError {
                                    _ = capable.configureFastPath(enabled: false, component: "both")
                                    Stream.gpu.synchronize()
                                    clearCompilationCaches()
                                    trackCompilationCache()
                                }
                            },
                            stock: {
                                let stock = try runStock(model, input, parameters)
                                if checkingEmpty {
                                    if stock.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        // Both paths agree on silence. Failed reconfiguration still leaves usable stock.
                                        do {
                                            guard try withError({ capable.configureFastPath(enabled: true, component: "both") }) else { throw FastPathNonFinite.invalid }
                                        } catch {
                                            commitStock()
                                            try withError { _ = capable.configureFastPath(enabled: false, component: "both") }
                                        }
                                    } else {
                                        commitStock()
                                    }
                                }
                                return stock
                            })
                    } catch {
                        if checkingEmpty { commitStock() }
                        throw error
                    }
                } else {
                    output = try runStock(model, input, parameters)
                    if let nemotron = model as? NemotronTranscribeModel {
                        if let error = nemotron.lastError { throw error }
                        if nemotron.lastRequestFellBack, optimizations["mtp"] == true {
                            // Draft-and-verify failed in this request; its chunk was decoded again plain greedy (the
                            // stock recipe) and the model stays plain until reload, like the other models' fallback.
                            stockReason = nemotron.plainDecodingReason
                            optimizations["mtp"] = false
                            push?(status("fallback"))
                        }
                    }
                }
                if let nemotron = model as? NemotronTranscribeModel {
                    applied["prompt"] = nemotron.lastPrompt
                    applied["vocabulary_words"] = nemotron.context == nil ? NemotronTranscribePrompt.vocabulary(nemotron.vocabularyWords).count : 0
                    // A loop that survived every retry is kept as one copy and reported, never passed off as clean text.
                    applied["loops"] = nemotron.lastLoops
                    applied["vocabulary_dropped"] = nemotron.lastGuardDropped.count + nemotron.lastListDropped.count
                }
                Stream.gpu.synchronize()
                return Self.loopGuarded(output.text, model: model, applied: &applied)
            }
        }
    }
    /// Every model's text passes NVIDIA's loop guardrail and counts into `loops` (r-amtrg3). Nemotron already ran it per
    /// chunk and counted its own loops, so its text is only trimmed.
    static func loopGuarded(_ text: String, model: any STTGenerationModel, applied: inout [String: Any]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if model is NemotronTranscribeModel { return trimmed }
        let guarded = NemotronTranscribeLoop.guarded(trimmed)
        applied["loops"] = guarded.looped ? 1 : 0
        return guarded.text
    }
    static let gpu: HelperStatus.GPU = {
        var size = 0
        var chip = "Unknown"
        if sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 {
            var bytes = [CChar](repeating: 0, count: size)
            if sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 { chip = String(cString: bytes) }
        }
        return HelperStatus.GPU(chip: chip, family: FastPathGate.gpuFamily)
    }()
    func status(_ event: String) -> [String: Any] {
        var memory = HelperStatus.Memory(
            footprintMB: processMemory()["processFootprintBytes"].map { Double($0) / 1e6 },
            mlxActiveMB: Double(Memory.activeMemory) / 1e6, mlxCacheMB: Double(Memory.cacheMemory) / 1e6)
        if model is StubModel, let stub = ProcessInfo.processInfo.environment["VELLA_TEST_STUB_FOOTPRINT_MB"].flatMap(Double.init) {
            memory.footprintMB = stub
        }
        var result = HelperStatus(
            worker: .dictation, pid: Int(getpid()), version: FastPathGate.version, event: event, model: path?.path,
            architecture: architecture?.rawValue, engine: model == nil ? nil : (stockReason == nil ? Engine.optimized : Engine.mlx).rawValue,
            engineReason: model == nil ? nil : stockReason, optimizations: optimizations, loadSeconds: loadSeconds,
            memory: memory, gpu: Self.gpu, recipe: FastPathGate.recipe.rawValue,
            // Every behaviour-changing or instrumenting env hook, component overrides included.
            testHooks: FastPathGate.reportedEnvironment(),
            // Per-component self-test result: components off because their own tolerance test failed, and why.
            disabledComponents: disabledComponents
        ).jsonObject
        if let parakeet = model as? ParakeetModel {
            result["vocabulary"] = [
                "count": parakeet.contextualVocabulary.words.count,
                "boost": parakeet.contextualVocabulary.boost,
                "error": vocabularyError as Any? ?? NSNull()
            ]
        }
        if let nemotron = model as? NemotronTranscribeModel {
            result["vocabulary"] = ["count": nemotron.vocabularyWords.count, "error": vocabularyError as Any? ?? NSNull()]
            // Draft-and-verify chunks that hit the token limit (a repetition loop) and were decoded again plain greedy.
            result["runaway_retries"] = nemotron.runawayRetries
        }
        return result
    }

    private func loadIfNeeded(_ local: URL, architecture: Architecture, metrics: inout [String: Any]) async throws {
        guard local != path else { return }
        try release()
        Memory.peakMemory = 0
        let t = ProcessInfo.processInfo.systemUptime
        do {
            model = try await withError { try await load(local, architecture: architecture) }
            Stream.gpu.synchronize(); path = local
        } catch {
            try? release(); push?(status("load-failed")); throw error
        }
        loadSeconds = ProcessInfo.processInfo.systemUptime - t
        metrics["loadSeconds"] = loadSeconds
        metrics["loadPeakMLXBytes"] = Memory.peakMemory
        push?(status("load"))
    }
    private static func failure(_ error: Error) -> [String: Any] {
        let text = String(describing: error).lowercased()
        let memory = ["out of memory", "memory allocation", "metal allocation", "insufficient memory"].contains { text.contains($0) }
        let code = error is RequestError ? "invalid" : memory ? "memory" : "inference"
        return [
            "code": code,
            "message": code == "invalid" ? "Invalid local transcription request." : code == "memory" ? "Insufficient memory for transcription." : "Local transcription failed."
        ]
    }

    func handle(_ value: Any?) async -> [String: Any] {
        let request = value as? [String: Any]
        let identifier: Any = requestIdentifier(request?["id"]) as Any? ?? NSNull()
        guard let request, requestIdentifier(request["id"]) != nil else {
            return ["id": identifier, "error": ["code": "invalid", "message": "Invalid local transcription request."]]
        }
        guard let op = request["op"] else { return await transcribe(request, identifier: identifier) }
        let keys = Set(request.keys)
        switch op as? String {
        case "load":
            guard keys == ["id", "op", "model"], let local = try? localPath(request["model"]),
                let architecture = try? (local == path ? self.architecture ?? admit(local) : admit(local))
            else { break }
            var metrics: [String: Any] = [:]
            do {
                if local == path { push?(status("load")) } else { try await loadIfNeeded(local, architecture: architecture, metrics: &metrics) }
                try cleanup()
                return ["id": identifier, "loaded": true, "metrics": metrics]
            } catch {
                var failure = Self.failure(error)
                if failure["code"] as? String == "inference" { failure = ["code": "load", "message": "The model failed to load."] }
                // A derived precision whose recipe does not fit this model (e.g. floatModules naming no module of it).
                if case let DerivedPrecision.Invalid.manifest(detail)? = error as? DerivedPrecision.Invalid {
                    failure = ["code": "load", "message": "The model failed to load: its derived recipe does not fit this model (\(detail))."]
                }
                return ["id": identifier, "error": failure]
            }
        case "unload":
            guard keys == ["id", "op"] else { break }
            try? release()
            push?(status("unload"))
            return ["id": identifier, "unloaded": true]
        case "status":
            guard keys == ["id", "op"] else { break }
            push?(status("status"))
            return ["id": identifier, "ok": true]
        case "trim":
            guard keys == ["id", "op"] else { break }
            try? cleanup()
            push?(status("trim"))
            return ["id": identifier, "ok": true]
        default: break
        }
        return ["id": identifier, "error": ["code": "invalid", "message": "Invalid local transcription request."]]
    }

    private func transcribe(_ request: [String: Any], identifier: Any) async -> [String: Any] {
        let start = ProcessInfo.processInfo.systemUptime
        var response: [String: Any] = ["id": identifier]
        var metrics: [String: Any] = [:]
        var keepModel = false
        do {
            let local: URL; let audio: Audio; let architecture: Architecture?; let options: RequestOptions
            do {
                let keys = Set(request.keys)
                guard keys == Set(["id", "model", "audio"]) || keys == Set(["id", "model", "audio", "options"]) else { throw RequestError.invalid }
                local = try localPath(request["model"]); audio = try Audio(request["audio"])
                options = try RequestOptions(json: request["options"]) ?? RequestOptions()
                architecture = local != path ? try admit(local) : nil
                if let reason = RequestOptions.unsupported(options, architecture: architecture ?? self.architecture) {
                    response["error"] = ["code": "unsupported", "message": "This model cannot apply \(reason)."]
                    return response
                }
            } catch { throw RequestError.invalid }
            let cold = local != path
            metrics = [
                "audioSeconds": audio.seconds, "modelLoaded": cold, "loadSeconds": 0.0,
                "mlxPeakPhase": cold ? "load_and_first_request" : "warm_request", "allocatorCacheLimitBytes": cacheBytes
            ]
            if cold, let architecture { try await loadIfNeeded(local, architecture: architecture, metrics: &metrics) } else { Memory.peakMemory = 0 }
            let t = ProcessInfo.processInfo.systemUptime
            do {
                response["text"] = try infer(audio, options: options)
                response["applied"] = applied
            } catch {
                // Both paths failed on this request: the model itself is intact (restored optimized path).
                keepModel = stockReason == nil
                throw error
            }
            Stream.gpu.synchronize()
            metrics["inferenceSeconds"] = ProcessInfo.processInfo.systemUptime - t
            metrics["peakMLXBytes"] = Memory.peakMemory
        } catch {
            let failure = Self.failure(error)
            response["error"] = failure
            if failure["code"] as? String != "invalid" && !keepModel, model != nil { try? release(); push?(status("unload")) }
        }
        let t = ProcessInfo.processInfo.systemUptime
        // Keep the cache only after a successful request: a failure may have been an out-of-memory event.
        do { try cleanup(keepCache: Self.keepCacheBetweenRequests && response["text"] != nil) } catch {
            model = nil; path = nil
            return ["id": identifier, "error": ["code": "memory", "message": "Insufficient memory for transcription."]]
        }
        if response["text"] != nil {
            metrics["cleanupSeconds"] = ProcessInfo.processInfo.systemUptime - t
            metrics["requestSeconds"] = ProcessInfo.processInfo.systemUptime - start
            metrics["activeMLXBytes"] = Memory.activeMemory; metrics["cacheMLXBytes"] = Memory.cacheMemory
            for (key, value) in processMemory() { metrics[key] = value }
            response["metrics"] = metrics
        }
        return response
    }
}
