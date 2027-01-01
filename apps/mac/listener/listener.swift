// crimsound-listener turns speech into text for the app with the Speech framework's analyzer, which only Swift can use.
// It needs no Dictation: it gets the model by itself, once, and nothing that is said leaves this Mac.
//
// In: the length of the terms in bytes as a little-endian UInt32, the terms, one to a line, then the sound until it ends:
// 16 kHz, mono, Int16. Out, a line each: "fetch PERCENT" while the model is downloaded, "ready", "text ALL SO FAR" and
// "done", or "fail fetch" and "fail speech". What went wrong goes to the error output.
// It ends when its input does, so it never outlives the app.
import AVFoundation
import Foundation
import Speech

setvbuf(stdout, nil, _IONBF, 0)

func say(_ line: String) { print(line.replacingOccurrences(of: "\n", with: " ")) }

func fail(_ what: String, _ why: String) -> Never {
    FileHandle.standardError.write(Data("crimsound-listener: \(why)\n".utf8))
    say("fail \(what)")
    exit(1)
}

/// Exactly that many bytes, or fewer where the input ends.
func take(_ count: Int) -> Data {
    var all = Data()
    while all.count < count, let next = try? FileHandle.standardInput.read(upToCount: count - all.count), !next.isEmpty { all.append(next) }
    return all
}

let head = take(4)
guard head.count == 4 else { exit(1) }
let size = head.enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
guard size <= 1 << 20 else { fail("speech", "the terms are too long") }
let terms = String(decoding: take(size), as: UTF8.self).split(separator: "\n").map(String.init)

// The sound is read at once, and waits here until the analyzer is there.
let heard = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
let (sound, more) = AsyncStream<Data>.makeStream()
nonisolated(unsafe) var fetching = false
let state = NSLock()
Thread.detachNewThread {
    while true {
        let piece = take(3200)
        if piece.count >= 2 { more.yield(piece) }
        if piece.count < 3200 { break }
    }
    more.finish()
    if state.withLock({ fetching }) { exit(0) } // nobody waits for the model any more
}

guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else { fail("speech", "no English here") }
let writer = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
do {
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [writer]) {
        state.withLock { fetching = true }
        say("fetch 0")
        let progress = request.progress
        let watch = Task {
            var last = 0
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(200))
                let now = min(max(Int(progress.fractionCompleted * 100), 0), 100)
                if now != last { last = now; say("fetch \(now)") }
            }
        }
        try await request.downloadAndInstall()
        watch.cancel()
        _ = await watch.result
        state.withLock { fetching = false }
    }
} catch { fail("fetch", "the model did not come: \(error)") }

do {
    guard let wanted = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [writer]) else { fail("speech", "the model takes no sound") }
    let converter = wanted == heard ? nil : AVAudioConverter(from: heard, to: wanted)
    if wanted != heard && converter == nil { fail("speech", "the model wants \(wanted)") }

    let context = AnalysisContext()
    context.contextualStrings[.general] = terms
    let analyzer = SpeechAnalyzer(modules: [writer])
    try await analyzer.setContext(context)
    say("ready")

    let (input, feed) = AsyncStream<AnalyzerInput>.makeStream()
    let results = Task {
        var settled = ""
        for try await result in writer.results {
            let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            let all = settled.isEmpty ? text : text.isEmpty ? settled : "\(settled) \(text)"
            if result.isFinal { settled = all }
            say("text \(all)")
        }
    }
    try await analyzer.start(inputSequence: input)
    // If the analyzer gives up, the results say so, maybe long before the sound ends.
    Task { if case .failure(let error) = await results.result { fail("speech", "\(error)") } }
    for await piece in sound {
        let frames = AVAudioFrameCount(piece.count / 2)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: heard, frameCapacity: frames) else { continue }
        buffer.frameLength = frames
        piece.withUnsafeBytes { bytes in _ = memcpy(buffer.int16ChannelData![0], bytes.baseAddress!, Int(frames) * 2) }
        guard let converter else { feed.yield(AnalyzerInput(buffer: buffer)); continue }
        let room = AVAudioFrameCount(Double(frames) * wanted.sampleRate / heard.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: wanted, frameCapacity: room) else { continue }
        var given = false
        var trouble: NSError?
        converter.convert(to: out, error: &trouble) { _, status in
            status.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : buffer
        }
        if let trouble { fail("speech", "\(trouble)") }
        feed.yield(AnalyzerInput(buffer: out))
    }
    feed.finish()
    try await analyzer.finalizeAndFinishThroughEndOfInput()
    try await results.value
    say("done")
    exit(0)
} catch { fail("speech", "\(error)") }
