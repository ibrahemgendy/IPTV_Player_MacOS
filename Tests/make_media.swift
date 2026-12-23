// Makes small test videos: a moving block, with sound that alternates quiet and loud every 4 seconds.
import AVFoundation
import VLCKit
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
/// height below 360 makes a wide movie; bars keeps it 16:9 with the black bars inside the video.
func make(_ name: String, seconds: Int, height H: Int = 360, bars: Bool = false) async throws {
    let url = dir.appendingPathComponent(name); try? FileManager.default.removeItem(at: url)
    let w = try AVAssetWriter(outputURL: url, fileType: .mp4)
    w.shouldOptimizeForNetworkUse = true
    let v = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: H,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 900_000, AVVideoMaxKeyFrameIntervalKey: 25]])
    let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: v, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: H])
    let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128000])
    w.add(v); w.add(a); w.startWriting(); w.startSession(atSourceTime: .zero)
    let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: true)!
    var frame = 0, block = 0, phase = 0
    while frame < seconds * 25 || block < seconds * 10 {
        if frame < seconds * 25, v.isReadyForMoreMediaData, frame <= block * 5 / 2 + 25 {
            var pb: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, ad.pixelBufferPool!, &pb)
            CVPixelBufferLockBaseAddress(pb!, [])
            let c = CGContext(data: CVPixelBufferGetBaseAddress(pb!), width: 640, height: H, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb!), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            c.setFillColor(CGColor(red: 0.1, green: 0.25, blue: 0.45, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 640, height: H))
            if H < 360 || bars { c.setFillColor(CGColor(red: 0, green: 0.8, blue: 0, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 24, height: H)); c.fill(CGRect(x: 616, y: 0, width: 24, height: H)) }
            if bars { c.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 640, height: 46)); c.fill(CGRect(x: 0, y: 314, width: 640, height: 46)) }
            c.setFillColor(CGColor(red: 1, green: 0.7, blue: 0.2, alpha: 1)); c.fill(CGRect(x: frame * 4 % 560, y: H / 2 - 50, width: 80, height: 100))
            CVPixelBufferUnlockBaseAddress(pb!, [])
            ad.append(pb!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 25)); frame += 1
            if frame == seconds * 25 { v.markAsFinished() }
        } else if block < seconds * 10, a.isReadyForMoreMediaData {
            let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4800)!; b.frameLength = 4800
            let amp = (block / 40) % 2 == 0 ? 0.02 : 0.5
            for i in 0..<4800 {
                let t = Double(phase) / 48000; phase += 1
                let s = (sin(2 * .pi * 300 * t) + sin(2 * .pi * 1200 * t) + sin(2 * .pi * 2800 * t)) / 3 * amp * (0.6 + 0.4 * sin(2 * .pi * 4 * t))
                b.int16ChannelData![0][i * 2] = Int16(s * 32000); b.int16ChannelData![0][i * 2 + 1] = Int16(s * 32000)
            }
            var sb: CMSampleBuffer?
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: CMTime(value: CMTimeValue(block * 4800), timescale: 48000), decodeTimeStamp: .invalid)
            CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt.formatDescription, sampleCount: 4800, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb)
            CMSampleBufferSetDataBufferFromAudioBufferList(sb!, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: b.audioBufferList)
            a.append(sb!); block += 1
            if block == seconds * 10 { a.markAsFinished() }
        } else { try await Task.sleep(for: .milliseconds(2)) }
    }
    await w.finishWriting(); print(name, w.status == .completed ? "ok" : "\(w.error!)")
}
func remux(_ sout: String, _ label: String) {
    let p = VLCMediaPlayer(options: ["--no-sout-all"]); let m = VLCMedia(path: dir.appendingPathComponent("film.mp4").path)
    m.addOption(":sout=" + sout); m.addOption(":sout-all"); p.media = m; p.play()
    let end = Date().addingTimeInterval(25)
    while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.1)); if p.state == .ended || p.state == .error { break } }
    print(label, p.state == .ended ? "ok" : "state \(p.state.rawValue)"); p.stop()
}
try await make("film.mp4", seconds: 60)
try await make("short.mp4", seconds: 8)
try await make("wide.mp4", seconds: 60, height: 268)
try await make("bars.mp4", seconds: 60, bars: true)
try? FileManager.default.createDirectory(at: dir.appendingPathComponent("hls"), withIntermediateDirectories: true)
let d = dir.path
await MainActor.run {
    remux("#std{access=file,mux=ts,dst=\(d)/film.ts}", "ts")
    remux("#std{access=file,mux=avformat{mux=matroska},dst=\(d)/film.mkv}", "mkv")
    remux("#std{access=livehttp{seglen=4,splitanywhere=false,delsegs=false,numsegs=0,index=\(d)/index.m3u8,index-url=s###.ts},mux=ts{use-key-frames},dst=\(d)/hls/s###.ts}", "hls")
}
