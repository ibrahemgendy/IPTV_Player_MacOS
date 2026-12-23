// Adds an English subtitle track, off by default, to film.mp4. Usage: make_subtitled MEDIA_DIR
import AVFoundation
let dir = URL(fileURLWithPath: CommandLine.arguments[1]), out = dir.appendingPathComponent("film_sub.mp4")
try? FileManager.default.removeItem(at: out)
func be(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8((v >> (8 * (n - 1 - $0))) & 255) } }
let font = Array("Helvetica".utf8)
let ftab = be(8 + 2 + 3 + font.count, 4) + Array("ftab".utf8) + be(1, 2) + be(1, 2) + [UInt8(font.count)] + font
let body = [UInt8](repeating: 0, count: 6) + be(1, 2) + be(0, 4) + [1, 0xFF] + [0, 0, 0, 0] + be(0, 2) + be(0, 2) + be(60, 2) + be(640, 2)
    + be(0, 2) + be(0, 2) + be(1, 2) + [0, 18] + [255, 255, 255, 255] + ftab
let entry = be(8 + body.count, 4) + Array("tx3g".utf8) + body
var fd: CMFormatDescription?
let st = entry.withUnsafeBufferPointer { CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData(allocator: nil, bigEndianTextDescriptionData: $0.baseAddress!, size: entry.count, flavor: nil, mediaType: kCMMediaType_Subtitle, formatDescriptionOut: &fd) }
precondition(st == 0, "format \(st)")
let asset = AVURLAsset(url: dir.appendingPathComponent("film.mp4")), reader = try AVAssetReader(asset: asset), writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
writer.shouldOptimizeForNetworkUse = true
var pairs: [(AVAssetWriterInput, () -> CMSampleBuffer?)] = []
for t in try await asset.load(.tracks) {
    let o = AVAssetReaderTrackOutput(track: t, outputSettings: nil); reader.add(o)
    let i = AVAssetWriterInput(mediaType: t.mediaType, outputSettings: nil, sourceFormatHint: try await t.load(.formatDescriptions)[0]); writer.add(i)
    pairs.append((i, { while let b = o.copyNextSampleBuffer() { if CMSampleBufferGetNumSamples(b) > 0 { return b } }; return nil }))
}
let si = AVAssetWriterInput(mediaType: .subtitle, outputSettings: nil, sourceFormatHint: fd); si.languageCode = "eng"; si.extendedLanguageTag = "en"; si.marksOutputTrackAsEnabled = false
writer.add(si); var n = 0
pairs.append((si, {
    guard n < 29 else { return nil }
    let text = Array("BUILT IN LINE \(n)".utf8), bytes = be(text.count, 2) + text
    var block: CMBlockBuffer?; CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
    CMBlockBufferReplaceDataBytes(with: bytes, blockBuffer: block!, offsetIntoDestination: 0, dataLength: bytes.count)
    var time = CMSampleTimingInfo(duration: CMTime(value: 2, timescale: 1), presentationTimeStamp: CMTime(value: CMTimeValue(n * 2), timescale: 1), decodeTimeStamp: .invalid), size = bytes.count, sb: CMSampleBuffer?
    CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: fd, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &time, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
    n += 1; return sb
}))
reader.startReading(); writer.startWriting(); writer.startSession(atSourceTime: .zero)
var open = pairs; let end = Date().addingTimeInterval(40)
while !open.isEmpty, Date() < end {
    var moved = false
    open.removeAll { input, next in
        guard input.isReadyForMoreMediaData else { return false }
        moved = true
        if let b = next() { input.append(b); return false }
        input.markAsFinished(); return true
    }
    if !moved { try await Task.sleep(for: .milliseconds(2)) }
}
await writer.finishWriting(); print(writer.status == .completed ? "film_sub.mp4 ok" : "\(String(describing: writer.error))")
