import Accelerate
import AVFoundation
import CommonCrypto

/// Lines subtitles up with what's said in the video, the way desktop subtitle-sync tools do: it
/// listens to a few minutes of the video's sound for when people are talking, then slides the
/// subtitle lines along until they best cover the talking. It also tries the 4% speed-up of
/// European (PAL) releases, which makes subtitles drift further out of step as the video goes on.
enum SubtitleSync {
    typealias Cue = NativePlayerViewController.Captions.Cue

    struct Match {
        /// Seconds to move every line; above zero is later.
        var offset: Double
        /// How much to stretch the subtitles' timeline: 1, or the PAL-to-film ratio either way.
        var scale: Double
    }

    /// Volume frames per second.
    private static let rate = 50.0
    /// How far out of step subtitles can be and still be found.
    private static let maxShift = 60.0
    /// How much of the video to listen to.
    private static let window = 240.0

    /// The move that lines `cues` up with the dialogue around `position`, or nil when the sound
    /// can't be read or there's no clear answer. Reads a few MB of audio; plain files and HLS
    /// streams both work.
    static func align(_ cues: [Cue], video: URL, around position: Double, duration: Double?,
                      assetOptions: [String: Any], makeRequest: @escaping (URL) -> URLRequest) async -> Match? {
        var start = max(0, position - 30)
        if let duration, duration.isFinite, duration > 0 { start = max(0, min(start, duration - window)) }
        let length = min(window, (duration ?? .infinity) - start)
        guard length > 30 else { return nil }
        guard let (from, speech) = try? await speech(in: video, from: start, length: length,
                                                       assetOptions: assetOptions, makeRequest: makeRequest),
              speech.count > Int(30 * rate) else { return nil }
        return bestMatch(cues, speech: speech, start: from)
    }

    // MARK: Matching

    private static func bestMatch(_ cues: [Cue], speech: [Float], start: Double) -> Match? {
        // Loudness against the clip's usual loudness, so quiet and loud films compare alike.
        let sorted = speech.sorted()
        let median = sorted[sorted.count / 2]
        let spread = max(sorted[sorted.count * 9 / 10] - sorted[sorted.count / 10], 0.01)
        var voice = speech.map { max(-3, min(3, ($0 - median) / spread)) }
        var mean: Float = 0
        vDSP_meanv(voice, 1, &mean, vDSP_Length(voice.count))
        voice = voice.map { $0 - mean }

        let shiftFrames = Int(maxShift * rate)
        let listenedTo = Double(voice.count) / rate
        var best: (score: Float, confidence: Float, match: Match)?
        for scale in [1, 25 / 23.976, 23.976 / 25] {
            // Which moments have a line on screen, from maxShift before the clip to maxShift after.
            let origin = start - maxShift
            var lines = [Float](repeating: 0, count: voice.count + 2 * shiftFrames)
            var counted = 0
            for cue in cues {
                let from = Int(((cue.start * scale) - origin) * rate)
                let to = Int(((cue.end * scale) - origin) * rate)
                guard to > 0, from < lines.count else { continue }
                for index in max(0, from)..<min(lines.count, max(from, to)) { lines[index] = 1 }
                if cue.start * scale > start - maxShift / 2, cue.start * scale < start + listenedTo + maxShift / 2 { counted += 1 }
            }
            // Too little talking to go on.
            guard counted >= 12 else { continue }
            vDSP_meanv(lines, 1, &mean, vDSP_Length(lines.count))
            lines = lines.map { $0 - mean }

            var scores = [Float](repeating: 0, count: 2 * shiftFrames + 1)
            vDSP_conv(lines, 1, voice, 1, &scores, 1, vDSP_Length(scores.count), vDSP_Length(voice.count))
            guard let (peakIndex, peak) = scores.enumerated().max(by: { $0.element < $1.element }) else { continue }
            // How far the best fit stands out from the fits more than two seconds away from it.
            let others = scores.enumerated().filter { abs($0.offset - peakIndex) > Int(2 * rate) }.map(\.element)
            guard let runnerUp = others.max(), peak > 0 else { continue }
            var othersMean: Float = 0, othersDeviation: Float = 0
            vDSP_normalize(others, 1, nil, 1, &othersMean, &othersDeviation, vDSP_Length(others.count))
            let confidence = (peak - othersMean) / max(othersDeviation, 1e-6)
            let lead = peak / max(runnerUp, 1e-6)
            guard confidence > 4, lead > 1.08 else { continue }
            let match = Match(offset: maxShift - Double(peakIndex) / rate, scale: scale)
            // A stretched timeline has to fit clearly better to be believed.
            let score = scale == 1 ? peak * 1.1 : peak
            if best == nil || score > best!.score { best = (score, confidence, match) }
        }
        return best?.match
    }

    // MARK: Hearing the dialogue

    /// How loud the voice range is in each 20 ms of the video from `start`, and the time the
    /// readings actually start at.
    private static func speech(in url: URL, from start: Double, length: Double, assetOptions: [String: Any],
                               makeRequest: @escaping (URL) -> URLRequest) async throws -> (Double, [Float])? {
        if ["m3u8", "m3u"].contains(url.pathExtension.lowercased()) {
            return try await streamSpeech(url, from: start, length: length, makeRequest: makeRequest)
        }
        if url.isFileURL {
            let asset = AVURLAsset(url: url, options: assetOptions)
            let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                    duration: CMTime(seconds: length, preferredTimescale: 600))
            return try await read(asset, range: range).map { (start, $0) }
        }
        if let found = try await fileSpeech(url, from: start, length: length, makeRequest: makeRequest) {
            return found
        }
        // Some addresses without an extension are playlists after all.
        guard url.pathExtension.isEmpty else { return nil }
        return try await streamSpeech(url, from: start, length: length, makeRequest: makeRequest)
    }

    /// The voice-range loudness of a video or audio file, decoded at 16 kHz mono.
    private static func read(_ asset: AVAsset, range: CMTimeRange?) async throws -> [Float]? {
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        if let range { reader.timeRange = range }
        guard reader.startReading() else { return nil }
        var meter = VoiceMeter()
        var samples = [Float]()
        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                return nil
            }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
            if samples.count < count { samples = [Float](repeating: 0, count: count) }
            samples.withUnsafeMutableBytes { bytes in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: bytes.baseAddress!)
            }
            samples.withUnsafeBufferPointer { meter.add(UnsafeBufferPointer(rebasing: $0[0..<count])) }
        }
        return reader.status == .completed ? meter.values : nil
    }

    /// The voice-range loudness of a sound-only file, such as a stream's AAC, MP3 or AC-3 audio.
    private static func readSound(_ url: URL) throws -> [Float]? {
        let file = try AVAudioFile(forReading: url)
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 8192) else { return nil }
        var meter = VoiceMeter()
        var finished = false
        while !finished {
            var failure: NSError?
            let status = converter.convert(to: output, error: &failure) { _, inputStatus in
                do { try file.read(into: input) } catch { input.frameLength = 0 }
                guard input.frameLength > 0 else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return input
            }
            if output.frameLength > 0, let channel = output.floatChannelData?[0] {
                meter.add(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            }
            finished = status == .endOfStream || status == .error
        }
        return meter.values
    }

    /// Loudness in the range voices sit in (roughly 300 Hz to 3 kHz), every 20 ms of 16 kHz sound.
    private struct VoiceMeter {
        private var lastInput = 0.0, highPassed = 0.0, bandPassed = 0.0
        private var sum = 0.0, count = 0
        private(set) var values: [Float] = []

        mutating func add(_ samples: UnsafeBufferPointer<Float>) {
            for sample in samples {
                let x = Double(sample)
                highPassed = 0.894 * (highPassed + x - lastInput)
                lastInput = x
                bandPassed += 0.54 * (highPassed - bandPassed)
                sum += bandPassed * bandPassed
                count += 1
                if count == 320 {
                    values.append(Float(log10(sum / 320 + 1e-10)))
                    sum = 0
                    count = 0
                }
            }
        }
    }

    // MARK: Video files

    /// The sound from part of an MP4 or QuickTime file on the web, without the picture: reads the
    /// file's index, then fetches only the sound in the stretch to listen to (a few MB, where the
    /// whole stretch would be hundreds). Apple's own reader only works on files on the device.
    private static func fileSpeech(_ url: URL, from start: Double, length: Double,
                                   makeRequest: @escaping (URL) -> URLRequest) async throws -> (Double, [Float])? {
        func fetch(_ offset: Int64, _ count: Int64) async throws -> [UInt8] {
            var request = makeRequest(url)
            request.setValue("bytes=\(offset)-\(offset + count - 1)", forHTTPHeaderField: "Range")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 206 else { throw URLError(.badServerResponse) }
            return [UInt8](data)
        }

        // The index ("moov") can be at the start or the end of the file.
        var offset: Int64 = 0
        var index: [UInt8]?
        for _ in 0..<40 {
            guard let head = try? await fetch(offset, 16), head.count >= 8 else { return nil }
            var size = Int64(MP4.u32(head, 0))
            if size == 1, head.count >= 16 { size = Int64(MP4.u64(head, 8)) }
            guard size >= 8 else { return nil }
            if MP4.type(head, 4) == "moov" {
                guard size < 64 << 20 else { return nil }
                index = try await fetch(offset, size)
                break
            }
            offset += size
        }
        guard let index, let sound = MP4.soundTrack(in: index) else { return nil }

        let first = sound.samples.firstIndex { Double($0.time) / sound.timescale >= start } ?? sound.samples.count
        let last = sound.samples.lastIndex { Double($0.time) / sound.timescale < start + length } ?? -1
        guard first <= last else { return nil }
        let chosen = Array(sound.samples[first...last])
        // Neighbouring samples come in one request; the picture between them doesn't.
        var ranges: [(offset: Int64, end: Int64)] = []
        for sample in chosen {
            if let lastRange = ranges.last, sample.offset >= lastRange.end, sample.offset - lastRange.end <= 16384 {
                ranges[ranges.count - 1].end = sample.offset + Int64(sample.size)
            } else {
                ranges.append((sample.offset, sample.offset + Int64(sample.size)))
            }
        }
        guard ranges.reduce(0, { $0 + $1.end - $1.offset }) < 60 << 20 else { return nil }

        var pieces = [[UInt8]](repeating: [], count: ranges.count)
        try await withThrowingTaskGroup(of: (Int, [UInt8]).self) { group in
            var next = 0
            func add() {
                guard next < ranges.count else { return }
                let index = next, range = ranges[index]
                group.addTask { (index, try await fetch(range.offset, range.end - range.offset)) }
                next += 1
            }
            for _ in 0..<6 { add() }
            while let (index, bytes) = try await group.next() {
                pieces[index] = bytes
                add()
            }
        }

        var stream = Data()
        var rangeIndex = 0
        for sample in chosen {
            while sample.offset >= ranges[rangeIndex].end { rangeIndex += 1 }
            let at = Int(sample.offset - ranges[rangeIndex].offset)
            let frame = pieces[rangeIndex][at..<at + sample.size]
            if let header = sound.frameHeader?(sample.size) { stream.append(contentsOf: header) }
            stream.append(contentsOf: frame)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("subtitle-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("sound.\(sound.fileExtension)")
        try stream.write(to: file)
        guard let values = try readSound(file) else { return nil }
        return (Double(chosen[0].time) / sound.timescale, values)
    }

    /// Just enough of the MP4 format to find where a file's sound is.
    private enum MP4 {
        struct Sample {
            var time: Int64
            var offset: Int64
            var size: Int
        }

        struct Sound {
            var timescale: Double
            var samples: [Sample]
            var fileExtension: String
            /// What goes in front of each sample to make a playable stream (ADTS for AAC).
            var frameHeader: ((Int) -> [UInt8])?
        }

        static func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) << 8 | UInt16(b[i + 1]) }
        static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
            UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
        }
        static func u64(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(u32(b, i)) << 32 | UInt64(u32(b, i + 4)) }
        static func type(_ b: [UInt8], _ i: Int) -> String { String(decoding: b[i..<i + 4], as: UTF8.self) }

        /// The boxes directly inside `range`, by type, with their contents' ranges.
        static func boxes(_ b: [UInt8], _ range: Range<Int>) -> [(String, Range<Int>)] {
            var found: [(String, Range<Int>)] = []
            var i = range.lowerBound
            while i + 8 <= range.upperBound {
                var size = Int(u32(b, i))
                var header = 8
                if size == 1, i + 16 <= range.upperBound { size = Int(u64(b, i + 8)); header = 16 }
                if size == 0 { size = range.upperBound - i }
                guard size >= header, i + size <= range.upperBound else { break }
                found.append((type(b, i + 4), i + header..<i + size))
                i += size
            }
            return found
        }

        static func child(_ b: [UInt8], _ range: Range<Int>, _ path: [String]) -> Range<Int>? {
            var current = range
            for name in path {
                guard let next = boxes(b, current).first(where: { $0.0 == name })?.1 else { return nil }
                current = next
            }
            return current
        }

        static func soundTrack(in moov: [UInt8]) -> Sound? {
            guard let body = boxes(moov, 0..<moov.count).first(where: { $0.0 == "moov" })?.1 else { return nil }
            for (name, track) in boxes(moov, body) where name == "trak" {
                guard let media = child(moov, track, ["mdia"]),
                      let handler = child(moov, media, ["hdlr"]), handler.count >= 12,
                      type(moov, handler.lowerBound + 8) == "soun",
                      let header = child(moov, media, ["mdhd"]),
                      let table = child(moov, media, ["minf", "stbl"]) else { continue }
                let timescale = Double(u32(moov, header.lowerBound + (moov[header.lowerBound] == 1 ? 20 : 12)))
                guard timescale > 0, let format = describe(moov, table), let samples = samples(moov, table) else { continue }
                return Sound(timescale: timescale, samples: samples, fileExtension: format.0, frameHeader: format.1)
            }
            return nil
        }

        /// The sound's format: AAC (given ADTS headers) or AC-3.
        private static func describe(_ b: [UInt8], _ table: Range<Int>) -> (String, ((Int) -> [UInt8])?)? {
            guard let stsd = child(b, table, ["stsd"]), stsd.count > 16 else { return nil }
            let entry = stsd.lowerBound + 8
            let format = type(b, entry + 4)
            if format == "ac-3" { return ("ac3", nil) }
            guard format == "mp4a" else { return nil }
            // QuickTime's newer sound descriptions are longer.
            let version = Int(u16(b, entry + 16))
            let childrenStart = entry + 36 + (version == 1 ? 16 : version == 2 ? 36 : 0)
            let entryEnd = min(stsd.upperBound, entry + Int(u32(b, entry)))
            guard childrenStart < entryEnd else { return nil }
            var esds = boxes(b, childrenStart..<entryEnd).first(where: { $0.0 == "esds" })?.1
            if esds == nil, let wave = boxes(b, childrenStart..<entryEnd).first(where: { $0.0 == "wave" })?.1 {
                esds = boxes(b, wave).first(where: { $0.0 == "esds" })?.1
            }
            guard let esds, let config = audioConfig(b, esds.lowerBound + 4..<esds.upperBound), config.count >= 2 else { return nil }
            var object = Int(config[0] >> 3)
            let frequency = Int((config[0] & 0x07) << 1 | config[1] >> 7)
            let channels = Int((config[1] >> 3) & 0x0F)
            // HE-AAC carries a plain AAC core, which is all that's needed here.
            if object == 5 || object == 29 { object = 2 }
            guard (1...4).contains(object), frequency < 13 else { return nil }
            return ("aac", { size in
                let length = size + 7
                return [0xFF, 0xF1,
                        UInt8((object - 1) << 6 | frequency << 2 | channels >> 2),
                        UInt8((channels & 3) << 6 | length >> 11),
                        UInt8((length >> 3) & 0xFF),
                        UInt8((length & 7) << 5 | 0x1F),
                        0xFC]
            })
        }

        /// The AAC settings inside an elementary stream descriptor.
        private static func audioConfig(_ b: [UInt8], _ range: Range<Int>) -> [UInt8]? {
            var i = range.lowerBound
            func length() -> Int {
                var value = 0
                for _ in 0..<4 where i < range.upperBound {
                    let byte = b[i]
                    i += 1
                    value = value << 7 | Int(byte & 0x7F)
                    if byte & 0x80 == 0 { break }
                }
                return value
            }
            while i < range.upperBound {
                let tag = b[i]
                i += 1
                let size = length()
                switch tag {
                case 0x03:
                    guard i + 3 <= range.upperBound else { return nil }
                    let flags = b[i + 2]
                    i += 3
                    if flags & 0x80 != 0 { i += 2 }
                    if flags & 0x40 != 0, i < range.upperBound { i += 1 + Int(b[i]) }
                    if flags & 0x20 != 0 { i += 2 }
                case 0x04:
                    i += 13
                case 0x05:
                    guard i + size <= range.upperBound else { return nil }
                    return Array(b[i..<i + size])
                default:
                    i += size
                }
            }
            return nil
        }

        /// Every sound sample's time, place in the file and size, from the sample tables.
        private static func samples(_ b: [UInt8], _ table: Range<Int>) -> [Sample]? {
            guard let stts = child(b, table, ["stts"]), let stsc = child(b, table, ["stsc"]),
                  let stsz = child(b, table, ["stsz"]) else { return nil }
            let fixedSize = Int(u32(b, stsz.lowerBound + 4))
            let count = Int(u32(b, stsz.lowerBound + 8))
            guard count > 0, count < 2_000_000, fixedSize != 0 || stsz.lowerBound + 12 + count * 4 <= stsz.upperBound else { return nil }
            func size(_ n: Int) -> Int { fixedSize != 0 ? fixedSize : Int(u32(b, stsz.lowerBound + 12 + n * 4)) }

            var chunks: [Int64] = []
            if let stco = child(b, table, ["stco"]) {
                let n = Int(u32(b, stco.lowerBound + 4))
                guard stco.lowerBound + 8 + n * 4 <= stco.upperBound else { return nil }
                chunks = (0..<n).map { Int64(u32(b, stco.lowerBound + 8 + $0 * 4)) }
            } else if let co64 = child(b, table, ["co64"]) {
                let n = Int(u32(b, co64.lowerBound + 4))
                guard co64.lowerBound + 8 + n * 8 <= co64.upperBound else { return nil }
                chunks = (0..<n).map { Int64(u64(b, co64.lowerBound + 8 + $0 * 8)) }
            } else {
                return nil
            }

            var samples: [Sample] = []
            samples.reserveCapacity(count)
            let runs = Int(u32(b, stsc.lowerBound + 4))
            guard runs > 0, stsc.lowerBound + 8 + runs * 12 <= stsc.upperBound else { return nil }
            var sample = 0
            for run in 0..<runs {
                let entry = stsc.lowerBound + 8 + run * 12
                let firstChunk = Int(u32(b, entry)) - 1
                let perChunk = Int(u32(b, entry + 4))
                let endChunk = run + 1 < runs ? Int(u32(b, entry + 12)) - 1 : chunks.count
                for chunk in max(0, firstChunk)..<min(endChunk, chunks.count) {
                    var offset = chunks[chunk]
                    for _ in 0..<perChunk where sample < count {
                        let length = size(sample)
                        samples.append(Sample(time: 0, offset: offset, size: length))
                        offset += Int64(length)
                        sample += 1
                    }
                }
            }

            var time: Int64 = 0
            var n = 0
            let timeRuns = Int(u32(b, stts.lowerBound + 4))
            guard stts.lowerBound + 8 + timeRuns * 8 <= stts.upperBound else { return nil }
            for run in 0..<timeRuns {
                let entry = stts.lowerBound + 8 + run * 8
                let repeats = Int(u32(b, entry))
                let delta = Int64(u32(b, entry + 4))
                for _ in 0..<repeats where n < samples.count {
                    samples[n].time = time
                    time += delta
                    n += 1
                }
            }
            return samples.isEmpty ? nil : samples
        }
    }

    // MARK: Streams

    private struct Segment {
        var url: URL
        var start: Double
        var duration: Double
        var key: URL?
        var iv: Data?
        var sequence: Int
    }

    /// Fetches just the stretch of an HLS stream to listen to (its sound-only version when it has
    /// one) and reads its sound.
    private static func streamSpeech(_ url: URL, from start: Double, length: Double,
                                     makeRequest: @escaping (URL) -> URLRequest) async throws -> (Double, [Float])? {
        func text(_ url: URL) async throws -> String? {
            let (data, _) = try await URLSession.shared.data(for: makeRequest(url))
            return String(data: data, encoding: .utf8)
        }
        func data(_ url: URL) async throws -> Data {
            let (data, response) = try await URLSession.shared.data(for: makeRequest(url))
            guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true else { throw URLError(.badServerResponse) }
            return data
        }

        guard var playlist = try await text(url), playlist.hasPrefix("#EXTM3U") else { return nil }
        var playlistURL = url
        if playlist.contains("#EXT-X-STREAM-INF"), let media = soundPlaylist(in: playlist, base: url) {
            playlistURL = media
            guard let mediaText = try await text(media) else { return nil }
            playlist = mediaText
        }
        // Live streams have no fixed timeline to line up against.
        guard playlist.contains("#EXT-X-ENDLIST") || playlist.contains("#EXT-X-PLAYLIST-TYPE:VOD"),
              let (segments, map) = parseSegments(playlist, base: playlistURL) else { return nil }
        let chosen = segments.filter { $0.start + $0.duration > start && $0.start < start + length }
        guard let first = chosen.first, chosen.count <= 150 else { return nil }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("subtitle-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var keys: [URL: Data] = [:]
        var demuxer = TransportDemuxer()
        let fragmented = map != nil
        let file = folder.appendingPathComponent("sound.mp4")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        if let map { try writer.write(contentsOf: try await data(map)) }
        for segment in chosen {
            if Task.isCancelled { return nil }
            var bytes = try await data(segment.url)
            if let keyURL = segment.key {
                if keys[keyURL] == nil { keys[keyURL] = try await data(keyURL) }
                var iv = segment.iv ?? Data(count: 16)
                if segment.iv == nil {
                    var sequence = UInt64(segment.sequence).bigEndian
                    iv.replaceSubrange(8..<16, with: Data(bytes: &sequence, count: 8))
                }
                guard let key = keys[keyURL], let clear = decrypt(bytes, key: key, iv: iv) else { return nil }
                bytes = clear
            }
            if fragmented {
                try writer.write(contentsOf: bytes)
            } else {
                demuxer.feed(bytes)
            }
        }
        try writer.close()

        let values: [Float]?
        if fragmented {
            values = try await read(AVURLAsset(url: file), range: nil)
        } else {
            guard let ext = demuxer.fileExtension, !demuxer.output.isEmpty else { return nil }
            let sound = folder.appendingPathComponent("sound.\(ext)")
            try demuxer.output.write(to: sound)
            values = try readSound(sound)
        }
        return values.map { (first.start, $0) }
    }

    /// The stream's sound-only version if it has one, otherwise its smallest version.
    private static func soundPlaylist(in master: String, base: URL) -> URL? {
        let lines = master.components(separatedBy: .newlines)
        var sound: [(uri: String, isDefault: Bool)] = []
        var smallest: (bandwidth: Int, uri: String)?
        for (index, line) in lines.enumerated() {
            if line.hasPrefix("#EXT-X-MEDIA:"), line.contains("TYPE=AUDIO"), let uri = attribute("URI", in: line) {
                sound.append((uri, line.contains("DEFAULT=YES")))
            } else if line.hasPrefix("#EXT-X-STREAM-INF:"), index + 1 < lines.count {
                let bandwidth = attribute("BANDWIDTH", in: line).flatMap(Int.init) ?? .max
                let uri = lines[index + 1].trimmingCharacters(in: .whitespaces)
                if !uri.isEmpty, smallest == nil || bandwidth < smallest!.bandwidth { smallest = (bandwidth, uri) }
            }
        }
        let uri = sound.first(where: \.isDefault)?.uri ?? sound.first?.uri ?? smallest?.uri
        return uri.flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
    }

    private static func parseSegments(_ playlist: String, base: URL) -> ([Segment], URL?)? {
        var segments: [Segment] = []
        var map: URL?
        var sequence = 0
        var time = 0.0
        var duration: Double?
        var key: URL?
        var iv: Data?
        for raw in playlist.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                sequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
            } else if line.hasPrefix("#EXT-X-MAP:") {
                map = attribute("URI", in: line).flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
            } else if line.hasPrefix("#EXT-X-KEY:") {
                switch attribute("METHOD", in: line) {
                case "NONE":
                    key = nil
                    iv = nil
                case "AES-128":
                    key = attribute("URI", in: line).flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
                    iv = attribute("IV", in: line).flatMap(hexData)
                default:
                    // Encrypted sample by sample (or with DRM): there's no reading it.
                    return nil
                }
            } else if line.hasPrefix("#EXTINF:") {
                duration = Double(line.dropFirst("#EXTINF:".count).prefix { $0 != "," })
            } else if !line.isEmpty, !line.hasPrefix("#"), let length = duration,
                      let url = URL(string: line, relativeTo: base)?.absoluteURL {
                segments.append(Segment(url: url, start: time, duration: length, key: key, iv: iv, sequence: sequence))
                time += length
                sequence += 1
                duration = nil
            }
        }
        return segments.isEmpty ? nil : (segments, map)
    }

    private static func attribute(_ name: String, in line: String) -> String? {
        guard let range = line.range(of: "(?<![A-Z-])\(name)=(\"[^\"]*\"|[^,]*)", options: .regularExpression) else { return nil }
        return String(line[range].dropFirst(name.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    private static func hexData(_ text: String) -> Data? {
        var hex = text.lowercased()
        if hex.hasPrefix("0x") { hex.removeFirst(2) }
        guard hex.count == 32 else { return nil }
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    private static func decrypt(_ data: Data, key: Data, iv: Data) -> Data? {
        guard key.count == kCCKeySizeAES128 else { return nil }
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var written = 0
        let capacity = output.count
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                input.baseAddress, data.count, out.baseAddress, capacity, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        output.count = written
        return output
    }

    /// Pulls the sound out of MPEG transport stream segments as a plain AAC, MP3 or AC-3 stream.
    private struct TransportDemuxer {
        private var programPID: Int?
        private var soundPID: Int?
        private var soundType: UInt8 = 0
        private(set) var output = Data()

        var fileExtension: String? {
            switch soundType {
            case 0x0F: "aac"
            case 0x03, 0x04: "mp3"
            case 0x81: "ac3"
            default: nil
            }
        }

        mutating func feed(_ data: Data) {
            data.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                var offset = 0
                while offset + 188 <= bytes.count {
                    guard bytes[offset] == 0x47 else {
                        offset += 1
                        continue
                    }
                    packet(bytes, at: offset)
                    offset += 188
                }
            }
        }

        private mutating func packet(_ b: UnsafeBufferPointer<UInt8>, at o: Int) {
            let unitStart = b[o + 1] & 0x40 != 0
            let pid = Int(b[o + 1] & 0x1F) << 8 | Int(b[o + 2])
            let control = (b[o + 3] >> 4) & 3
            guard control == 1 || control == 3 else { return }
            var p = o + 4
            if control == 3 { p += 1 + Int(b[o + 4]) }
            let end = o + 188
            guard p < end else { return }
            if pid == 0 {
                if unitStart, programPID == nil { programPID = programTable(b, p, end) }
            } else if pid == programPID {
                if unitStart, soundPID == nil { streamTable(b, p, end) }
            } else if pid == soundPID {
                if unitStart {
                    // Skip the packet header in front of each chunk of sound.
                    guard end - p >= 9, b[p] == 0, b[p + 1] == 0, b[p + 2] == 1 else { return }
                    p += 9 + Int(b[p + 8])
                }
                if p < end { output.append(contentsOf: UnsafeBufferPointer(rebasing: b[p..<end])) }
            }
        }

        private func programTable(_ b: UnsafeBufferPointer<UInt8>, _ p: Int, _ end: Int) -> Int? {
            var q = p + 1 + Int(b[p])
            guard q + 8 < end else { return nil }
            let sectionEnd = min(end, q + 3 + (Int(b[q + 1] & 0x0F) << 8 | Int(b[q + 2])) - 4)
            q += 8
            while q + 4 <= sectionEnd {
                let program = Int(b[q]) << 8 | Int(b[q + 1])
                if program != 0 { return Int(b[q + 2] & 0x1F) << 8 | Int(b[q + 3]) }
                q += 4
            }
            return nil
        }

        private mutating func streamTable(_ b: UnsafeBufferPointer<UInt8>, _ p: Int, _ end: Int) {
            var q = p + 1 + Int(b[p])
            guard q + 12 < end else { return }
            let sectionEnd = min(end, q + 3 + (Int(b[q + 1] & 0x0F) << 8 | Int(b[q + 2])) - 4)
            q += 12 + (Int(b[q + 10] & 0x0F) << 8 | Int(b[q + 11]))
            while q + 5 <= sectionEnd {
                let type = b[q]
                let pid = Int(b[q + 1] & 0x1F) << 8 | Int(b[q + 2])
                if [0x0F, 0x03, 0x04, 0x81].contains(type) {
                    soundPID = pid
                    soundType = type
                    return
                }
                q += 5 + (Int(b[q + 3] & 0x0F) << 8 | Int(b[q + 4]))
            }
        }
    }
}
