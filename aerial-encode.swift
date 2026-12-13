// aerial-encode: turn a video into the HEVC format macOS plays as an aerial wallpaper.
//
// macOS plays an aerial on the lock screen and, at unlock, slows it down to a stop and keeps that frame as the
// desktop. The slow-down only works with a file built like Apple's own aerials:
//   HEVC Main 10, 3840x2160, about 240 frames per second (each source frame repeated),
//   B-frames with HEVC temporal layers, so the file carries the `tscl`, `tsas` and `sync` sample groups.
// A normal HEVC export lacks the sample groups: the lock screen plays, but every unlock fails with
// `VideoSampleReadingErrors Code=4`. A 30 fps file gives a black lock screen.
//
// This encodes with VideoToolbox directly (VTCompressionSession, 5 temporal layers, base layer 15 fps) and
// writes the result with AVAssetWriter in passthrough, so Core Media writes the sample groups.
// AVAssetWriterInput with output settings rejects the temporal-layer keys, hence the passthrough.
//
// Build:  swiftc -O -o aerial-encode aerial-encode.swift
// Use:    aerial-encode <input> <output.mov> [--start SECONDS] [--duration SECONDS] [--bitrate BITS_PER_SECOND]
//         aerial-encode --verify <file.mov>
//         aerial-encode --thumbnail <video> <out.png> [--at SECONDS]

import AVFoundation
import Foundation
import ImageIO
import VideoToolbox

let outWidth = 3840
let outHeight = 2160
let timescale: CMTimeScale = 240_000

func fail(_ message: String, code: Int32 = 1) -> Never {
  FileHandle.standardError.write(("aerial-encode: " + message + "\n").data(using: .utf8)!)
  exit(code)
}

func usage() -> Never {
  print("""
    usage: aerial-encode <input> <output.mov> [--start SECONDS] [--duration SECONDS] [--bitrate BITS_PER_SECOND]
           aerial-encode --verify <file.mov>
           aerial-encode --thumbnail <video> <out.png> [--at SECONDS]

    Encodes any SDR 16:9 video into the format macOS needs for an aerial wallpaper and checks the result.
    Default bitrate 16500000 (about 2 MB per second of video).
    """)
  exit(2)
}

/// Runs an async call from this command-line program and waits for it.
func wait<T>(_ body: @escaping () async throws -> T) throws -> T {
  let sem = DispatchSemaphore(value: 0)
  var result: Result<T, Error>!
  Task {
    do { result = .success(try await body()) } catch { result = .failure(error) }
    sem.signal()
  }
  sem.wait()
  return try result.get()
}

// MARK: - Verify

func sampleGroups(in url: URL) throws -> Set<String> {
  let data = try Data(contentsOf: url, options: .alwaysMapped)
  var found = Set<String>()
  data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
    guard let base = raw.baseAddress else { return }
    var offset = 0
    while offset < raw.count {
      guard let hit = memmem(base + offset, raw.count - offset, "sgpd", 4) else { break }
      let i = base.distance(to: UnsafeRawPointer(hit))
      // box: size(4) 'sgpd'(4) version(1) flags(3) grouping_type(4)
      if i + 12 <= raw.count {
        let type = Data(bytes: base + i + 8, count: 4)
        if let s = String(data: type, encoding: .ascii) { found.insert(s) }
      }
      offset = i + 4
    }
  }
  return found
}

/// Returns the problems that stop macOS from slowing the video down at unlock (empty when the file is fine).
func verify(_ url: URL, quiet: Bool = false) -> [String] {
  var problems: [String] = []
  do {
    let asset = AVURLAsset(url: url)
    guard let track = try wait({ try await asset.loadTracks(withMediaType: .video).first }) else {
      return ["no video track"]
    }
    let (fps, size, formats, segments, duration) = try wait {
      (try await track.load(.nominalFrameRate), try await track.load(.naturalSize),
       try await track.load(.formatDescriptions), try await track.load(.segments), try await asset.load(.duration))
    }
    if let f = formats.first {
      if CMFormatDescriptionGetMediaSubType(f) != kCMVideoCodecType_HEVC { problems.append("codec is not HEVC") }
      let atoms = CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
      if let hvcC = atoms?["hvcC"] as? Data, hvcC.count > 1 {
        if hvcC[1] & 0x1f != 2 { problems.append("HEVC profile is not Main 10") }
      } else {
        problems.append("no hvcC box")
      }
    }
    if Int(size.width) != outWidth || Int(size.height) != outHeight {
      problems.append("size is \(Int(size.width))x\(Int(size.height)), needs \(outWidth)x\(outHeight)")
    }
    if fps < 239 { problems.append(String(format: "frame rate is %.2f fps, needs about 240", fps)) }
    if segments.first?.isEmpty == true { problems.append("the track starts with an empty edit") }
    let groups = try sampleGroups(in: url)
    let missing = ["tscl", "tsas", "sync"].filter { !groups.contains($0) }
    if !missing.isEmpty { problems.append("missing sample groups: " + missing.joined(separator: " ") + " (no HEVC temporal layers)") }
    if !quiet {
      let state = problems.isEmpty ? "ok" : "NOT ready"
      print(String(format: "%@: HEVC %dx%d, %.2f fps, %.1f s, sample groups: %@", state,
                   Int(size.width), Int(size.height), fps, duration.seconds,
                   groups.sorted().joined(separator: " ")))
    }
  } catch {
    problems.append("cannot read \(url.path): \(error.localizedDescription)")
  }
  return problems
}

// MARK: - Arguments

var args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty || args.contains("-h") || args.contains("--help") { usage() }

if args.first == "--verify" {
  guard args.count == 2 else { usage() }
  let url = URL(fileURLWithPath: args[1])
  guard FileManager.default.fileExists(atPath: url.path) else { fail("no such file: \(url.path)") }
  let problems = verify(url)
  problems.forEach { print("  - " + $0) }
  exit(problems.isEmpty ? 0 : 1)
}

if args.first == "--thumbnail" {
  // A 214x130 PNG for the tile in System Settings, the size of Apple's own tile pictures.
  guard args.count == 3 || (args.count == 5 && args[3] == "--at") else { usage() }
  let url = URL(fileURLWithPath: args[1])
  guard FileManager.default.fileExists(atPath: url.path) else { fail("no such file: \(url.path)") }
  let at = args.count == 5 ? (Double(args[4]) ?? -1) : 1
  guard at >= 0 else { fail("--at needs seconds") }
  let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
  gen.appliesPreferredTrackTransform = true
  gen.requestedTimeToleranceBefore = .zero
  gen.requestedTimeToleranceAfter = .zero
  let frame: CGImage
  do { frame = try wait { try await gen.image(at: CMTime(seconds: at, preferredTimescale: 600)).image } } catch {
    fail("cannot read a frame at \(at) s: \(error.localizedDescription)")
  }
  let (w, h) = (214, 130)
  guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
  else { fail("cannot draw the picture") }
  ctx.interpolationQuality = .high
  let scale = max(Double(w) / Double(frame.width), Double(h) / Double(frame.height))  // fill, crop the sides
  let (dw, dh) = (Double(frame.width) * scale, Double(frame.height) * scale)
  ctx.draw(frame, in: CGRect(x: (Double(w) - dw) / 2, y: (Double(h) - dh) / 2, width: dw, height: dh))
  let out = URL(fileURLWithPath: args[2])
  guard let image = ctx.makeImage(),
        let dest = CGImageDestinationCreateWithURL(out as CFURL, "public.png" as CFString, 1, nil) else { fail("cannot write \(out.path)") }
  CGImageDestinationAddImage(dest, image, nil)
  guard CGImageDestinationFinalize(dest) else { fail("cannot write \(out.path)") }
  print("wrote \(out.lastPathComponent) (\(w)x\(h), frame at \(at) s)")
  exit(0)
}

var start = 0.0
var limit = 0.0
var bitrate = 16_500_000
var positional: [String] = []
var i = 0
while i < args.count {
  let a = args[i]
  func value() -> String {
    guard i + 1 < args.count else { fail("\(a) needs a value") }
    i += 1
    return args[i]
  }
  switch a {
  case "--start": guard let v = Double(value()), v >= 0 else { fail("--start needs seconds") }; start = v
  case "--duration": guard let v = Double(value()), v > 0 else { fail("--duration needs seconds") }; limit = v
  case "--bitrate": guard let v = Int(value()), v >= 1_000_000 else { fail("--bitrate needs bits per second, at least 1000000") }; bitrate = v
  default:
    if a.hasPrefix("--") { fail("unknown option \(a)") }
    positional.append(a)
  }
  i += 1
}
guard positional.count == 2 else { usage() }
let inURL = URL(fileURLWithPath: positional[0])
let outURL = URL(fileURLWithPath: positional[1])
guard FileManager.default.fileExists(atPath: inURL.path) else { fail("no such file: \(inURL.path)") }
guard outURL.pathExtension.lowercased() == "mov" else { fail("the output must be a .mov file") }
guard inURL.standardizedFileURL != outURL.standardizedFileURL else { fail("input and output are the same file") }
if FileManager.default.fileExists(atPath: outURL.path) { fail("\(outURL.path) exists; remove it or pick another name") }

// MARK: - Source checks

let asset = AVURLAsset(url: inURL)
let track: AVAssetTrack
do {
  guard let t = try wait({ try await asset.loadTracks(withMediaType: .video).first }) else { fail("\(inURL.lastPathComponent) has no video track") }
  track = t
} catch {
  fail("cannot open \(inURL.path): \(error.localizedDescription)")
}
let (srcFPS, srcSize, transform, srcFormats, srcDuration) = try wait {
  (try await track.load(.nominalFrameRate), try await track.load(.naturalSize), try await track.load(.preferredTransform),
   try await track.load(.formatDescriptions), try await asset.load(.duration))
}
if transform.b != 0 || transform.c != 0 { fail("the video is rotated (shot in portrait?); export it upright and 16:9 first") }
if abs(srcSize.width / srcSize.height - 16.0 / 9.0) > 0.02 {
  fail("the video is \(Int(srcSize.width))x\(Int(srcSize.height)); aerials are 16:9, crop it to 16:9 first")
}
if srcSize.width < 1920 { print("note: the source is only \(Int(srcSize.width)) pixels wide; it is scaled up to 3840x2160") }
guard srcFPS > 0 else { fail("cannot read the frame rate of \(inURL.lastPathComponent)") }
if srcFPS > 240 { fail(String(format: "the source runs at %.2f fps; at most 240 fps is supported", srcFPS)) }
if let f = srcFormats.first,
   let tf = CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
   tf == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) || tf == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) {
  fail("the source is HDR; macOS aerials are SDR, so use an SDR version of the video")
}
if start >= srcDuration.seconds { fail(String(format: "--start %.1f is past the end of the video (%.1f s)", start, srcDuration.seconds)) }

// NTSC rates (29.97, 59.94, 23.976) map to 239.76 fps like Apple's files, everything else to 240 fps.
let ntsc = abs(Double(srcFPS) * 1.001 - (Double(srcFPS) * 1.001).rounded()) < 0.01 && abs(Double(srcFPS) - Double(srcFPS).rounded()) > 0.01
let frameValue: Int64 = ntsc ? 1001 : 1000
let frameDuration = CMTime(value: frameValue, timescale: timescale)
func outTime(_ n: Int64) -> CMTime { CMTime(value: n * frameValue, timescale: timescale) }

// MARK: - Reader

let reader: AVAssetReader
do { reader = try AVAssetReader(asset: asset) } catch { fail("cannot read \(inURL.path): \(error.localizedDescription)") }
let rangeDuration = limit > 0 ? CMTime(seconds: limit, preferredTimescale: 600) : CMTime.positiveInfinity
reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), duration: rangeDuration)
let pixelFormat = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat])
output.alwaysCopiesSampleData = false
reader.add(output)

// Scale anything that is not 3840x2160 (16:9 checked above).
var transfer: VTPixelTransferSession?
var pool: CVPixelBufferPool?
if Int(srcSize.width) != outWidth || Int(srcSize.height) != outHeight {
  VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
  let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                              kCVPixelBufferWidthKey as String: outWidth, kCVPixelBufferHeightKey as String: outHeight,
                              kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
  CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
  guard transfer != nil, pool != nil else { fail("cannot set up scaling") }
}
func scaled(_ pb: CVPixelBuffer) -> CVPixelBuffer {
  guard let transfer = transfer, let pool = pool else { return pb }
  var out: CVPixelBuffer?
  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
  guard let dst = out, VTPixelTransferSessionTransferImage(transfer, from: pb, to: dst) == noErr else { fail("scaling a frame failed") }
  return dst
}

// MARK: - Encoder

var sessionOut: VTCompressionSession?
let created = VTCompressionSessionCreate(
  allocator: nil, width: Int32(outWidth), height: Int32(outHeight), codecType: kCMVideoCodecType_HEVC,
  encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
  imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &sessionOut)
guard created == noErr, let session = sessionOut else { fail("this Mac has no hardware HEVC encoder (error \(created)); Apple silicon is needed") }

func set(_ key: CFString, _ value: CFTypeRef, required: Bool = true) {
  let r = VTSessionSetProperty(session, key: key, value: value)
  if r != noErr && required { fail("the HEVC encoder rejected \(key) (error \(r))") }
}
set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main10_AutoLevel)
set(kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
set(kVTCompressionPropertyKey_ExpectedFrameRate, 240 as CFNumber)
set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanTrue)
set(kVTCompressionPropertyKey_RealTime, kCFBooleanFalse)
set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 5 as CFNumber)
set(kVTCompressionPropertyKey_BaseLayerFrameRate, 15 as CFNumber)
set("NumberOfTemporalLayers" as CFString, 5 as CFNumber)
set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
VTCompressionSessionPrepareToEncodeFrames(session)

let writer: AVAssetWriter
do { writer = try AVAssetWriter(outputURL: outURL, fileType: .mov) } catch { fail("cannot write \(outURL.path): \(error.localizedDescription)") }
var writerInput: AVAssetWriterInput?
let lock = NSLock()
var pending: [CMSampleBuffer] = []
var encodeError: OSStatus = noErr
var written = 0

/// Hands the encoded frames to the writer, in passthrough.
func drain() {
  lock.lock(); let items = pending; pending.removeAll(); let err = encodeError; lock.unlock()
  if err != noErr { fail("encoding failed (error \(err))", code: 3) }
  for sb in items {
    if writerInput == nil {
      let wi = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: CMSampleBufferGetFormatDescription(sb))
      wi.expectsMediaDataInRealTime = false
      wi.mediaTimeScale = timescale
      writer.add(wi)
      guard writer.startWriting() else { fail("cannot start writing: \(String(describing: writer.error))", code: 3) }
      writer.startSession(atSourceTime: .zero)
      writerInput = wi
    }
    while !writerInput!.isReadyForMoreMediaData { usleep(1000) }
    if !writerInput!.append(sb) { fail("writing failed: \(String(describing: writer.error))", code: 3) }
    written += 1
  }
}

var n: Int64 = 0
func encode(_ pb: CVPixelBuffer, until end: CMTime) {
  while CMTimeCompare(outTime(n), end) < 0 {
    let r = VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: outTime(n), duration: frameDuration,
                                            frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
      lock.lock()
      if status != noErr { encodeError = status } else if let sample = sample { pending.append(sample) }
      lock.unlock()
    }
    if r != noErr { fail("encoding failed (error \(r))", code: 3) }
    n += 1
    if n % 32 == 0 { drain() }
  }
}

// MARK: - Run

guard reader.startReading() else { fail("cannot read \(inURL.path): \(String(describing: reader.error))") }
let t0 = Date()
var firstPTS: CMTime?
var held: (buffer: CVPixelBuffer, time: CMTime, duration: CMTime)?
var lastReport = 0.0
// Each source frame is shown until the next one starts, sampled at the output rate. For a 29.97 fps source
// that is exactly 8 copies of every frame, like Apple's files.
while let sb = output.copyNextSampleBuffer() {
  guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
  let pts = CMSampleBufferGetPresentationTimeStamp(sb)
  if firstPTS == nil { firstPTS = pts }
  let rel = CMTimeSubtract(pts, firstPTS!)
  if let h = held { encode(h.buffer, until: rel) }
  var d = CMSampleBufferGetDuration(sb)
  if !d.isValid || d.seconds <= 0 { d = CMTime(seconds: 1 / Double(srcFPS), preferredTimescale: timescale) }
  held = (scaled(pb), rel, d)
  if rel.seconds - lastReport >= 30 {
    lastReport = rel.seconds
    print(String(format: "  %.0f s of video encoded, %d s so far", rel.seconds, Int(Date().timeIntervalSince(t0))))
    fflush(stdout)
  }
}
if reader.status == .failed { fail("reading the source failed: \(String(describing: reader.error))", code: 3) }
guard let last = held else { fail("no frames in the chosen range") }
encode(last.buffer, until: CMTimeAdd(last.time, last.duration))
VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
drain()
guard let wi = writerInput else { fail("the encoder produced no frames", code: 3) }
wi.markAsFinished()
writer.endSession(atSourceTime: outTime(n))
let done = DispatchSemaphore(value: 0)
writer.finishWriting { done.signal() }
done.wait()
VTCompressionSessionInvalidate(session)
if writer.status != .completed { fail("writing failed: \(String(describing: writer.error))", code: 3) }
print(String(format: "wrote %@: %d frames, %.1f s of video, in %d s", outURL.lastPathComponent, written,
             outTime(n).seconds, Int(Date().timeIntervalSince(t0))))
let problems = verify(outURL)
problems.forEach { print("  - " + $0) }
exit(problems.isEmpty ? 0 : 1)
