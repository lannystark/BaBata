// BaBaTa - macOS Dynamic Island Style Voice Widget for Hermes Agent
// Build: swiftc -o build/BaBaTaApp -framework SwiftUI -framework AVFoundation -framework Speech -framework AppKit -lsqlite3 -parse-as-library BaBaTa.swift
// Bundle: cp build/BaBaTaApp build/BaBaTa.app/Contents/MacOS/BaBaTa

import SwiftUI
import AVFoundation
import Speech
import Combine
import AppKit
import SQLite3

// MARK: - Models

enum WidgetState: Equatable {
    case idle
    case awakeListening
    case listening
    case thinking
    case speaking
    
    var label: String {
        switch self {
        case .idle: return "巴巴塔"
        case .awakeListening: return "等待「巴巴塔」..."
        case .listening: return "聆听中..."
        case .thinking: return "思考中..."
        case .speaking: return "回复中..."
        }
    }
    
    var shortLabel: String {
        switch self {
        case .idle: return ""
        case .awakeListening: return "巴巴塔"
        case .listening: return "聆听中"
        case .thinking: return "思考中"
        case .speaking: return "回复中"
        }
    }
    
    var color: Color {
        switch self {
        case .idle: return .gray
        case .awakeListening: return .purple
        case .listening: return .blue
        case .thinking: return .orange
        case .speaking: return .green
        }
    }
    

}

struct ChatMessage: Identifiable, Equatable {
    let id = UUID()
    let role: Role
    let content: String
    let timestamp = Date()
    
    enum Role { case user, assistant }
}

// MARK: - Sound Effect

/// 提示音：开始录音(叮咚) + 收到回复(咚叮)
enum SoundEffect {
    private static let queue = DispatchQueue(label: "com.hermes.soundeffect")

    /// 开始录音：叮(880Hz) → 咚(523Hz)
    static func playStart() {
        playToneSequence([(880, 0.12, 0.04, 0.35), (523, 0.20, 0.07, 0.30)])
    }

    /// 收到回复：咚(523Hz) → 叮(880Hz)，音调反转
    static func playEnd() {
        playToneSequence([(523, 0.15, 0.05, 0.30), (880, 0.18, 0.05, 0.35)])
    }

    /// 兼容旧接口
    static func playDingDong() { playStart() }

    private static func playToneSequence(_ tones: [(freq: Double, dur: Double, decay: Double, vol: Float)]) {
        queue.async {
            let engine = AVAudioEngine()
            let sampleRate: Double = 44100.0
            let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!

            let buffers = tones.map { tone -> AVAudioPCMBuffer in
                let frames = AVAudioFrameCount(tone.dur * sampleRate)
                let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
                buf.frameLength = frames
                for i in 0..<Int(frames) {
                    let t = Double(i) / sampleRate
                    let envelope = exp(-t / tone.decay)
                    buf.floatChannelData?[0][i] = tone.vol * Float(envelope * sin(2.0 * .pi * tone.freq * t))
                }
                return buf
            }

            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)

            do {
                try engine.start()
            } catch {
                NSLog("[SoundEffect] engine.start failed: \(error)")
                return
            }

            // 链式调度：每个 buffer 完成后调度下一个
            func scheduleChain(index: Int) {
                guard index < buffers.count else {
                    let totalDur = tones.map { $0.dur }.reduce(0, +)
                    DispatchQueue.main.asyncAfter(deadline: .now() + totalDur + 0.05) {
                        engine.stop()
                    }
                    return
                }
                player.scheduleBuffer(buffers[index], at: nil, options: []) {
                    scheduleChain(index: index + 1)
                }
            }

            scheduleChain(index: 0)
            player.play()
        }
    }
}

// MARK: - Wake Word Detector

@MainActor
class WakeWordDetector: NSObject, ObservableObject {
    @Published var isDetecting: Bool = false
    @Published var detectedWakeWord: Bool = false
    @Published var audioLevel: Float = 0
    
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()
    /// 防止 stopDetection 后延迟回调重新启动
    private var isStopped: Bool = true
    
    // Exact Chinese match (fast path) — common misrecognitions of "巴巴塔"
    let wakeWords = [
        "巴巴塔", "巴布塔", "八八塔", "芭芭塔",
        "巴塔", "爸爸他", "吧吧塔", "拔拔塔",
        "爸爸打", "爸爸大", "把把塔", "叭叭塔",
        "拔拔他", "八八他", "baba", "bata", "babata"
    ]
    // Pinyin targets for fuzzy matching (sliding window + Levenshtein)
    let pinyinTargets: [(target: String, maxDist: Int)] = [
        ("babata", 1),  // "巴巴塔" — 3 syllables, allows 1 edit (e.g. "babada")
        ("bata",   0),  // "巴塔" — 2 syllables, exact match only
    ]
    var onWakeWordDetected: (() -> Void)?
    var trailingText: String = ""
    
    override init() {
        super.init()
        if let r = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) {
            self.speechRecognizer = r
        } else if let r = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) {
            self.speechRecognizer = r
        }
    }
    
    func startDetection() {
        isStopped = false
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard status == .authorized, let self = self, !self.isStopped else {
                    self?.isDetecting = false
                    return
                }
                self.beginPassiveRecording()
            }
        }
    }
    
    private func beginPassiveRecording() {
        // 如果已被 stopDetection 标记停止，不再启动
        guard !isStopped else { return }
        
        stopInternal()
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            isDetecting = false
            return
        }
        
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        recognitionRequest = request
        
        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
            request.append(buffer)
            // 计算音量 RMS
            let channelData = buffer.floatChannelData?[0]
            let frameLength = Int(buffer.frameLength)
            if frameLength > 0, let data = channelData {
                var sum: Float = 0
                for i in 0..<frameLength {
                    sum += data[i] * data[i]
                }
                let rms = sqrt(sum / Float(frameLength))
                DispatchQueue.main.async {
                    self?.audioLevel = rms
                }
            }
        }
        
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            isDetecting = false
            return
        }
        
        isDetecting = true
        detectedWakeWord = false
        trailingText = ""
        
        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self = self, !self.isStopped else { return }
                if let result = result {
                    self.checkForWakeWord(in: result.bestTranscription.formattedString)
                }
                if error != nil || result?.isFinal == true {
                    if self.isDetecting && !self.detectedWakeWord && !self.isStopped {
                        self.restartDetection()
                    }
                }
            }
        }
    }
    
    private func checkForWakeWord(in transcript: String) {
        let cleaned = cleanText(transcript)

        // Strategy 1: Exact Chinese character match (fast path)
        for wakeWord in wakeWords {
            if cleaned.contains(wakeWord) {
                detectedWakeWord = true
                // 在原始 transcript 中搜索，获取有效的 String.Index
                // （不能用 cleaned 的 range 索引 transcript，因为两者长度不同）
                if let origRange = transcript.range(of: wakeWord, options: .caseInsensitive) {
                    trailingText = String(transcript[origRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                }
                onWakeWordDetected?()
                return
            }
        }

        // Strategy 2 & 3: Pinyin-based matching
        let pinyin = toPinyin(cleaned)
        for (target, maxDist) in pinyinTargets {
            // Exact pinyin substring
            if pinyin.contains(target) {
                detectedWakeWord = true
                trailingText = ""
                onWakeWordDetected?()
                return
            }
            // Fuzzy: sliding window with Levenshtein distance
            if fuzzyContains(pinyin, target: target, maxDistance: maxDist) {
                detectedWakeWord = true
                trailingText = ""
                onWakeWordDetected?()
                return
            }
        }
    }

    // MARK: - Pinyin Fuzzy Matching Helpers

    /// Clean text: lowercase, strip punctuation/whitespace
    private func cleanText(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "。", with: "")
            .replacingOccurrences(of: "，", with: "")
            .replacingOccurrences(of: "！", with: "")
            .replacingOccurrences(of: "!", with: "")
            .replacingOccurrences(of: "?", with: "")
            .replacingOccurrences(of: "？", with: "")
    }

    /// Convert Chinese text to pinyin (no tones, no spaces).
    /// e.g. "爸爸打爸爸卡" → "babadababaka"
    private func toPinyin(_ text: String) -> String {
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, true)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, true)
        return (mutable as String)
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "'", with: "")
            .lowercased()
    }

    /// Check if `text` contains any substring within `maxDistance` edit distance of `target`.
    private func fuzzyContains(_ text: String, target: String, maxDistance: Int) -> Bool {
        let tChars = Array(target)
        let sChars = Array(text)
        let tLen = tChars.count
        let sLen = sChars.count

        guard sLen >= tLen - maxDistance else { return false }

        let windowMin = max(1, tLen - maxDistance)
        let windowMax = min(sLen, tLen + maxDistance)

        for windowLen in windowMin...windowMax {
            guard windowLen <= sLen else { continue }
            for start in 0...(sLen - windowLen) {
                let end = start + windowLen
                let substring = String(sChars[start..<end])
                if levenshtein(substring, target) <= maxDistance {
                    return true
                }
            }
        }
        return false
    }

    /// Levenshtein edit distance between two strings (single-row DP)
    private func levenshtein(_ a: String, _ b: String) -> Int {
        let aChars = Array(a)
        let bChars = Array(b)
        let aLen = aChars.count
        let bLen = bChars.count

        guard aLen > 0 || bLen > 0 else { return 0 }
        guard aLen > 0 else { return bLen }
        guard bLen > 0 else { return aLen }

        var prev = Array(0...bLen)
        for i in 1...aLen {
            var curr = [i] + Array(repeating: 0, count: bLen)
            for j in 1...bLen {
                let cost = aChars[i - 1] == bChars[j - 1] ? 0 : 1
                curr[j] = min(
                    curr[j - 1] + 1,      // insert
                    prev[j] + 1,           // delete
                    prev[j - 1] + cost     // substitute
                )
            }
            prev = curr
        }
        return prev[bLen]
    }
    
    private func restartDetection() {
        stopInternal()
        // 只在未停止时才延迟重启
        guard !isStopped else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, !self.isStopped else { return }
            self.beginPassiveRecording()
        }
    }
    
    func stopDetection() {
        isStopped = true   // 标记停止，阻止所有延迟回调重启
        isDetecting = false
        stopInternal()
    }
    
    private func stopInternal() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }
}

// MARK: - Speech Service

@MainActor
class SpeechService: NSObject, ObservableObject {
    @Published var transcript: String = ""
    @Published var isListening: Bool = false
    @Published var audioLevel: Float = 0
    
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()
    private let synthesizer = AVSpeechSynthesizer()
    private var speakCompletion: (() -> Void)?
    
    override init() {
        super.init()
        if let r = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) {
            self.speechRecognizer = r
        } else if let r = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) {
            self.speechRecognizer = r
        }
        synthesizer.delegate = self
        // 预热 TTS：首次合成中文语音需 1-3s，提前触发避免用户等待
        warmUpTTS()
    }
    
    /// 预热 TTS 引擎，发出一段静默语音
    private func warmUpTTS() {
        let warmup = AVSpeechUtterance(string: " ")
        warmup.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        warmup.rate = AVSpeechUtteranceMaximumSpeechRate
        warmup.volume = 0  // 静默
        synthesizer.speak(warmup)
    }
    
    func startListening() {
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard status == .authorized else {
                    self?.isListening = false
                    return
                }
                self?.beginRecording()
            }
        }
    }
    
    private func beginRecording() {
        stopInternal()
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            isListening = false
            return
        }
        
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        recognitionRequest = request
        
        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
            request.append(buffer)
            // 计算音量 RMS
            let channelData = buffer.floatChannelData?[0]
            let frameLength = Int(buffer.frameLength)
            if frameLength > 0, let data = channelData {
                var sum: Float = 0
                for i in 0..<frameLength {
                    sum += data[i] * data[i]
                }
                let rms = sqrt(sum / Float(frameLength))
                DispatchQueue.main.async {
                    self?.audioLevel = rms
                }
            }
        }
        
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            isListening = false
            return
        }
        
        isListening = true
        transcript = ""
        
        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                if let result = result {
                    self?.transcript = result.bestTranscription.formattedString
                }
                if error != nil || result?.isFinal == true {
                    self?.stopListening()
                }
            }
        }
    }
    
    private func stopInternal() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }
    
    func stopListening() {
        stopInternal()
        isListening = false
    }
    
    func speak(_ text: String, completion: (() -> Void)? = nil) {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: containsChinese(text) ? "zh-CN" : "en-US")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        speakCompletion = completion
        synthesizer.speak(utterance)
    }
    
    func stopSpeaking() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }
    
    private func containsChinese(_ text: String) -> Bool {
        text.range(of: "[\\u4e00-\\u9fff]", options: .regularExpression) != nil
    }
}

extension SpeechService: AVSpeechSynthesizerDelegate {
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        speakCompletion?()
        speakCompletion = nil
    }
}

// MARK: - Hermes Service

class HermesService {
    private let baseURL = "http://127.0.0.1:8642/v1"
    private let apiKey: String
    private let model = "hermes-agent"
    /// 当前会话 ID，用于多轮对话连续性和 WebUI 可见性
    private var sessionId: String?
    /// WebUI SQLite 数据库路径
    private let webuiDBPath = NSHomeDirectory() + "/.hermes-web-ui/hermes-web-ui.db"
    /// Session 持久化文件路径
    private let sessionFilePath = NSHomeDirectory() + "/.hermes-web-ui/.babata-session"
    /// 后台队列，避免阻塞主线程
    private let dbQueue = DispatchQueue(label: "com.babata.webuidb", qos: .utility)
    
    struct Config {
        var apiKey: String = ""
        static let `default` = Config()
    }
    
    init(config: Config = .default) {
        // 优先使用配置中的 key，否则从 hermes config.yaml 读取
        if !config.apiKey.isEmpty {
            self.apiKey = config.apiKey
        } else {
            self.apiKey = Self.loadAPIKeyFromConfig()
        }
        // 恢复上次的 session ID，如果没有则生成新的
        if let saved = Self.loadSavedSessionId(), !saved.isEmpty {
            self.sessionId = saved
            NSLog("[BaBaTa] Restored session: \(saved.prefix(8))...")
        } else {
            self.sessionId = Self.generateSessionId()
            Self.saveSessionId(self.sessionId!)
            NSLog("[BaBaTa] New session: \(self.sessionId!.prefix(8))...")
        }
    }
    
    /// 生成 WebUI 兼容的 session ID（13 位小写字母数字）
    private static func generateSessionId() -> String {
        let chars = "abcdefghijklmnopqrstuvwxyz0123456789"
        return String((0..<13).map { _ in chars.randomElement()! })
    }
    
    /// 从文件恢复上次的 session ID
    private static func loadSavedSessionId() -> String? {
        let path = NSHomeDirectory() + "/.hermes-web-ui/.babata-session"
        return try? String(contentsOfFile: path).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    /// 持久化 session ID 到文件
    private static func saveSessionId(_ id: String) {
        let path = NSHomeDirectory() + "/.hermes-web-ui/.babata-session"
        try? id.write(toFile: path, atomically: true, encoding: .utf8)
    }
    
    /// 从 ~/.hermes/config.yaml 读取 api_server.key
    private static func loadAPIKeyFromConfig() -> String {
        let path = NSHomeDirectory() + "/.hermes/config.yaml"
        guard let content = try? String(contentsOfFile: path) else { return "" }
        // 简单正则匹配 api_server -> key: "xxx"
        let pattern = #"api_server:.*?key:\s*["']([^"']+)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators),
              let match = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
              let range = Range(match.range(at: 1), in: content) else { return "" }
        return String(content[range])
    }
    
    func sendMessage(_ text: String) async throws -> String {
        let url = URL(string: baseURL + "/chat/completions")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // X-Hermes-Session-Id 实现多轮对话 + WebUI 会话可见
        if let sid = sessionId {
            req.setValue(sid, forHTTPHeaderField: "X-Hermes-Session-Id")
        }
        req.timeoutInterval = 60
        
        let body: [String: Any] = [
            "model": model,
            "messages": [["role": "user", "content": text]]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        
        let (data, response) = try await URLSession.shared.data(for: req)
        
        guard let httpResp = response as? HTTPURLResponse else {
            throw HermesError.parseError
        }
        guard httpResp.statusCode == 200 else {
            // 如果 session continuation 失败，尝试不带 session 重试
            if httpResp.statusCode == 403, sessionId != nil {
                sessionId = nil
                return try await sendMessage(text)
            }
            throw HermesError.httpError(httpResp.statusCode)
        }
        
        // Gateway 返回的 session ID 应与我们发送的一致，不覆盖
        // （保持 sessionId 稳定，不因 Gateway 响应而改变）
        
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw HermesError.parseError
        }
        
        if content.isEmpty {
            throw HermesError.emptyResponse
        }
        
        // 成功获取响应后，异步写入 WebUI 数据库（不阻塞返回）
        let capturedSessionId = sessionId
        let capturedModel = model
        dbQueue.async {
            self.writeToWebUIDB(
                sessionId: capturedSessionId,
                userMessage: text,
                assistantMessage: content,
                model: capturedModel
            )
        }
        
        return content
    }
    
    func resetSession() {
        // 关闭旧会话（WebUI DB），然后生成新的 session ID
        let oldSid = sessionId
        dbQueue.async {
            if let sid = oldSid {
                self.endSessionInWebUIDB(sessionId: sid)
            }
        }
        sessionId = Self.generateSessionId()
        Self.saveSessionId(sessionId!)
        NSLog("[BaBaTa] Session reset, new session: \(sessionId!.prefix(8))...")
    }
    
    // MARK: - WebUI Database Sync
    
    /// 将对话记录写入 WebUI 的 SQLite 数据库，使对话在 WebUI 中可见
    private func writeToWebUIDB(sessionId: String?, userMessage: String, assistantMessage: String, model: String) {
        guard let sid = sessionId else { return }
        var db: OpaquePointer?
        
        guard sqlite3_open(webuiDBPath, &db) == SQLITE_OK else {
            NSLog("[BaBaTa] Failed to open WebUI DB")
            return
        }
        defer { sqlite3_close(db) }
        
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA busy_timeout=5000;", nil, nil, nil)
        
        let now = Int(Date().timeIntervalSince1970)
        let nowDouble = Date().timeIntervalSince1970
        
        // 预计算所有字符串，确保生命周期覆盖 sqlite3_step
        let title = String(userMessage.prefix(50))
        let preview = String(assistantMessage.prefix(80))
        
        // 检查 session 是否已存在
        var stmt: OpaquePointer?
        var sessionExists = false
        
        if sqlite3_prepare_v2(db, "SELECT id FROM sessions WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, sid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sessionExists = sqlite3_step(stmt) == SQLITE_ROW
            sqlite3_finalize(stmt)
        }
        
        if !sessionExists {
            // 创建新 session
            let insertSQL = "INSERT INTO sessions (id, profile, source, model, title, started_at, last_active, message_count, preview) VALUES (?, 'default', 'api_server', ?, ?, ?, ?, 0, '');"
            if sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, sid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_text(stmt, 2, model, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_text(stmt, 3, title, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_int64(stmt, 4, Int64(now))
                sqlite3_bind_double(stmt, 5, nowDouble)
                let rc = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
                NSLog("[BaBaTa] INSERT session result: \(rc) sid=\(sid.prefix(8))")
            }
        }
        
        // 插入 user 消息
        let insertUserSQL = "INSERT INTO messages (session_id, role, content, timestamp) VALUES (?, 'user', ?, ?);"
        if sqlite3_prepare_v2(db, insertUserSQL, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, sid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 2, userMessage, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_int64(stmt, 3, Int64(now))
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        
        // 插入 assistant 消息
        let insertAssistantSQL = "INSERT INTO messages (session_id, role, content, timestamp) VALUES (?, 'assistant', ?, ?);"
        if sqlite3_prepare_v2(db, insertAssistantSQL, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, sid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 2, assistantMessage, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_int64(stmt, 3, Int64(now))
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        
        // 更新 session 元数据
        let updateSQL = "UPDATE sessions SET last_active = ?, message_count = (SELECT COUNT(*) FROM messages WHERE session_id = ?), preview = ? WHERE id = ?;"
        if sqlite3_prepare_v2(db, updateSQL, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_double(stmt, 1, nowDouble)
            sqlite3_bind_text(stmt, 2, sid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 3, preview, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 4, sid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        
        NSLog("[BaBaTa] Wrote to WebUI DB: session=\(sid.prefix(8))... user=\(userMessage.prefix(20))...")
    }
    
    /// 在 WebUI DB 中标记会话结束
    private func endSessionInWebUIDB(sessionId: String) {
        var db: OpaquePointer?
        guard sqlite3_open(webuiDBPath, &db) == SQLITE_OK else { return }
        defer { sqlite3_close(db) }
        
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA busy_timeout=5000;", nil, nil, nil)
        
        let now = Int(Date().timeIntervalSince1970)
        var stmt: OpaquePointer?
        let sql = "UPDATE sessions SET ended_at = ?, end_reason = 'user_disconnect' WHERE id = ? AND ended_at IS NULL;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int64(stmt, 1, Int64(now))
            sqlite3_bind_text(stmt, 2, sessionId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }
    
    func healthCheck() async throws -> Bool {
        let url = URL(string: baseURL + "/models")!
        var req = URLRequest(url: url)
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.timeoutInterval = 5
        let (_, response) = try await URLSession.shared.data(for: req)
        return (response as? HTTPURLResponse)?.statusCode == 200
    }
}

enum HermesError: LocalizedError {
    case parseError, emptyResponse, httpError(Int)
    var errorDescription: String? {
        switch self {
        case .parseError: return "无法解析响应"
        case .emptyResponse: return "空响应"
        case .httpError(let c): return "HTTP \(c)"
        }
    }
}

// MARK: - View Model

@MainActor
class VoiceViewModel: ObservableObject {
    @Published var state: WidgetState = .idle
    @Published var messages: [ChatMessage] = []
    @Published var currentTranscript: String = ""
    @Published var currentResponse: String = ""
    @Published var errorMessage: String?
    @Published var isWakeWordEnabled: Bool = false
    @Published var audioLevel: Float = 0
    /// 显示最近一条 AI 回复（无 TTS 后用于控制文字条显示）
    @Published var showLastResponse: Bool = false

    
    private let speechService = SpeechService()
    private let wakeWordDetector = WakeWordDetector()
    let hermesService = HermesService()
    private var cancellables = Set<AnyCancellable>()
    
    init() {
        speechService.$transcript
            .receive(on: DispatchQueue.main)
            .assign(to: &$currentTranscript)
        
        speechService.$isListening
            .receive(on: DispatchQueue.main)
            .sink { [weak self] listening in
                if listening {
                    self?.state = .listening
                } else if self?.state == .listening {
                    self?.handleListeningFinished()
                }
            }
            .store(in: &cancellables)
        
        wakeWordDetector.onWakeWordDetected = { [weak self] in
            self?.handleWakeWordDetected()
        }
        
        // 音量级别：从 speechService 和 wakeWordDetector 转发
        Publishers.Merge(
            speechService.$audioLevel,
            wakeWordDetector.$audioLevel
        )
        .receive(on: DispatchQueue.main)
        .assign(to: &$audioLevel)
    }
    
    // MARK: - Wake Word
    
    func toggleWakeWord() {
        isWakeWordEnabled ? disableWakeWord() : enableWakeWord()
    }
    
    func enableWakeWord() {
        isWakeWordEnabled = true
        state = .awakeListening
        wakeWordDetector.startDetection()
    }
    
    func disableWakeWord() {
        isWakeWordEnabled = false
        wakeWordDetector.stopDetection()
        if state == .awakeListening { state = .idle }
    }
    
    private func handleWakeWordDetected() {
        wakeWordDetector.stopDetection()
        SoundEffect.playDingDong()
        
        let trailing = wakeWordDetector.trailingText
        if !trailing.isEmpty {
            currentTranscript = trailing
            speechService.transcript = trailing
            startListening()
        } else {
            startListening()
        }
    }
    
    // MARK: - Listening
    
    func toggleListening() {
        state == .listening ? stopListening() : startListening()
    }
    
    func startListening() {
        // 基于检测器实际状态停止，防止幽灵重启的检测器占用音频资源
        if wakeWordDetector.isDetecting { wakeWordDetector.stopDetection() }
        state = .listening
        currentTranscript = ""
        showLastResponse = false  // 开始新输入时隐藏上一次回复
        SoundEffect.playStart()
        speechService.startListening()
    }
    
    func stopListening() {
        speechService.stopListening()
        let text = currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            resumeWakeWordIfNeeded()
            return
        }
        messages.append(ChatMessage(role: .user, content: text))
        sendToHermes(text)
    }
    
    private func handleListeningFinished() {
        let text = currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            resumeWakeWordIfNeeded()
            return
        }
        messages.append(ChatMessage(role: .user, content: text))
        sendToHermes(text)
    }
    
    private func resumeWakeWordIfNeeded() {
        if isWakeWordEnabled {
            state = .awakeListening
            wakeWordDetector.startDetection()
        } else {
            state = .idle
        }
    }
    

    
    private var currentTask: Task<Void, Never>?
    
    private func sendToHermes(_ text: String) {
        state = .thinking
        currentResponse = ""
        errorMessage = nil
        currentTask = Task {
            let t0 = Date()
            do {
                // 60 秒超时保护（CLI 冷启动较慢）
                let response = try await withThrowingTaskGroup(of: String.self) { group in
                    group.addTask { try await self.hermesService.sendMessage(text) }
                    group.addTask {
                        try await Task.sleep(nanoseconds: 60_000_000_000)
                        throw HermesError.httpError(-1)  // 超时
                    }
                    let result = try await group.next()!
                    group.cancelAll()
                    return result
                }
                let elapsed = Date().timeIntervalSince(t0)
                print("[Perf] Hermes response: \(String(format: "%.1f", elapsed))s, \(response.count) chars")
                await MainActor.run {
                    self.currentResponse = response
                    self.messages.append(ChatMessage(role: .assistant, content: response))
                    self.showLastResponse = true
                    SoundEffect.playEnd()
                    self.resumeWakeWordIfNeeded()
                }

            } catch {
                let elapsed = Date().timeIntervalSince(t0)
                print("[Perf] Hermes error after \(String(format: "%.1f", elapsed))s: \(error)")
                await MainActor.run {
                    if let herrmesErr = error as? HermesError, case .httpError(-1) = herrmesErr {
                        self.errorMessage = "⏱️ 响应超时，请稍后重试"
                    } else {
                        self.errorMessage = error.localizedDescription
                    }
                    self.resumeWakeWordIfNeeded()
                }
            }
        }
    }
    
    func stopSpeaking() {
        speechService.stopSpeaking()
        resumeWakeWordIfNeeded()
    }
}

// MARK: - Bar Width

/// 约 5cm 宽度（13" MacBook 上 ≈ 225pt）
private let barWidth: CGFloat = 225

/// 约 10cm 宽度（13" MacBook 上 ≈ 450pt）
private let transcriptWidth: CGFloat = 450



// MARK: - Island Bar Animations

/// 灵动岛内的波形动画（聆听/说话状态）
struct WaveformBarsView: View {
    let color: Color
    let barCount: Int
    @State private var phases: [Double]
    
    init(color: Color, barCount: Int = 5) {
        self.color = color
        self.barCount = barCount
        self._phases = State(initialValue: Array(repeating: 0, count: barCount))
    }
    
    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<barCount, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(color)
                    .frame(width: 3, height: barHeight(for: i))
                    .animation(
                        .easeInOut(duration: 0.4)
                            .repeatForever(autoreverses: true)
                            .delay(Double(i) * 0.08),
                        value: phases[i]
                    )
            }
        }
        .onAppear {
            for i in 0..<barCount {
                phases[i] = 1
            }
        }
    }
    
    private func barHeight(for index: Int) -> CGFloat {
        let base: CGFloat = 6
        let maxH: CGFloat = 22
        let phase = phases.indices.contains(index) ? phases[index] : 0
        return base + (maxH - base) * CGFloat(phase) * CGFloat.random(in: 0.4...1.0)
    }
}

/// 旋转弧线动画（思考状态）
struct SpinnerArcView: View {
    let color: Color
    @State private var rotation: Double = 0
    
    var body: some View {
        Circle()
            .trim(from: 0, to: 0.3)
            .stroke(
                AngularGradient(colors: [.clear, color, color, .clear], center: .center),
                style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
            )
            .frame(width: 20, height: 20)
            .rotationEffect(.degrees(rotation))
            .onAppear {
                withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) {
                    rotation = 360
                }
            }
    }
}

/// 呼吸脉冲（唤醒监听状态）
struct PulseRingView: View {
    let color: Color
    @State private var scale: CGFloat = 1.0
    @State private var opacity: Double = 0.6
    
    var body: some View {
        Circle()
            .stroke(color.opacity(0.5), lineWidth: 1.5)
            .frame(width: 24, height: 24)
            .scaleEffect(scale)
            .opacity(opacity)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) {
                    scale = 1.4
                    opacity = 0.15
                }
            }
    }
}

// MARK: - Island Bar View

/// 灵动岛长条：始终为一个长条状，不展开，麦克风按钮在右侧
struct IslandBarView: View {
    @ObservedObject var vm: VoiceViewModel
    @State private var hovering = false
    
    var body: some View {
        HStack(spacing: 10) {
            // 左侧：状态指示图标
            stateIcon
                .frame(width: 28, height: 28)
            
            // 状态文字
            Text(stateText)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(vm.state.color.opacity(0.9))
                .lineLimit(1)
            
            Spacer(minLength: 0)
            
            // 唤醒词开关
            Button { vm.toggleWakeWord() } label: {
                Image(systemName: vm.isWakeWordEnabled ? "ear.fill" : "ear")
                    .font(.system(size: 12))
                    .foregroundStyle(vm.isWakeWordEnabled ? .purple : .white.opacity(0.2))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            
            // 麦克风/操作按钮（最右侧）
            actionButton
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .frame(width: barWidth, height: 42)
        .background(
            Capsule()
                .fill(.black)
                .shadow(color: vm.state.color.opacity(hovering ? 0.4 : 0.2), radius: hovering ? 14 : 6)
        )
        .overlay(
            Capsule()
                .strokeBorder(vm.state.color.opacity(0.15), lineWidth: 0.5)
        )
        .onHover { hovering = $0 }
        .animation(.spring(response: 0.25), value: hovering)
    }
    
    private var stateText: String {
        switch vm.state {
        case .idle: return vm.isWakeWordEnabled ? "等待「巴巴塔」" : "巴巴塔"
        case .awakeListening: return "等待「巴巴塔」"
        case .listening: return "聆听中"
        case .thinking: return "思考中"
        case .speaking: return "回复中"
        }
    }
    
    @ViewBuilder
    private var stateIcon: some View {
        switch vm.state {
        case .idle:
            Image(systemName: "mic.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.5))
        case .awakeListening:
            ZStack {
                PulseRingView(color: .purple)
                Image(systemName: "ear.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.purple)
            }
        case .listening:
            WaveformBarsView(color: .blue, barCount: 5)
        case .thinking:
            SpinnerArcView(color: .orange)
        case .speaking:
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.green)
        }
    }
    
    @ViewBuilder
    private var actionButton: some View {
        switch vm.state {
        case .listening:
            Button { vm.stopListening() } label: {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
        case .speaking:
            Button { vm.stopSpeaking() } label: {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(.white.opacity(0.4))
            }
            .buttonStyle(.plain)
        default:
            Button { vm.startListening() } label: {
                Image(systemName: "mic.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(vm.state.color)
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - Transcript Strip View

/// 语音输入/回复文字条：10cm 宽，自动滚到末尾，支持手动拖动查看
struct TranscriptStripView: View {
    let text: String
    let tintColor: Color
    
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(.system(size: 14, weight: .regular, design: .rounded))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .id("transcript")
            }
            .frame(width: transcriptWidth, height: 32)
            .clipped()
            .onAppear {
                // 出现时滚动到末尾
                proxy.scrollTo("transcript", anchor: .trailing)
            }
            .onChange(of: text) { _ in
                // 文字变化时滚动到末尾，显示最新内容
                withAnimation(.easeOut(duration: 0.3)) {
                    proxy.scrollTo("transcript", anchor: .trailing)
                }
            }
        }
    }
}

// MARK: - Dynamic Island Container

/// 灵动岛主容器：长条 + 可选的文字条
struct DynamicIslandView: View {
    @ObservedObject var vm: VoiceViewModel
    
    var body: some View {
        VStack(spacing: 6) {
            // 灵动岛长条
            IslandBarView(vm: vm)
            
            // 语音输入时：显示实时转写
            if vm.state == .listening && !vm.currentTranscript.isEmpty {
                TranscriptStripView(text: vm.currentTranscript, tintColor: .blue)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            
            // 思考时：显示等待提示
            if vm.state == .thinking {
                TranscriptStripView(text: "正在思考...", tintColor: .orange)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            
            // AI 回复文字（不再 TTS，收到回复后直接显示）
            if vm.showLastResponse, let last = vm.messages.last, last.role == .assistant {
                TranscriptStripView(text: last.content, tintColor: .green)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            
            // 错误信息
            if let err = vm.errorMessage {
                TranscriptStripView(text: "\u{274c} \(err)", tintColor: .red)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: vm.state)
    }
}

// MARK: - Main View

struct MainWidgetView: View {
    @StateObject private var vm = VoiceViewModel()
    
    var body: some View {
        DynamicIslandView(vm: vm)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 8)
            .padding(.bottom, 8)
            .onChange(of: vm.state) { _ in updatePanelSize() }
            .onChange(of: vm.currentTranscript) { _ in updatePanelSize() }
            .onChange(of: vm.showLastResponse) { _ in updatePanelSize() }
            .onAppear { updatePanelSize() }
            .onReceive(NotificationCenter.default.publisher(for: .init("HermesNewSession"))) { _ in
                vm.messages.removeAll()
                vm.currentResponse = ""
                vm.showLastResponse = false
                vm.errorMessage = nil
                vm.state = .idle
                vm.hermesService.resetSession()
                updatePanelSize()
            }
    }
    
    private func updatePanelSize() {
        // 根据当前状态手动计算内容高度
        // bar: 42pt, transcript strip: 32pt, spacing: 6pt, padding: 16pt
        var height: CGFloat = 8 + 42 + 8  // top pad + bar + bottom pad
        if vm.state == .listening && !vm.currentTranscript.isEmpty {
            height += 6 + 32  // spacing + transcript
        }
        if vm.state == .thinking {
            height += 6 + 32
        }
        if vm.showLastResponse, vm.messages.last?.role == .assistant {
            height += 6 + 32
        }
        if vm.errorMessage != nil {
            height += 6 + 32
        }
        NSLog("[BaBaTa] CalculatedHeight: \(height), state: \(vm.state)")
        NotificationCenter.default.post(
            name: .init("HermesWidgetSizeChanged"),
            object: nil,
            userInfo: ["height": height]
        )
    }
}

// Hit-test passthrough no longer needed — panel size matches content exactly

// MARK: - App

@main
struct BaBaTaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        Settings { EmptyView() }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var panel: NSPanel?
    var statusItem: NSStatusItem?
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSLog("[BaBaTa] applicationDidFinishLaunching called")
        let panelWidth: CGFloat = transcriptWidth + 40   // transcript(10cm) + 两侧 padding
        
        // 先创建 hosting view 来计算实际内容高度
        let hosting = NSHostingView(rootView: MainWidgetView())
        hosting.frame.size.width = panelWidth
        let fitSize = hosting.fittingSize
        let panelHeight = max(fitSize.height, 60)
        
        let p: NSPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        p.isFloatingPanel = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isMovableByWindowBackground = true
        p.backgroundColor = .clear
        p.hasShadow = false
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = false
        
        hosting.frame = p.contentView!.bounds
        hosting.autoresizingMask = [.width, .height]
        p.contentView?.addSubview(hosting)
        
        // 监听内容尺寸变化，动态调整面板大小（保持顶部边缘固定）
        NotificationCenter.default.addObserver(
            forName: .init("HermesWidgetSizeChanged"), object: nil, queue: .main
        ) { [weak self] note in
            guard let self = self, let panel = self.panel,
                  let newHeight = note.userInfo?["height"] as? CGFloat
            else { NSLog("[BaBaTa] SizeChanged: guard failed"); return }
            var frame = panel.frame
            let oldHeight = frame.height
            let newWidth = transcriptWidth + 40
            NSLog("[BaBaTa] SizeChanged: old=\(oldHeight) new=\(newHeight)")
            frame.size = NSSize(width: newWidth, height: newHeight)
            // 保持顶部边缘不变：macOS 坐标系 y 轴向上，高度增加时 y 要减小
            frame.origin.y -= (newHeight - oldHeight)
            panel.setFrame(frame, display: true, animate: false)
        }
        
        // 吸附到屏幕顶部居中
        if let screen = NSScreen.main {
            let screenRect = screen.visibleFrame
            let x = screenRect.midX - panelWidth / 2
            let y = screenRect.maxY - panelHeight
            p.setFrameOrigin(NSPoint(x: x, y: y))
        }
        p.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        NSLog("[BaBaTa] Panel frame: \(p.frame), isVisible: \(p.isVisible), contentHeight: \(panelHeight)")
        self.panel = p
        
        // 菜单栏图标
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.statusItem = item
        if let btn = item.button {
            btn.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "BaBaTa")
            let menu = NSMenu()
            menu.addItem(NSMenuItem(title: "显示/隐藏", action: #selector(togglePanel), keyEquivalent: "h"))
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: "打开客户端", action: #selector(openClient), keyEquivalent: "w"))
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: "新建会话", action: #selector(newSession), keyEquivalent: "n"))
            menu.addItem(NSMenuItem(title: "重启", action: #selector(restartApp), keyEquivalent: "r"))
            menu.addItem(NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
            item.menu = menu
        }
    }
    
    @objc func togglePanel() {
        if let p = panel {
            p.isVisible ? p.orderOut(nil) : p.orderFrontRegardless()
        }
    }
    
    @objc func openClient() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["http://localhost:8650"]
        try? task.run()
    }
    
    @objc func newSession() {
        // 通知 MainWidgetView 清空状态（resetSession 在 onReceive 中调用）
        NotificationCenter.default.post(name: .init("HermesNewSession"), object: nil)
    }
    
    @objc func restartApp() {
        guard let exePath = Bundle.main.executablePath else { return }
        // 先关闭面板和状态栏
        panel?.orderOut(nil)
        // 启动新进程后终止当前进程
        Process.launchedProcess(launchPath: exePath, arguments: [])
        NSApp.terminate(nil)
    }
}
