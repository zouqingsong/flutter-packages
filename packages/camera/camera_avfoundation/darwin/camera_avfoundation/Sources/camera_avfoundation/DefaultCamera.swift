// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import AVFoundation
import CoreMedia
import CoreMotion
import QuartzCore
#if os(iOS)
  import Flutter
  import UIKit
#elseif os(macOS)
  import FlutterMacOS
#endif

final class DefaultCamera: NSObject, Camera {
  var dartAPI: CameraEventApi?
  var onFrameAvailable: (() -> Void)?

  var videoFormat: FourCharCode = kCVPixelFormatType_32BGRA {
    didSet {
      captureVideoOutput.videoSettings = [
        kCVPixelBufferPixelFormatTypeKey as String: videoFormat
      ]
    }
  }

  private(set) var isPreviewPaused = false

  var minimumExposureOffset: CGFloat { CGFloat(captureDevice.minExposureTargetBias) }
  var maximumExposureOffset: CGFloat { CGFloat(captureDevice.maxExposureTargetBias) }
  var minimumAvailableZoomFactor: CGFloat { captureDevice.minAvailableVideoZoomFactor }
  var maximumAvailableZoomFactor: CGFloat { captureDevice.maxAvailableVideoZoomFactor }

  /// The queue on which `latestPixelBuffer` property is accessed.
  /// To avoid unnecessary contention, do not access `latestPixelBuffer` on the `captureSessionQueue`.
  private let pixelBufferSynchronizationQueue = DispatchQueue(
    label: "io.flutter.camera.pixelBufferSynchronizationQueue")

  /// The queue on which captured photos (not videos) are written to disk.
  /// Videos are written to disk by `videoAdaptor` on an internal queue managed by AVFoundation.
  private let photoIOQueue = DispatchQueue(label: "io.flutter.camera.photoIOQueue")

  /// All DefaultCamera's state access and capture session related operations should be run on this queue.
  private let captureSessionQueue: DispatchQueue

  private let mediaSettings: PlatformMediaSettings
  private var framesPerSecond: Double?
  private let mediaSettingsAVWrapper: FLTCamMediaSettingsAVWrapper

  let videoCaptureSession: CaptureSession
  let audioCaptureSession: CaptureSession

  /// A wrapper for AVCaptureDevice creation to allow for dependency injection in tests.
  private let videoCaptureDeviceFactory: VideoCaptureDeviceFactory
  private let audioCaptureDeviceFactory: AudioCaptureDeviceFactory
  private let captureDeviceInputFactory: CaptureDeviceInputFactory
  private let assetWriterFactory: AssetWriterFactory
  private let inputPixelBufferAdaptorFactory: InputPixelBufferAdaptorFactory

  /// A wrapper for CMVideoFormatDescriptionGetDimensions.
  /// Allows for alternate implementations in tests.
  private let videoDimensionsConverter: VideoDimensionsConverter

  private let deviceOrientationProvider: DeviceOrientationProvider
  #if os(iOS)
    private let motionManager = CMMotionManager()
  #endif

  private(set) var captureDevice: CaptureDevice
  // Setter exposed for tests.
  var captureVideoOutput: CaptureVideoDataOutput
  // Setter exposed for tests.
  var capturePhotoOutput: CapturePhotoOutput
  private var captureVideoInput: CaptureInput

  private var videoWriter: AssetWriter?
  private var videoWriterInput: AssetWriterInput?
  private var audioWriterInput: AssetWriterInput?
  private var assetWriterPixelBufferAdaptor: AssetWriterInputPixelBufferAdaptor?
  private var videoAdaptor: AssetWriterInputPixelBufferAdaptor?

  /// A dictionary to retain all in-progress SavePhotoDelegates. The key of the dictionary is the
  /// AVCapturePhotoSettings's uniqueID for each photo capture operation, and the value is the
  /// SavePhotoDelegate that handles the result of each photo capture operation. Note that photo
  /// capture operations may overlap, so FLTCam has to keep track of multiple delegates in progress,
  /// instead of just a single delegate reference.
  private(set) var inProgressSavePhotoDelegates = [Int64: SavePhotoDelegate]()

  private var imageStreamHandler: ImageStreamHandler?

  private var previewSize: CGSize?
  /// Set when the underlying capture device disconnects (e.g. a UVC device switching USB modes)
  /// so the sample buffer delegate stops touching a session that is no longer backed by hardware.
  private var isCaptureDeviceDisconnected = false
  var deviceOrientation: UIDeviceOrientation {
    didSet {
      guard deviceOrientation != oldValue else { return }
      updateOrientation()
    }
  }

  /// Tracks the latest pixel buffer sent from AVFoundation's sample buffer delegate callback.
  /// Used to deliver the latest pixel buffer to the flutter engine via the `copyPixelBuffer` API.
  private var latestPixelBuffer: CVPixelBuffer?

  /// Preview handoff counters, reported once a second while the session runs.
  ///
  /// A blinking preview is either frames that never arrive from the device, or
  /// frames that arrive but are never pulled into the engine. Recording stays
  /// clean in both cases, so these two rates are what separate them.
  private struct PreviewHandoffStats {
    var framesDelivered = 0
    var framesPulled = 0
    var emptyPulls = 0
    var longestGap: CFTimeInterval = 0
  }

  /// Guards `handoffStats`, which is written from the sample buffer delegate and read
  /// from the engine's texture thread.
  private let handoffStatsLock = NSLock()
  private var handoffStats = PreviewHandoffStats()
  private var lastFrameArrival: CFTimeInterval = 0
  private var handoffStatsTimer: DispatchSourceTimer?

  /// Where the preview diagnostics are written.
  ///
  /// Not the unified log: on this machine the process's `NSLog` output never
  /// arrived there, so a report from a field machine had nothing to read. A file
  /// in the app's own temporary directory is always writable, and its path is
  /// printed once per session so it can be found afterwards.
  private var diagFile: FileHandle?
  private var diagPath: String?

  private var videoRecordingPath: String?
  private(set) var isRecording = false
  private var isRecordingPaused = false
  private var isFirstVideoSample = false
  private var isAudioSetup = false
  /// Time of the end of the last sample.
  private var lastSampleEndTime = CMTime.invalid
  /// Whether the recording is disconnected.
  private var isRecordingDisconnected = false
  /// Represents sum of all pauses/interruptions during recording.
  private var recordingTimeOffset = CMTime.invalid
  /// Output to use for adjusting of recording time offset.
  private var outputForOffsetAdjusting: AVCaptureOutput?
  /// Time of the last appended video sample.
  private var lastAppendedVideoSampleTime = CMTime.invalid

  /// True when images from the camera are being streamed.
  private(set) var isStreamingImages = false

  /// Number of frames currently pending processing.
  private var streamingPendingFramesCount = 0

  /// Maximum number of frames pending processing.
  /// To limit memory consumption, limit the number of frames pending processing.
  /// After some testing, 4 was determined to be the best maximum value.
  /// https://github.com/flutter/plugins/pull/4520#discussion_r766335637
  private var maxStreamingPendingFramesCount = 4

  private var fileFormat = PlatformImageFileFormat.jpeg
  private var imageQuality: Int64 = 100
  private var lockedCaptureOrientation = UIDeviceOrientation.unknown
  private var exposureMode = PlatformExposureMode.auto
  private var focusMode = PlatformFocusMode.auto
  private var whiteBalanceMode = PlatformWhiteBalanceMode.auto
  private var flashMode: PlatformFlashMode

  private static func pigeonErrorFromNSError(_ error: NSError) -> PigeonError {
    return PigeonError(
      code: "Error \(error.code)",
      message: error.localizedDescription,
      details: error.domain)
  }

  private static func createConnection(
    captureDevice: CaptureDevice,
    videoFormat: FourCharCode,
    captureDeviceInputFactory: CaptureDeviceInputFactory
  ) throws -> (CaptureInput, CaptureVideoDataOutput, AVCaptureConnection) {
    // Setup video capture input.
    let captureVideoInput = try captureDeviceInputFactory.deviceInput(with: captureDevice)

    // Setup video capture output.
    let captureVideoOutput = AVCaptureVideoDataOutput()
    captureVideoOutput.videoSettings = [
      kCVPixelBufferPixelFormatTypeKey as String: videoFormat
    ]
    captureVideoOutput.alwaysDiscardsLateVideoFrames = true

    // Setup video capture connection. Only the video port may feed a video data output; on macOS
    // a UVC device also exposes closed-caption and metadata ports, and including them yields a
    // connection that reports itself active but never delivers sample buffers.
    let videoPorts = captureVideoInput.ports.filter { $0.mediaType == .video }
    let connection = AVCaptureConnection(
      inputPorts: videoPorts.isEmpty ? captureVideoInput.ports : videoPorts,
      output: captureVideoOutput.avOutput)

    if captureDevice.position == .front {
      connection.isVideoMirrored = true
    }

    return (captureVideoInput, captureVideoOutput, connection)
  }

  init(configuration: CameraConfiguration) throws {
    captureSessionQueue = configuration.captureSessionQueue
    mediaSettings = configuration.mediaSettings
    mediaSettingsAVWrapper = configuration.mediaSettingsWrapper
    videoCaptureSession = configuration.videoCaptureSession
    audioCaptureSession = configuration.audioCaptureSession
    videoCaptureDeviceFactory = configuration.videoCaptureDeviceFactory
    audioCaptureDeviceFactory = configuration.audioCaptureDeviceFactory
    captureDeviceInputFactory = configuration.captureDeviceInputFactory
    assetWriterFactory = configuration.assetWriterFactory
    inputPixelBufferAdaptorFactory = configuration.inputPixelBufferAdaptorFactory
    videoDimensionsConverter = configuration.videoDimensionsConverter
    deviceOrientationProvider = configuration.deviceOrientationProvider

    captureDevice = try videoCaptureDeviceFactory(configuration.initialCameraName)
    flashMode = captureDevice.hasFlash ? .auto : .off

    capturePhotoOutput = AVCapturePhotoOutput()
    capturePhotoOutput.isHighResolutionCaptureEnabled = true

    videoCaptureSession.automaticallyConfiguresApplicationAudioSession = false
    audioCaptureSession.automaticallyConfiguresApplicationAudioSession = false

    deviceOrientation = configuration.orientation

    let connection: AVCaptureConnection
    (captureVideoInput, captureVideoOutput, connection) = try DefaultCamera.createConnection(
      captureDevice: captureDevice,
      videoFormat: videoFormat,
      captureDeviceInputFactory: configuration.captureDeviceInputFactory)

    super.init()

    captureVideoOutput.setSampleBufferDelegate(self, queue: captureSessionQueue)

    videoCaptureSession.addInputWithNoConnections(captureVideoInput)
    videoCaptureSession.addOutputWithNoConnections(captureVideoOutput.avOutput)
    videoCaptureSession.addConnection(connection)

    videoCaptureSession.addOutput(capturePhotoOutput.avOutput)

    #if os(iOS)
      motionManager.startAccelerometerUpdates()
    #endif

    if configuration.mediaSettings.framesPerSecond != nil {
      // The frame rate can be changed only on a locked for configuration device.
      try mediaSettingsAVWrapper.lockDevice(captureDevice)
      defer { mediaSettingsAVWrapper.unlockDevice(captureDevice) }

      mediaSettingsAVWrapper.beginConfiguration(for: videoCaptureSession)
      defer { mediaSettingsAVWrapper.commitConfiguration(for: videoCaptureSession) }

      // Before the preset and the frame-rate work, so both describe the format that
      // will actually be delivered rather than the one the camera happened to be on.
      try applyDeviceFormat(
        for: mediaSettings.resolutionPreset,
        deviceIsLocked: true)
      try setCaptureSessionPreset(mediaSettings.resolutionPreset)

      (captureDevice.flutterActiveFormat, framesPerSecond) = FormatUtils.findBestFormat(
        for: captureDevice,
        mediaSettings: mediaSettings,
        videoDimensionsConverter: videoDimensionsConverter)

      if let framesPerSecond = framesPerSecond {
        // Set frame rate with 1/10 precision allowing non-integral values.
        let fpsNominator = floor(framesPerSecond * 10.0)
        let duration = CMTimeMake(value: 10, timescale: Int32(fpsNominator))

        mediaSettingsAVWrapper.setMinFrameDuration(duration, on: captureDevice)
        mediaSettingsAVWrapper.setMaxFrameDuration(duration, on: captureDevice)
      }
    } else {
      // If the frame rate is not important fall to a less restrictive
      // behavior (no configuration locking).
      try applyDeviceFormat(for: mediaSettings.resolutionPreset)
      try setCaptureSessionPreset(mediaSettings.resolutionPreset)
    }

    updateOrientation()

    // Handle video and audio interruptions and errors. Interruption can happen for example by
    // an incoming call during video recording. Error can happen for example when recording starts
    // during an incoming call.
    // https://github.com/flutter/flutter/issues/151253
    for session in [videoCaptureSession, audioCaptureSession] {
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(captureSessionWasInterrupted),
        name: AVCaptureSession.wasInterruptedNotification,
        object: session)

      NotificationCenter.default.addObserver(
        self,
        selector: #selector(captureSessionRuntimeError),
        name: AVCaptureSession.runtimeErrorNotification,
        object: session)
    }

    // A USB camera can vanish mid-session (e.g. the FlexionCam switching from UVC to mass
    // storage mode re-enumerates without a video interface); without this, sample buffer
    // delivery on the stale device/session can hit unexpected nil state and crash.
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(captureDeviceWasDisconnected),
      name: .AVCaptureDeviceWasDisconnected,
      object: captureDevice.avDevice)
  }

  @objc private func captureDeviceWasDisconnected(notification: NSNotification) {
    isCaptureDeviceDisconnected = true
    // Stop touching the writer from the (now dead) sample buffer delegate; the in-progress file
    // is left as-is since there is no more hardware to flush a clean finishWriting() from.
    isRecording = false
    writeDiag("capture device disconnected: \(captureDevice.avDevice.localizedName)")
    reportErrorMessage("Camera device was disconnected")
  }

  @objc private func captureSessionWasInterrupted(notification: NSNotification) {
    isRecordingDisconnected = true
    // The OS pausing the session is the most common cause of a preview that
    // blanks for a moment and comes back. Log it so a field report can be
    // matched against the moments the picture dropped. macOS has no interruption
    // reason key (that is iOS only), so the payload keys are logged instead.
    let keys = notification.userInfo?.keys.map(String.init).sorted() ?? []
    writeDiag("capture session interrupted (userInfo keys: \(keys))")
  }

  @objc private func captureSessionRuntimeError(notification: NSNotification) {
    reportErrorMessage(
      "\(String(describing: notification.userInfo?[AVCaptureSessionErrorKey] as? Error))")
  }

  // Possible values for presets are hard-coded in FLT interface having
  // corresponding AVCaptureSessionPreset counterparts.
  // If _resolutionPreset is not supported by camera there is
  // fallback to lower resolution presets.
  // If none can be selected there is error condition.
  private func setCaptureSessionPreset(
    _ resolutionPreset: PlatformResolutionPreset
  ) throws {
    switch resolutionPreset {
    case .max:
      #if os(iOS)
        if let bestFormat = highestResolutionFormat(forCaptureDevice: captureDevice) {
          videoCaptureSession.sessionPreset = .inputPriority
          do {
            try captureDevice.lockForConfiguration()
            // Set the best device format found and finish the device configuration.
            captureDevice.flutterActiveFormat = bestFormat
            captureDevice.unlockForConfiguration()
            break
          }
        }
      #else
        // macOS has no input-priority preset, and a preset alone does not change what a
        // UVC camera delivers (see `applyDeviceFormat`, which pins the device format
        // before this runs). The preset is still set: it keeps the rate and the audio
        // session in step, and it is what a built-in camera follows.
        let macOSPresets: [AVCaptureSession.Preset] = [
          .hd4K3840x2160, .hd1920x1080, .high, .hd1280x720,
        ]
        if let preset = macOSPresets.first(where: videoCaptureSession.canSetSessionPreset) {
          videoCaptureSession.sessionPreset = preset
          break
        }
      #endif
      fallthrough
    case .ultraHigh:
      if videoCaptureSession.canSetSessionPreset(.hd4K3840x2160) {
        videoCaptureSession.sessionPreset = .hd4K3840x2160
        break
      }
      if videoCaptureSession.canSetSessionPreset(.high) {
        videoCaptureSession.sessionPreset = .high
        break
      }
      fallthrough
    case .veryHigh:
      if videoCaptureSession.canSetSessionPreset(.hd1920x1080) {
        videoCaptureSession.sessionPreset = .hd1920x1080
        break
      }
      fallthrough
    case .high:
      if videoCaptureSession.canSetSessionPreset(.hd1280x720) {
        videoCaptureSession.sessionPreset = .hd1280x720
        break
      }
      fallthrough
    case .medium:
      if videoCaptureSession.canSetSessionPreset(.vga640x480) {
        videoCaptureSession.sessionPreset = .vga640x480
        break
      }
      fallthrough
    case .low:
      if videoCaptureSession.canSetSessionPreset(.cif352x288) {
        videoCaptureSession.sessionPreset = .cif352x288
        break
      }
      fallthrough
    default:
      if videoCaptureSession.canSetSessionPreset(.low) {
        videoCaptureSession.sessionPreset = .low
      } else {
        throw NSError(
          domain: NSCocoaErrorDomain,
          code: URLError.unknown.rawValue,
          userInfo: [
            NSLocalizedDescriptionKey: "No capture session available for current capture session."
          ])
      }
    }

    if #available(macOS 13.0, iOS 16.0, *) {
      // capturePhoto(with:) requires settings.maxPhotoDimensions <= the output's own
      // maxPhotoDimensions; without raising this ceiling to match the active format,
      // enableMaxResolutionPhoto's request exceeds it and AVFoundation throws.
      let supportedDims = captureDevice.flutterActiveFormat.avFormat.supportedMaxPhotoDimensions
      if let maxDims = supportedDims.max(by: { $0.width * $0.height < $1.width * $1.height }) {
        capturePhotoOutput.avOutput.maxPhotoDimensions = maxDims
      }
    }

    let size = videoDimensionsConverter(captureDevice.flutterActiveFormat)
    previewSize = CGSize(width: CGFloat(size.width), height: CGFloat(size.height))
    audioCaptureSession.sessionPreset = videoCaptureSession.sessionPreset
    logActiveFormat("preset \(resolutionPreset)")
  }

  /// The picture sizes this camera can deliver, largest first.
  ///
  /// Read from the device's own formats rather than from the preset list: a UVC
  /// camera publishes three or four of them, and any other size a caller offers is
  /// one it cannot produce. This is what lets a caller offer only what exists.
  func supportedPreviewSizes() -> [CGSize] {
    var sizes: [CGSize] = []
    for format in captureDevice.flutterFormats {
      let dimensions = videoDimensionsConverter(format)
      let size = CGSize(
        width: CGFloat(dimensions.width), height: CGFloat(dimensions.height))
      if size.width > 0, size.height > 0, !sizes.contains(size) {
        sizes.append(size)
      }
    }
    return sizes.sorted { $0.width * $0.height > $1.width * $1.height }
  }

  /// Every format this camera can deliver, one entry per size and rate.
  ///
  /// A size at 30 and the same size at 60 are two modes with very different cost,
  /// and a camera lists them separately, so both are reported: choosing 4K at 60
  /// when the machine cannot carry it is a decision only the caller can make.
  func supportedVideoFormats() -> [(width: Int, height: Int, maxFrameRate: Int, codec: String)] {
    var seen = Set<String>()
    var formats: [(width: Int, height: Int, maxFrameRate: Int, codec: String)] = []
    for format in captureDevice.flutterFormats {
      let dimensions = videoDimensionsConverter(format)
      guard dimensions.width > 0, dimensions.height > 0 else { continue }
      for range in format.flutterVideoSupportedFrameRateRanges {
        let rate = Int(range.maxFrameRate.rounded())
        guard rate > 0 else { continue }
        // AVFoundation reports the frame layout, not the stream compression: a
        // UVC camera's MJPEG or H.264 modes are decoded by the driver and never
        // reach here, so there is no codec name to report.
        let key = "\(dimensions.width)x\(dimensions.height)@\(rate)"
        guard seen.insert(key).inserted else { continue }
        formats.append((
          width: Int(dimensions.width), height: Int(dimensions.height),
          maxFrameRate: rate, codec: ""
        ))
      }
    }
    return formats.sorted {
      let leftArea = $0.width * $0.height
      let rightArea = $1.width * $1.height
      if leftArea != rightArea { return leftArea > rightArea }
      return $0.maxFrameRate > $1.maxFrameRate
    }
  }

  /// Pins one of the formats [supportedVideoFormats] listed.
  ///
  /// - Parameter frameRate: the cap to apply, not a request for exactly this rate;
  ///   a camera that offers a range ends up at the highest it has under the cap.
  func setVideoFormat(width: Int, height: Int, frameRate: Int) {
    guard
      let format = captureDevice.flutterFormats.first(where: {
        let dimensions = videoDimensionsConverter($0)
        return Int(dimensions.width) == width && Int(dimensions.height) == height
      })
    else { return }

    // The duration has to come from the format's own range. AVFoundation compares
    // durations exactly, and a computed 1/fps is not the value the camera lists
    // (60 fps here is 1000000/59999880); the setter then raises an Objective-C
    // exception, which Swift cannot catch, so a wrong number terminates the app.
    let ranges = format.avFormat.videoSupportedFrameRateRanges
    guard !ranges.isEmpty else { return }
    let target = Double(frameRate)
    let range =
      ranges
      .filter { $0.maxFrameRate + 0.5 >= target }
      .min { $0.maxFrameRate < $1.maxFrameRate }
      ?? ranges.min { $0.maxFrameRate < $1.maxFrameRate }
    guard let duration = range?.minFrameDuration else { return }

    do {
      try mediaSettingsAVWrapper.lockDevice(captureDevice)
      defer { mediaSettingsAVWrapper.unlockDevice(captureDevice) }
      captureDevice.flutterActiveFormat = format
      mediaSettingsAVWrapper.setMinFrameDuration(duration, on: captureDevice)
      mediaSettingsAVWrapper.setMaxFrameDuration(duration, on: captureDevice)
    } catch {
      reportErrorMessage("Unable to set video format: \(error)")
      return
    }
    let size = videoDimensionsConverter(format)
    previewSize = CGSize(width: CGFloat(size.width), height: CGFloat(size.height))
    writeDiag(
      "video format set to \(size.width)x\(size.height) at "
        + String(format: "%.2f", range?.maxFrameRate ?? 0) + " fps")
  }

  /// Pins the camera to the format a preset asks for.
  ///
  /// A session preset does not decide what a UVC camera delivers. Measured on a
  /// FlexionCam with every preset from `.cif352x288` to `.hd4K3840x2160`: the device
  /// kept delivering 1920×1080 in all of them, so asking for 4K gave the same picture
  /// as asking for 240p. Setting the device's own format did change the output, and it
  /// wins over a conflicting preset in both directions.
  ///
  /// macOS has no `.inputPriority` preset to hand that decision to the device, so it is
  /// made here. A camera that does not offer the requested size opens at the closest
  /// one it has, which is what the reported preview size then shows.
  ///
  /// - Parameter deviceIsLocked: whether the caller already holds the device for
  ///   configuration, as the frame-rate path in `init` does.
  private func applyDeviceFormat(
    for resolutionPreset: PlatformResolutionPreset,
    deviceIsLocked: Bool = false
  ) throws {
    #if os(macOS)
      guard let target = DefaultCamera.targetDimensions(for: resolutionPreset) else { return }
      let formats = captureDevice.flutterFormats
      guard !formats.isEmpty else { return }

      func dimensions(of format: CaptureDeviceFormat) -> CMVideoDimensions {
        videoDimensionsConverter(format)
      }

      /// Exact size if the camera has it, else the smallest one that is still at least
      /// as large, else the largest it has.
      func closest(among candidates: [CaptureDeviceFormat]) -> CaptureDeviceFormat? {
        if let exact = candidates.first(where: {
          let size = dimensions(of: $0)
          return size.width == target.width && size.height == target.height
        }) {
          return exact
        }
        let atLeastTarget = candidates.filter {
          let size = dimensions(of: $0)
          return size.width * size.height >= target.width * target.height
        }
        if let smallest = atLeastTarget.min(by: { left, right in
          let a = dimensions(of: left), b = dimensions(of: right)
          return a.width * a.height < b.width * b.height
        }) {
          return smallest
        }
        return candidates.max(by: { left, right in
          let a = dimensions(of: left), b = dimensions(of: right)
          return a.width * a.height < b.width * b.height
        })
      }

      // A device can expose formats that differ only in their pixel layout, and 4:3
      // stills modes sit alongside 16:9 video ones. Staying on the layout already in
      // use keeps the choice to the size that was asked for.
      let currentSubtype = CMFormatDescriptionGetMediaSubType(
        captureDevice.flutterActiveFormat.formatDescription)
      let sameSubtype = formats.filter {
        CMFormatDescriptionGetMediaSubType($0.formatDescription) == currentSubtype
      }
      guard let chosen = closest(among: sameSubtype) ?? closest(among: formats) else { return }

      let current = dimensions(of: captureDevice.flutterActiveFormat)
      let wanted = dimensions(of: chosen)
      guard wanted.width != current.width || wanted.height != current.height else { return }

      if !deviceIsLocked {
        try mediaSettingsAVWrapper.lockDevice(captureDevice)
        defer { mediaSettingsAVWrapper.unlockDevice(captureDevice) }
        captureDevice.flutterActiveFormat = chosen
      } else {
        captureDevice.flutterActiveFormat = chosen
      }
      writeDiag(
        "device format set to \(wanted.width)x\(wanted.height) (asked \(target.width)x"
          + "\(target.height) for \(resolutionPreset))")
    #endif
  }

  #if os(macOS)
    /// The size a preset asks for, so a device format can be matched against it.
    private static func targetDimensions(
      for resolutionPreset: PlatformResolutionPreset
    ) -> (width: Int32, height: Int32)? {
      switch resolutionPreset {
      case .max, .ultraHigh: return (3840, 2160)
      case .veryHigh: return (1920, 1080)
      case .high: return (1280, 720)
      case .medium: return (640, 480)
      case .low: return (352, 288)
      default: return nil
      }
    }
  #endif

  /// Logs the mode AVFoundation actually selected.
  ///
  /// A preview that stalls is usually a bandwidth story, and the number that
  /// decides it is the delivered frame size and rate — neither is visible from
  /// Dart, and `previewSize` only reports dimensions.
  private func logActiveFormat(_ context: String) {
    let description = captureDevice.avDevice.activeFormat.formatDescription
    let dimensions = CMVideoFormatDescriptionGetDimensions(description)
    let duration = captureDevice.avDevice.activeVideoMaxFrameDuration
    let fps = duration.value > 0
      ? Double(duration.timescale) / Double(duration.value)
      : 0
    // 32BGRA is four bytes per pixel, which is what the texture path copies.
    let megabytes = Double(dimensions.width * dimensions.height * 4) / 1_048_576
    writeDiag(
      "active format (\(context)): \(dimensions.width)x\(dimensions.height) @ "
        + String(format: "%.1f", fps) + " fps, "
        + String(format: "%.1f", megabytes) + " MB per BGRA frame")
  }

  /// Finds the highest available non-square resolution in terms of pixel count for the given device.
  /// Preferred are formats with the same subtype as current activeFormat.
  private func highestResolutionFormat(forCaptureDevice captureDevice: CaptureDevice)
    -> CaptureDeviceFormat?
  {
    let preferredSubType = CMFormatDescriptionGetMediaSubType(
      captureDevice.flutterActiveFormat.formatDescription)
    var bestFormat: CaptureDeviceFormat? = nil
    var maxPixelCount: UInt = 0
    var isBestSubTypePreferred = false

    // These formats are compressed and lossy, and unsupported by the Flutter Engine.
    let unsupportedSubTypes: [FourCharCode] = [
      1_651_798_066  // Hex for 'btp2', or kCVPixelFormatType_96VersatileBayerPacked12
    ]

    for format in captureDevice.flutterFormats {
      let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)

      // Skip formats that will crash the Flutter Engine
      if unsupportedSubTypes.contains(subType) {
        continue
      }

      let resolution = videoDimensionsConverter(format)
      let height = UInt(resolution.height)
      let width = UInt(resolution.width)

      // Guard against 1:1 resolutions provided by the iPhone 17 centre stage sensor.
      if height == width {
        continue
      }

      let pixelCount = height * width
      let isSubTypePreferred = subType == preferredSubType

      if pixelCount > maxPixelCount
        || (pixelCount == maxPixelCount && isSubTypePreferred && !isBestSubTypePreferred)
      {
        bestFormat = format
        maxPixelCount = pixelCount
        isBestSubTypePreferred = isSubTypePreferred
      }
    }
    return bestFormat
  }

  func setUpCaptureSessionForAudioIfNeeded() {
    // Don't setup audio twice or we will lose the audio.
    guard mediaSettings.enableAudio && !isAudioSetup else { return }

    let audioDevice = audioCaptureDeviceFactory()
    do {
      // Create a device input with the device and add it to the session.
      // Setup the audio input.
      let audioInput = try captureDeviceInputFactory.deviceInput(with: audioDevice)

      // Setup the audio output.
      let audioOutput = AVCaptureAudioDataOutput()

      let block = {
        #if os(iOS)
          // Set up options implicit to AVAudioSessionCategoryPlayback to avoid conflicts with other
          // plugins like video_player.
          DefaultCamera.upgradeAudioSessionCategory(
            requestedCategory: .playAndRecord,
            options: [.defaultToSpeaker, .allowBluetoothA2DP, .allowAirPlay]
          )
        #endif
      }

      if !Thread.isMainThread {
        DispatchQueue.main.sync(execute: block)
      } else {
        block()
      }

      if audioCaptureSession.canAddInput(audioInput) {
        audioCaptureSession.addInput(audioInput)

        if audioCaptureSession.canAddOutput(audioOutput) {
          audioCaptureSession.addOutput(audioOutput)
          audioOutput.setSampleBufferDelegate(self, queue: captureSessionQueue)
          isAudioSetup = true
        } else {
          reportErrorMessage("Unable to add Audio input/output to session capture")
          isAudioSetup = false
        }
      }

      // The input and output only exist from here on, so the session has to be
      // started now, and `startRunning()` blocks until it is up. Recording
      // starts at the first video sample and drops samples while the audio
      // session is not running, so without this the video freezes at its start
      // for as long as the audio takes to come up (measured: 0.7 s).
      if isAudioSetup && !audioCaptureSession.isRunning {
        audioCaptureSession.startRunning()
      }
    } catch let error as NSError {
      reportErrorMessage(error.description)
    }
  }

  // This function, although slightly modified, is also in video_player_avfoundation (in ObjC).
  // Both need to do the same thing and run on the same thread (for example main thread).
  // Configure application wide audio session manually to prevent overwriting flag
  // MixWithOthers by capture session.
  // Only change category if it is considered an upgrade which means it can only enable
  // ability to play in silent mode or ability to record audio but never disables it,
  // that could affect other plugins which depend on this global state. Only change
  // category or options if there is change to prevent unnecessary lags and silence.
  #if os(iOS)
    private static func upgradeAudioSessionCategory(
      requestedCategory: AVAudioSession.Category,
      options: AVAudioSession.CategoryOptions
    ) {
    let playCategories: Set<AVAudioSession.Category> = [.playback, .playAndRecord]
    let recordCategories: Set<AVAudioSession.Category> = [.record, .playAndRecord]
    let requiredCategories: Set<AVAudioSession.Category> = [
      requestedCategory, AVAudioSession.sharedInstance().category,
    ]

    let requiresPlay = !requiredCategories.isDisjoint(with: playCategories)
    let requiresRecord = !requiredCategories.isDisjoint(with: recordCategories)

    var finalCategory = requestedCategory
    if requiresPlay && requiresRecord {
      finalCategory = .playAndRecord
    } else if requiresPlay {
      finalCategory = .playback
    } else if requiresRecord {
      finalCategory = .record
    }

    let finalOptions = AVAudioSession.sharedInstance().categoryOptions.union(options)

    if finalCategory == AVAudioSession.sharedInstance().category
      && finalOptions == AVAudioSession.sharedInstance().categoryOptions
    {
      return
    }

    try? AVAudioSession.sharedInstance().setCategory(finalCategory, options: finalOptions)
  }
  #endif

  func reportInitializationState() {
    // Get all the state on the current thread, not the main thread.
    let state = PlatformCameraState(
      previewSize: PlatformSize(
        // previewSize is set during init, so it will never be nil.
        width: previewSize!.width,
        height: previewSize!.height
      ),
      exposureMode: exposureMode,
      focusMode: focusMode,
      whiteBalanceMode: whiteBalanceMode,
      exposurePointSupported: captureDevice.isExposurePointOfInterestSupported,
      focusPointSupported: captureDevice.isFocusPointOfInterestSupported
    )

    ensureToRunOnMainQueue { [weak self] in
      self?.dartAPI?.initialized(initialState: state) { _ in
        // Ignore any errors, as this is just an event broadcast.
      }
    }
  }

  func receivedImageStreamData() {
    streamingPendingFramesCount -= 1
  }

  func start() {
    // Logged unconditionally like the rest of this file: a UVC preview that
    // blinks usually means the session is being stopped and restarted, and the
    // log is the only place that shows it without a debugger attached.
    openDiagFile()
    writeDiag("capture session start")
    videoCaptureSession.startRunning()
    audioCaptureSession.startRunning()
    startHandoffStatsReporting()
  }

  func stop() {
    writeDiag("capture session stop")
    stopHandoffStatsReporting()
    videoCaptureSession.stopRunning()
    audioCaptureSession.stopRunning()
    // Release the frame the handoff was holding, so a stopped camera does not
    // keep a full-size picture alive.
    pixelBufferSynchronizationQueue.sync {
      latestPixelBuffer = nil
    }
  }

  private func startHandoffStatsReporting() {
    stopHandoffStatsReporting()
    lastFrameArrival = 0
    let timer = DispatchSource.makeTimerSource(queue: captureSessionQueue)
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler { [weak self] in
      self?.reportHandoffStats()
    }
    timer.resume()
    handoffStatsTimer = timer
  }

  private func stopHandoffStatsReporting() {
    handoffStatsTimer?.cancel()
    handoffStatsTimer = nil
  }

  private func reportHandoffStats() {
    handoffStatsLock.lock()
    let stats = handoffStats
    handoffStats = PreviewHandoffStats()
    handoffStatsLock.unlock()
    guard stats.framesDelivered > 0 || stats.framesPulled > 0 else { return }
    writeDiag(
      "handoff: delivered \(stats.framesDelivered)/s, pulled \(stats.framesPulled)/s, "
        + "empty pulls \(stats.emptyPulls), longest gap "
        + String(format: "%.0f", stats.longestGap * 1000) + " ms")
  }

  /// Writes one diagnostic line to the session's log file and to the system log.
  ///
  /// The file is the channel that works: `log show` never saw this process's
  /// `NSLog` output, and a flicker that only happens on the customer's machine is
  /// not something a debugger can be attached to.
  private func writeDiag(_ message: String) {
    NSLog("%@", message)
    guard let file = diagFile, let data = (message + "\n").data(using: .utf8) else { return }
    file.write(data)
  }

  /// Opens the session's log file, once, and says where it is.
  private func openDiagFile() {
    guard diagFile == nil else { return }
    let path = NSTemporaryDirectory() + "camera_preview_diag.log"
    if !FileManager.default.fileExists(atPath: path) {
      FileManager.default.createFile(atPath: path, contents: nil)
    }
    guard let file = FileHandle(forWritingAtPath: path) else { return }
    file.seekToEndOfFile()
    diagFile = file
    diagPath = path
    writeDiag("=== session start, device: \(captureDevice.avDevice.localizedName)")
  }

  func startVideoRecording(
    completion: @escaping (Result<Void, any Error>) -> Void,
    messengerForStreaming messenger: FlutterBinaryMessenger?
  ) {
    guard !isRecording else {
      completion(
        .failure(
          PigeonError(
            code: "Error",
            message: "Video is already recording",
            details: nil)))
      return
    }

    if let messenger = messenger {
      startImageStream(with: messenger) { [weak self] error in
        self?.setUpVideoRecording(completion: completion)
      }
      return
    }

    setUpVideoRecording(completion: completion)
  }

  /// Main logic to setup the video recording.
  private func setUpVideoRecording(completion: @escaping (Result<Void, any Error>) -> Void) {
    let videoRecordingPath: String
    do {
      videoRecordingPath = try getTemporaryFilePath(
        withExtension: "mp4",
        subfolder: "videos",
        prefix: "REC_")
      self.videoRecordingPath = videoRecordingPath
    } catch let error as NSError {
      completion(.failure(DefaultCamera.pigeonErrorFromNSError(error)))
      return
    }

    guard setupWriter(forPath: videoRecordingPath) else {
      completion(
        .failure(
          PigeonError(
            code: "IOError",
            message: "Setup Writer Failed",
            details: nil)))
      return
    }

    // startWriting should not be called in didOutputSampleBuffer where it can cause state
    // in which isRecording is true but videoWriter.status is .unknown
    // in stopVideoRecording if it is called after startVideoRecording but before
    // didOutputSampleBuffer had chance to call startWriting and lag at start of video
    // https://github.com/flutter/flutter/issues/132016
    // https://github.com/flutter/flutter/issues/151319
    guard let videoWriter = videoWriter, videoWriter.startWriting() else {
      completion(
        .failure(
          PigeonError(
            code: "IOError",
            message: "AVAssetWriter failed to start writing",
            details: videoWriter?.error?.localizedDescription)))
      return
    }
    isFirstVideoSample = true
    isRecording = true
    isRecordingPaused = false
    isRecordingDisconnected = false
    recordingTimeOffset = CMTime.zero
    outputForOffsetAdjusting = captureVideoOutput.avOutput
    lastAppendedVideoSampleTime = CMTime.negativeInfinity
    completion(.success(()))
  }

  private func setupWriter(forPath path: String) -> Bool {
    setUpCaptureSessionForAudioIfNeeded()

    let videoWriter: AssetWriter

    do {
      videoWriter = try assetWriterFactory(URL(fileURLWithPath: path), .mp4)
      self.videoWriter = videoWriter
    } catch let error as NSError {
      reportErrorMessage(error.description)
      return false
    }

    var videoSettings = mediaSettingsAVWrapper.recommendedVideoSettingsForAssetWriter(
      withFileType:
        AVFileType.mp4,
      for: captureVideoOutput
    )

    if mediaSettings.videoBitrate != nil || framesPerSecond != nil {
      var compressionProperties: [String: Any] = [:]

      if let videoBitrate = mediaSettings.videoBitrate {
        compressionProperties[AVVideoAverageBitRateKey] = Int(videoBitrate)
      }

      if let framesPerSecond = framesPerSecond {
        compressionProperties[AVVideoExpectedSourceFrameRateKey] = framesPerSecond
      }

      videoSettings?[AVVideoCompressionPropertiesKey] = compressionProperties
    }

    let videoWriterInput = mediaSettingsAVWrapper.assetWriterVideoInput(
      withOutputSettings: videoSettings)
    self.videoWriterInput = videoWriterInput

    let sourcePixelBufferAttributes: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: videoFormat
    ]

    videoAdaptor = inputPixelBufferAdaptorFactory(videoWriterInput, sourcePixelBufferAttributes)

    videoWriterInput.expectsMediaDataInRealTime = true

    // Add the audio input
    if mediaSettings.enableAudio {
      var audioChannelLayout = AudioChannelLayout()
      audioChannelLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono

      let audioChannelLayoutData = withUnsafeBytes(of: &audioChannelLayout) { Data($0) }

      var audioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 44100.0,
        AVNumberOfChannelsKey: 1,
        AVChannelLayoutKey: audioChannelLayoutData,
      ]

      if let audioBitrate = mediaSettings.audioBitrate {
        audioSettings[AVEncoderBitRateKey] = Int(audioBitrate)
      }

      let newAudioWriterInput = mediaSettingsAVWrapper.assetWriterAudioInput(
        withOutputSettings: audioSettings)
      newAudioWriterInput.expectsMediaDataInRealTime = true
      mediaSettingsAVWrapper.addInput(newAudioWriterInput, to: videoWriter)
      self.audioWriterInput = newAudioWriterInput
    }

    if flashMode == .torch {
      try? captureDevice.lockForConfiguration()
      captureDevice.torchMode = .on
      captureDevice.unlockForConfiguration()
    }

    mediaSettingsAVWrapper.addInput(videoWriterInput, to: videoWriter)

    captureVideoOutput.setSampleBufferDelegate(self, queue: captureSessionQueue)

    return true
  }

  func pauseVideoRecording() {
    isRecordingPaused = true
    isRecordingDisconnected = true
  }

  func resumeVideoRecording() {
    isRecordingPaused = false
  }

  func stopVideoRecording(completion: @escaping (Result<String, any Error>) -> Void) {
    guard isRecording else {
      let error = NSError(
        domain: NSCocoaErrorDomain,
        code: URLError.resourceUnavailable.rawValue,
        userInfo: [NSLocalizedDescriptionKey: "Video is not recording!"]
      )
      completion(.failure(DefaultCamera.pigeonErrorFromNSError(error)))
      return
    }

    isRecording = false

    // When `isRecording` is true `startWriting` was already called so `videoWriter.status`
    // is always either `.writing` or `.failed` and `finishWriting` does not throw exceptions so
    // there is no need to check `videoWriter.status`
    videoWriter?.finishWriting { [weak self] in
      guard let strongSelf = self else { return }

      if strongSelf.videoWriter?.status == .completed {
        strongSelf.updateOrientation()
        completion(.success(strongSelf.videoRecordingPath!))
        strongSelf.videoRecordingPath = nil
      } else {
        completion(
          .failure(
            PigeonError(
              code: "IOError",
              message: "AVAssetWriter could not finish writing!",
              details: nil)))
      }
    }
  }

  /// Enables full-resolution still capture when the max preset is requested,
  /// using the modern `maxPhotoDimensions` API where available.
  private func enableMaxResolutionPhoto(_ settings: AVCapturePhotoSettings) {
    guard mediaSettings.resolutionPreset == .max else { return }
    if #available(macOS 13.0, iOS 16.0, *) {
      // Ask the format that is active *now*, and only for a size it lists.
      // AVFoundation throws NSInvalidArgumentException when the settings name a
      // dimension the active format does not offer, and two things routinely
      // make that happen: the output's ceiling was recorded for the format of
      // the moment the preset was chosen (a session preset takes effect
      // asynchronously), and USB cameras often report no still dimensions at
      // all. Leaving the setting alone captures at the format's default size,
      // which is what happens when it is not supported anyway.
      let supported = captureDevice.flutterActiveFormat.avFormat.supportedMaxPhotoDimensions
      guard
        let largest = supported.max(by: {
          $0.width * $0.height < $1.width * $1.height
        })
      else {
        return
      }
      let ceiling = capturePhotoOutput.avOutput.maxPhotoDimensions
      if ceiling.width != largest.width || ceiling.height != largest.height {
        // Bring the output's own ceiling to the format that is active, so the
        // request below stays within it.
        capturePhotoOutput.avOutput.maxPhotoDimensions = largest
      }
      settings.maxPhotoDimensions = largest
    } else {
      settings.isHighResolutionPhotoEnabled = true
    }
  }

  func captureToFile(completion: @escaping (Result<String, any Error>) -> Void) {
    var settings = AVCapturePhotoSettings()

    enableMaxResolutionPhoto(settings)

    let fileExtension: String

    let isHEVCCodecAvailable = capturePhotoOutput.availablePhotoCodecTypes.contains(
      .hevc)

    if fileFormat == .heif, isHEVCCodecAvailable {
      settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
      fileExtension = "heif"
    } else {
      fileExtension = "jpg"
      if imageQuality < 100 {
        settings = AVCapturePhotoSettings(format: [
          AVVideoCodecKey: AVVideoCodecType.jpeg,
          AVVideoCompressionPropertiesKey: [
            AVVideoQualityKey: CGFloat(imageQuality) / 100.0
          ],
        ])
        enableMaxResolutionPhoto(settings)
      }
    }

    // Setting the flash mode requires macOS 13.0, so it is skipped on earlier
    // systems rather than forcing the app's deployment target up to 13.0.
    if #available(macOS 13.0, *), flashMode != .torch {
      settings.flashMode = getAVCaptureFlashMode(for: flashMode)
    }

    let path: String
    do {
      path = try getTemporaryFilePath(
        withExtension: fileExtension,
        subfolder: "pictures",
        prefix: "CAP_")
    } catch let error as NSError {
      completion(.failure(DefaultCamera.pigeonErrorFromNSError(error)))
      return
    }

    let savePhotoDelegate = SavePhotoDelegate(
      path: path,
      ioQueue: photoIOQueue,
      completionHandler: { [weak self] path, error in
        guard let strongSelf = self else { return }

        strongSelf.captureSessionQueue.async { [weak self] in
          self?.inProgressSavePhotoDelegates.removeValue(forKey: settings.uniqueID)
        }

        if let error = error {
          completion(.failure(DefaultCamera.pigeonErrorFromNSError(error as NSError)))
        } else {
          assert(path != nil, "Path must not be nil if no error.")
          completion(.success(path!))
        }
      }
    )

    assert(
      DispatchQueue.getSpecific(key: captureSessionQueueSpecificKey)
        == captureSessionQueueSpecificValue,
      "save photo delegate references must be updated on the capture session queue")
    inProgressSavePhotoDelegates[settings.uniqueID] = savePhotoDelegate
    capturePhotoOutput.capturePhoto(with: settings, delegate: savePhotoDelegate)
  }

  private func getTemporaryFilePath(
    withExtension ext: String,
    subfolder: String,
    prefix: String
  ) throws -> String {
    let temporaryDirectory = FileManager.default.temporaryDirectory

    let fileDirectory = temporaryDirectory.appendingPathComponent("camera").appendingPathComponent(
      subfolder)
    let fileName = prefix + UUID().uuidString
    let file = fileDirectory.appendingPathComponent(fileName).appendingPathExtension(ext).path

    let fileManager = FileManager.default
    if !fileManager.fileExists(atPath: fileDirectory.path) {
      try fileManager.createDirectory(
        at: fileDirectory,
        withIntermediateDirectories: true,
        attributes: nil)
    }

    return file
  }

  private func updateOrientation() {
    #if os(iOS)
      guard !isRecording else { return }

      let orientation =
        (lockedCaptureOrientation != .unknown)
        ? lockedCaptureOrientation
        : deviceOrientation

      updateOrientation(orientation, forCaptureOutput: capturePhotoOutput)
      updateOrientation(orientation, forCaptureOutput: captureVideoOutput)
    #endif
  }

  #if os(iOS)
    private func updateOrientation(
      _ orientation: UIDeviceOrientation, forCaptureOutput captureOutput: CaptureOutput
    ) {
      if let connection = captureOutput.connection(with: .video),
        connection.isVideoOrientationSupported
      {
        connection.videoOrientation = videoOrientation(forDeviceOrientation: orientation)
      }
    }

    private func videoOrientation(forDeviceOrientation deviceOrientation: UIDeviceOrientation)
      -> AVCaptureVideoOrientation
    {
      switch deviceOrientation {
      case .portrait:
        return .portrait
      case .landscapeLeft:
        return .landscapeRight
      case .landscapeRight:
        return .landscapeLeft
      case .portraitUpsideDown:
        return .portraitUpsideDown
      default:
        return .portrait
      }
    }
  #endif

  func lockCaptureOrientation(_ pigeonOrientation: PlatformDeviceOrientation) {
    let orientation = getUIDeviceOrientation(for: pigeonOrientation)
    if lockedCaptureOrientation != orientation {
      lockedCaptureOrientation = orientation
      updateOrientation()
    }
  }

  func unlockCaptureOrientation() {
    lockedCaptureOrientation = .unknown
    updateOrientation()
  }

  func setImageFileFormat(_ fileFormat: PlatformImageFileFormat) {
    self.fileFormat = fileFormat
  }

  func setJpegImageQuality(_ quality: Int64) {
    self.imageQuality = quality
  }

  func setExposureMode(_ mode: PlatformExposureMode) {
    exposureMode = mode
    applyExposureMode()
  }

  private func applyExposureMode() {
    try? captureDevice.lockForConfiguration()
    switch exposureMode {
    case .locked:
      // AVCaptureExposureMode.autoExpose automatically adjusts the exposure one time, and then locks exposure for the device
      if captureDevice.isExposureModeSupported(.autoExpose) {
        captureDevice.exposureMode = .autoExpose
      }
    case .auto:
      if captureDevice.isExposureModeSupported(.continuousAutoExposure) {
        captureDevice.exposureMode = .continuousAutoExposure
      } else if captureDevice.isExposureModeSupported(.autoExpose) {
        captureDevice.exposureMode = .autoExpose
      }
    @unknown default:
      assertionFailure("Unknown exposure mode")
    }
    captureDevice.unlockForConfiguration()
  }

  func setExposureOffset(_ offset: Double) {
    try? captureDevice.lockForConfiguration()
    captureDevice.setExposureTargetBias(Float(offset), completionHandler: nil)
    captureDevice.unlockForConfiguration()
  }

  func setExposurePoint(
    _ point: PlatformPoint?, withCompletion completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    guard captureDevice.isExposurePointOfInterestSupported else {
      completion(
        .failure(
          PigeonError(
            code: "setExposurePointFailed",
            message: "Device does not have exposure point capabilities",
            details: nil)))
      return
    }

    let orientation = UIDevice.current.orientation
    try? captureDevice.lockForConfiguration()
    // A nil point resets to the center.
    let exposurePoint = cgPoint(
      for: point ?? PlatformPoint(x: 0.5, y: 0.5), withOrientation: orientation)
    captureDevice.exposurePointOfInterest = exposurePoint
    captureDevice.unlockForConfiguration()
    // Retrigger auto exposure
    applyExposureMode()
    completion(.success(()))
  }

  func setFocusMode(_ mode: PlatformFocusMode) {
    focusMode = mode
    applyFocusMode()
  }

  func setFocusPoint(
    _ point: PlatformPoint?, completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    guard captureDevice.isFocusPointOfInterestSupported else {
      completion(
        .failure(
          PigeonError(
            code: "setFocusPointFailed",
            message: "Device does not have focus point capabilities",
            details: nil)))
      return
    }

    let orientation = deviceOrientationProvider.orientation
    try? captureDevice.lockForConfiguration()
    // A nil point resets to the center.
    captureDevice.focusPointOfInterest =
      cgPoint(
        for: point ?? PlatformPoint(x: 0.5, y: 0.5),
        withOrientation: orientation)

    captureDevice.unlockForConfiguration()
    // Retrigger auto focus
    applyFocusMode()
    completion(.success(()))
  }

  private func applyFocusMode() {
    applyFocusMode(focusMode, onDevice: captureDevice)
  }

  private func applyFocusMode(
    _ focusMode: PlatformFocusMode, onDevice captureDevice: CaptureDevice
  ) {
    try? captureDevice.lockForConfiguration()
    switch focusMode {
    case .locked:
      // AVCaptureFocusMode.autoFocus automatically adjusts the focus one time, and then locks focus
      if captureDevice.isFocusModeSupported(.autoFocus) {
        captureDevice.focusMode = .autoFocus
      }
    case .auto:
      if captureDevice.isFocusModeSupported(.continuousAutoFocus) {
        captureDevice.focusMode = .continuousAutoFocus
      } else if captureDevice.isFocusModeSupported(.autoFocus) {
        captureDevice.focusMode = .autoFocus
      }
    @unknown default:
      assertionFailure("Unknown focus mode")
    }
    captureDevice.unlockForConfiguration()
  }

  private func cgPoint(
    for point: PlatformPoint, withOrientation orientation: UIDeviceOrientation
  )
    -> CGPoint
  {
    var x = point.x
    var y = point.y
    switch orientation {
    case .portrait:  // 90 ccw
      y = 1 - point.x
      x = point.y
    case .portraitUpsideDown:  // 90 cw
      x = 1 - point.y
      y = point.x
    case .landscapeRight:  // 180
      x = 1 - point.x
      y = 1 - point.y
    case .landscapeLeft:
      // No rotation required
      break
    default:
      // No rotation required
      break
    }
    return CGPoint(x: x, y: y)
  }

  func setZoomLevel(
    _ zoom: CGFloat, withCompletion completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    if zoom < captureDevice.minAvailableVideoZoomFactor
      || zoom > captureDevice.maxAvailableVideoZoomFactor
    {
      completion(
        .failure(
          PigeonError(
            code: "ZOOM_ERROR",
            message:
              "Zoom level out of bounds (zoom level should be between \(captureDevice.minAvailableVideoZoomFactor) and \(captureDevice.maxAvailableVideoZoomFactor).",
            details: nil)))
      return
    }

    do {
      try captureDevice.lockForConfiguration()
    } catch let error as NSError {
      completion(.failure(DefaultCamera.pigeonErrorFromNSError(error)))
      return
    }

    captureDevice.videoZoomFactor = zoom
    captureDevice.unlockForConfiguration()
    completion(.success(()))
  }

  func setVideoStabilizationMode(
    _ mode: PlatformVideoStabilizationMode,
    withCompletion completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    #if os(iOS)
      let stabilizationMode = getAvCaptureVideoStabilizationMode(mode)

      guard captureDevice.isVideoStabilizationModeSupported(stabilizationMode) else {
        completion(
          .failure(
            PigeonError(
              code: "VIDEO_STABILIZATION_ERROR",
              message: "Unavailable video stabilization mode.",
              details: [
                "requested_mode": stabilizationMode.rawValue
              ]
            ))
        )
        return
      }
      if let connection = captureVideoOutput.connection(with: .video) {
        connection.preferredVideoStabilizationMode = stabilizationMode
      }
      completion(.success(()))
    #else
      guard mode == .off else {
        completion(
          .failure(
            PigeonError(
              code: "VIDEO_STABILIZATION_ERROR",
              message: "Video stabilization is not supported on macOS.",
              details: nil
            ))
        )
        return
      }
      completion(.success(()))
    #endif
  }

  func isVideoStabilizationModeSupported(_ mode: PlatformVideoStabilizationMode) -> Bool {
    #if os(iOS)
      let stabilizationMode = getAvCaptureVideoStabilizationMode(mode)
      return captureDevice.isVideoStabilizationModeSupported(stabilizationMode)
    #else
      return mode == .off
    #endif
  }

  func setFlashMode(
    _ mode: PlatformFlashMode,
    withCompletion completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    switch mode {
    case .torch:
      guard captureDevice.hasTorch else {
        completion(
          .failure(
            PigeonError(
              code: "setFlashModeFailed",
              message: "Device does not support torch mode",
              details: nil))
        )
        return
      }
      guard captureDevice.isTorchAvailable else {
        completion(
          .failure(
            PigeonError(
              code: "setFlashModeFailed",
              message: "Torch mode is currently not available",
              details: nil)))
        return
      }
      if captureDevice.torchMode != .on {
        try? captureDevice.lockForConfiguration()
        captureDevice.torchMode = .on
        captureDevice.unlockForConfiguration()
      }
    case .off, .auto, .always:
      guard captureDevice.hasFlash else {
        completion(
          .failure(
            PigeonError(
              code: "setFlashModeFailed",
              message: "Device does not have flash capabilities",
              details: nil)))
        return
      }
      let avFlashMode = getAVCaptureFlashMode(for: mode)
      guard capturePhotoOutput.supportedFlashModes.contains(avFlashMode)
      else {
        completion(
          .failure(
            PigeonError(
              code: "setFlashModeFailed",
              message: "Device does not support this specific flash mode",
              details: nil)))
        return
      }
      if captureDevice.torchMode != .off {
        try? captureDevice.lockForConfiguration()
        captureDevice.torchMode = .off
        captureDevice.unlockForConfiguration()
      }
    @unknown default:
      assertionFailure("Unknown flash mode")
    }

    flashMode = mode
    completion(.success(()))
  }

  // The manual controls below have no AVFoundation equivalent on macOS, including for external
  // UVC devices; they are no-ops there and are driven over the camera's WebSocket channel instead.
  func setManualFocusDistance(_ distance: Double) {
    #if os(iOS)
      guard let device = captureDevice as? AVCaptureDevice else {
        print("❌ Cannot access AVCaptureDevice for manual focus")
        return
      }
    
    print("📱 Device: \(device.localizedName)")
    print("📱 Position: \(device.position.rawValue)")
    print("📱 Current lens position: \(device.lensPosition)")
    
    guard device.isFocusModeSupported(.locked) else {
      print("❌ Manual focus (.locked) not supported on this device")
      return
    }
    
    // Check if device supports manual lens positioning
    guard device.isLockingFocusWithCustomLensPositionSupported else {
      print("❌ Manual lens positioning not supported on this device")
      return
    }
    
    print("✅ Device supports manual focus")
    
    do {
      try captureDevice.lockForConfiguration()
      
      print("🎯 Setting manual focus distance to: \(distance)")
      print("🔄 Current focus mode: \(device.focusMode.rawValue)")
      
      // Set focus mode to locked and lens position in one atomic operation
      device.setFocusModeLocked(lensPosition: Float(distance), completionHandler: { (time) in
        print("✅ Focus distance set to \(distance) at time: \(time)")
        print("📱 New lens position: \(device.lensPosition)")
      })
      
      // Update our internal focus mode to locked (not manual since we removed manual)
      focusMode = .locked
      
      captureDevice.unlockForConfiguration()
      print("🔓 Device configuration unlocked")
    } catch {
      print("❌ Failed to set manual focus distance: \(error)")
    }
    #endif
  }

  func setManualExposureTime(_ exposureTime: Int) {
    #if os(iOS)
      guard let device = captureDevice as? AVCaptureDevice else {
        print("Cannot access AVCaptureDevice for manual exposure")
        return
      }
    
    guard device.isExposureModeSupported(.custom) else {
      print("Manual exposure not supported on this device")
      return
    }
    
    do {
      try captureDevice.lockForConfiguration()
      
      // Set exposure mode to custom (this is the manual exposure mode in AVFoundation)
      device.exposureMode = .custom
      exposureMode = .locked  // Update our internal state to locked
      
      // Convert microseconds to CMTime
      let exposureDuration = CMTimeMake(value: Int64(exposureTime), timescale: 1_000_000)
      let activeFormat = device.activeFormat
      let minExposure = activeFormat.minExposureDuration
      let maxExposure = activeFormat.maxExposureDuration
      
      // Clamp the exposure time to supported range
      let clampedExposure: CMTime
      if CMTimeCompare(exposureDuration, minExposure) < 0 {
        clampedExposure = minExposure
      } else if CMTimeCompare(exposureDuration, maxExposure) > 0 {
        clampedExposure = maxExposure
      } else {
        clampedExposure = exposureDuration
      }
      
      // Get current ISO or use a reasonable default
      let currentISO = device.iso
      device.setExposureModeCustom(duration: clampedExposure, iso: currentISO, completionHandler: nil)
      captureDevice.unlockForConfiguration()
    } catch {
      print("Failed to set manual exposure time: \(error)")
    }
    #endif
  }

  func setManualIso(_ iso: Int) {
    #if os(iOS)
      guard let device = captureDevice as? AVCaptureDevice else {
        print("Cannot access AVCaptureDevice for manual ISO")
        return
      }
    
    guard device.isExposureModeSupported(.custom) else {
      print("Manual exposure not supported on this device")
      return
    }
    
    do {
      try captureDevice.lockForConfiguration()
      
      // Set exposure mode to custom (this is the manual exposure mode in AVFoundation)
      device.exposureMode = .custom
      exposureMode = .locked  // Update our internal state to locked
      
      let activeFormat = device.activeFormat
      let minISO = activeFormat.minISO
      let maxISO = activeFormat.maxISO
      
      // Clamp the ISO to supported range
      let clampedISO = Float(max(Int(minISO), min(iso, Int(maxISO))))
      
      // Get current exposure duration or use a reasonable default
      let currentDuration = device.exposureDuration
      device.setExposureModeCustom(duration: currentDuration, iso: clampedISO, completionHandler: nil)
      captureDevice.unlockForConfiguration()
    } catch {
      print("Failed to set manual ISO: \(error)")
    }
    #endif
  }

  func setWhiteBalanceMode(
    _ mode: PlatformWhiteBalanceMode,
    withCompletion completion: @escaping (_ error: FlutterError?) -> Void
  ) {
    whiteBalanceMode = mode

    guard let device = captureDevice as? AVCaptureDevice else {
      completion(nil)
      return
    }

    do {
      try device.lockForConfiguration()
      defer { device.unlockForConfiguration() }

      switch mode {
      case .auto:
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
          device.whiteBalanceMode = .continuousAutoWhiteBalance
        } else if device.isWhiteBalanceModeSupported(.autoWhiteBalance) {
          device.whiteBalanceMode = .autoWhiteBalance
        }
      case .locked:
        if device.isWhiteBalanceModeSupported(.locked) {
          device.whiteBalanceMode = .locked
        }
      @unknown default:
        break
      }
      completion(nil)
    } catch {
      completion(
        FlutterError(
          code: "setWhiteBalanceModeFailed",
          message: "Failed to set white balance mode",
          details: String(describing: error)
        )
      )
    }
  }

  func setManualColorTemperature(_ colorTemperature: Int) {
    #if os(iOS)
      guard let device = captureDevice as? AVCaptureDevice else {
        return
      }

      guard device.isWhiteBalanceModeSupported(.locked) else {
        return
      }

    do {
      try device.lockForConfiguration()
      defer { device.unlockForConfiguration() }

      let clampedTemperature = max(2000.0, min(8000.0, Double(colorTemperature)))
      let targetGains = device.deviceWhiteBalanceGains(
        for: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
          temperature: Float(clampedTemperature),
          tint: 0
        )
      )

      let maxGain = device.maxWhiteBalanceGain
      let gains = AVCaptureDevice.WhiteBalanceGains(
        redGain: max(1.0, min(targetGains.redGain, maxGain)),
        greenGain: max(1.0, min(targetGains.greenGain, maxGain)),
        blueGain: max(1.0, min(targetGains.blueGain, maxGain))
      )

      device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
      whiteBalanceMode = .locked
    } catch {
      // Best-effort behavior to match existing manual control semantics.
    }
    #endif
  }

  func getMinColorTemperature() -> Int {
    return 2000
  }

  func getMaxColorTemperature() -> Int {
    return 8000
  }

  func setFrameRateRange(
    minFrameRate: Int,
    maxFrameRate: Int,
    withCompletion completion: @escaping (_ error: FlutterError?) -> Void
  ) {
    guard let device = captureDevice as? AVCaptureDevice else {
      completion(nil)
      return
    }

    do {
      try device.lockForConfiguration()
      defer { device.unlockForConfiguration() }

      let minDuration = CMTime(value: 1, timescale: CMTimeScale(max(minFrameRate, 1)))
      let maxDuration = CMTime(value: 1, timescale: CMTimeScale(max(maxFrameRate, 1)))
      device.activeVideoMinFrameDuration = minDuration
      device.activeVideoMaxFrameDuration = maxDuration
      completion(nil)
    } catch {
      completion(
        FlutterError(
          code: "setFrameRateRangeFailed",
          message: "Failed to set frame rate range",
          details: String(describing: error)
        )
      )
    }
  }

  func getSupportedFrameRateRanges() -> [(Int64, Int64)] {
    return captureDevice.flutterActiveFormat.flutterVideoSupportedFrameRateRanges.map { range in
      (Int64(range.minFrameRate.rounded()), Int64(range.maxFrameRate.rounded()))
    }
  }

  func setVideoStabilization(
    _ enabled: Bool,
    withCompletion completion: @escaping (_ error: FlutterError?) -> Void
  ) {
    #if os(iOS)
      guard let connection = captureVideoOutput.connection(with: .video) else {
        completion(nil)
        return
      }

      if enabled {
        if captureDevice.isVideoStabilizationModeSupported(.standard) {
          connection.preferredVideoStabilizationMode = .standard
          completion(nil)
        } else {
          completion(
            FlutterError(
              code: "videoStabilizationUnsupported",
              message: "Video stabilization is not supported",
              details: nil
            )
          )
        }
      } else {
        connection.preferredVideoStabilizationMode = .off
        completion(nil)
      }
    #else
      if enabled {
        completion(
          FlutterError(
            code: "videoStabilizationUnsupported",
            message: "Video stabilization is not supported on macOS",
            details: nil
          )
        )
      } else {
        completion(nil)
      }
    #endif
  }

  func isVideoStabilizationSupported() -> Bool {
    #if os(iOS)
      return captureDevice.isVideoStabilizationModeSupported(.standard)
    #else
      return false
    #endif
  }

  func getLensAperture() -> Double {
    return Double(captureDevice.lensAperture)
  }

  func getFocalLength() -> Double {
    #if os(iOS)
      guard let device = captureDevice as? AVCaptureDevice else {
        return 0.0
      }
      return Double(device.activeFormat.videoFieldOfView)
    #else
      return 0.0
    #endif
  }

  func setTorchLevel(
    _ level: Double,
    withCompletion completion: @escaping (_ error: FlutterError?) -> Void
  ) {
    guard let device = captureDevice as? AVCaptureDevice else {
      completion(FlutterError(code: "torchLevelFailed", message: "Camera not available", details: nil))
      return
    }

    guard device.hasTorch else {
      completion(FlutterError(code: "torchLevelFailed", message: "Torch is not supported", details: nil))
      return
    }

    do {
      try device.lockForConfiguration()
      defer { device.unlockForConfiguration() }

      let clamped = max(0.0, min(level, 1.0))
      if clamped <= 0.0 {
        device.torchMode = .off
      } else {
        try device.setTorchModeOn(level: Float(clamped))
      }
      completion(nil)
    } catch {
      completion(
        FlutterError(
          code: "torchLevelFailed",
          message: "Failed to set torch level",
          details: String(describing: error)
        )
      )
    }
  }

  func getTorchLevel() -> Double {
    guard let device = captureDevice as? AVCaptureDevice, device.hasTorch else {
      return 0.0
    }
    return device.torchMode == .off ? 0.0 : Double(device.torchLevel)
  }

  func isTorchLevelSupported() -> Bool {
    guard let device = captureDevice as? AVCaptureDevice else {
      return false
    }
    return device.hasTorch && device.isTorchAvailable
  }

  func getMaxTorchLevel() -> Double {
    return 1.0
  }

  func setColorEffect(
    _ effect: PlatformColorEffect,
    withCompletion completion: @escaping (_ error: FlutterError?) -> Void
  ) {
    // AVFoundation does not provide direct per-frame color effects at this layer.
    // Keep API contract by accepting supported values as a no-op.
    switch effect {
    case .none, .mono, .negative, .sepia, .posterize, .aqua:
      completion(nil)
    @unknown default:
      completion(
        FlutterError(
          code: "colorEffectUnsupported",
          message: "Unsupported color effect",
          details: nil
        )
      )
    }
  }

  func getSupportedColorEffects() -> [PlatformColorEffect] {
    return [.none, .mono, .negative, .sepia, .posterize, .aqua]
  }

  func getMinFocusDistance() -> Double {
    return 0.0 // Focus distance ranges from 0.0 (closest) to 1.0 (farthest)
  }

  func getMaxFocusDistance() -> Double {
    return 1.0 // Focus distance ranges from 0.0 (closest) to 1.0 (farthest)
  }

  func getMinExposureTime() -> Int {
    #if os(iOS)
      guard let device = captureDevice as? AVCaptureDevice else {
        return 1000  // Default 1ms in microseconds
      }

      let activeFormat = device.activeFormat
      let minExposure = activeFormat.minExposureDuration
      // Convert CMTime to microseconds
      let microseconds = Int(
        (Double(minExposure.value) / Double(minExposure.timescale)) * 1_000_000)
      return microseconds
    #else
      return 1000
    #endif
  }

  func getMaxExposureTime() -> Int {
    #if os(iOS)
      guard let device = captureDevice as? AVCaptureDevice else {
        return 1000000  // Default 1s in microseconds
      }

      let activeFormat = device.activeFormat
      let maxExposure = activeFormat.maxExposureDuration
      // Convert CMTime to microseconds
      let microseconds = Int(
        (Double(maxExposure.value) / Double(maxExposure.timescale)) * 1_000_000)
      return microseconds
    #else
      return 1000000
    #endif
  }

  func getMinIso() -> Int {
    #if os(iOS)
      guard let device = captureDevice as? AVCaptureDevice else {
        return 100  // Default minimum ISO
      }

      let activeFormat = device.activeFormat
      return Int(activeFormat.minISO)
    #else
      return 100
    #endif
  }

  func getMaxIso() -> Int {
    #if os(iOS)
      guard let device = captureDevice as? AVCaptureDevice else {
        return 3200  // Default maximum ISO
      }

      let activeFormat = device.activeFormat
      return Int(activeFormat.maxISO)
    #else
      return 3200
    #endif
  }

  func pausePreview() {
    isPreviewPaused = true
  }

  func resumePreview() {
    isPreviewPaused = false
  }

  func setDescriptionWhileRecording(
    _ cameraName: String, withCompletion completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    guard isRecording else {
      completion(
        .failure(
          PigeonError(
            code: "setDescriptionWhileRecordingFailed",
            message: "Device was not recording",
            details: nil)))
      return
    }

    do {
      captureDevice = try videoCaptureDeviceFactory(cameraName)
    } catch {
      completion(
        .failure(
          PigeonError(
            code: "VideoError",
            message: "Unable to find requested video device: \(error)",
            details: nil)))
      return
    }

    #if os(iOS)
      let oldConnection = captureVideoOutput.connection(with: .video)
    #endif

    // Stop video capture from the old output.
    captureVideoOutput.setSampleBufferDelegate(nil, queue: nil)

    // Remove the old video capture connections.
    videoCaptureSession.beginConfiguration()
    videoCaptureSession.removeInput(captureVideoInput)
    videoCaptureSession.removeOutput(captureVideoOutput.avOutput)

    let newConnection: AVCaptureConnection

    do {
      (captureVideoInput, captureVideoOutput, newConnection) = try DefaultCamera.createConnection(
        captureDevice: captureDevice,
        videoFormat: videoFormat,
        captureDeviceInputFactory: captureDeviceInputFactory)

      captureVideoOutput.setSampleBufferDelegate(self, queue: captureSessionQueue)
    } catch {
      completion(
        .failure(
          PigeonError(
            code: "VideoError",
            message: "Unable to create video connection",
            details: nil)))
      return
    }

    // Keep the same orientation the old connections had.
    #if os(iOS)
      if let oldConnection = oldConnection, newConnection.isVideoOrientationSupported {
        newConnection.videoOrientation = oldConnection.videoOrientation
      }
    #endif

    // Add the new connections to the session.
    if !videoCaptureSession.canAddInput(captureVideoInput) {
      completion(
        .failure(
          PigeonError(
            code: "VideoError",
            message: "Unable to switch video input",
            details: nil)))
    }

    // Do not use addInputWithNoConnections. The session still has the disconnected
    // capturePhotoOutput, and we need to reconnect it to the captureVideoInput.
    videoCaptureSession.addInput(captureVideoInput)

    if !videoCaptureSession.canAddOutput(captureVideoOutput.avOutput) {
      completion(
        .failure(
          PigeonError(
            code: "VideoError",
            message: "Unable to switch video output",
            details: nil)))
    }
    videoCaptureSession.addOutputWithNoConnections(captureVideoOutput.avOutput)

    if !videoCaptureSession.canAddConnection(newConnection) {
      completion(
        .failure(
          PigeonError(
            code: "VideoError",
            message: "Unable to switch video connection",
            details: nil)))
    }
    videoCaptureSession.addConnection(newConnection)
    videoCaptureSession.commitConfiguration()

    completion(.success(()))
  }

  func startImageStream(
    with messenger: any FlutterBinaryMessenger,
    completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    startImageStream(
      with: messenger,
      imageStreamHandler: DefaultImageStreamHandler(captureSessionQueue: captureSessionQueue),
      completion: completion
    )
  }

  func startImageStream(
    with messenger: FlutterBinaryMessenger,
    imageStreamHandler: ImageStreamHandler,
    completion: @escaping (Result<Void, any Error>) -> Void
  ) {
    if isStreamingImages {
      reportErrorMessage("Images from camera are already streaming!")
      completion(.success(()))
      return
    }

    ensureToRunOnMainQueue { [weak self] in
      guard let self else {
        completion(.success(()))
        return
      }
      ImageDataStreamStreamHandler.register(with: messenger, streamHandler: imageStreamHandler)
      self.imageStreamHandler = imageStreamHandler
      self.captureSessionQueue.async { [weak self] in
        if let self {
          self.isStreamingImages = true
          self.streamingPendingFramesCount = 0
        }
        completion(.success(()))
      }
    }
  }

  func stopImageStream() {
    if isStreamingImages {
      isStreamingImages = false
      imageStreamHandler = nil
    } else {
      reportErrorMessage("Images from camera are not streaming!")
    }
  }

  func captureOutput(
    _ output: AVCaptureOutput,
    didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    guard !isCaptureDeviceDisconnected else { return }
    if output == captureVideoOutput.avOutput {
      if let newBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
        recordFrameArrival()

        pixelBufferSynchronizationQueue.sync {
          latestPixelBuffer = newBuffer
        }

        onFrameAvailable?()
      }
    }

    guard CMSampleBufferDataIsReady(sampleBuffer) else {
      reportErrorMessage("sample buffer is not ready. Skipping sample")
      return
    }

    handleSampleBufferStreaming(sampleBuffer)

    // Video does not wait for the audio session. A microphone that is slow to
    // come up, busy or interrupted used to make the writer skip every video
    // sample until it was running, which froze the start of the recording for
    // as long as that took (measured: 0.7 s). Audio samples are still only
    // written while their own session runs, so the two tracks keep their real
    // capture times and stay in sync.
    if isRecording && !isRecordingPaused && videoCaptureSession.isRunning
      && (output == captureVideoOutput.avOutput || audioCaptureSession.isRunning)
    {
      if videoWriter?.status == .failed, let error = videoWriter?.error {
        reportErrorMessage("\(error)")
        return
      }

      // do not append sample buffer when readyForMoreMediaData is NO to avoid crash
      // https://github.com/flutter/flutter/issues/132073
      if output == captureVideoOutput.avOutput {
        if !(videoWriterInput?.isReadyForMoreMediaData ?? false) {
          return
        }
      } else {
        // ignore audio samples until the first video sample arrives to avoid black frames
        // https://github.com/flutter/flutter/issues/57831
        if isFirstVideoSample || !(audioWriterInput?.isReadyForMoreMediaData ?? false) {
          return
        }
        outputForOffsetAdjusting = output
      }

      let sampleTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

      if isFirstVideoSample {
        videoWriter?.startSession(atSourceTime: sampleTime)
        // fix sample times not being numeric when pause/resume happens before first sample buffer
        // arrives
        // https://github.com/flutter/flutter/issues/132014
        isRecordingDisconnected = false
        isFirstVideoSample = false
      }

      var currentSampleEndTime = sampleTime
      let duration = CMSampleBufferGetDuration(sampleBuffer)
      if CMTIME_IS_NUMERIC(duration) {
        currentSampleEndTime = CMTimeAdd(currentSampleEndTime, duration)
      }

      // Use a single time offset for both video and audio to avoid desync.
      // https://github.com/flutter/flutter/issues/149978
      if isRecordingDisconnected {
        if output == outputForOffsetAdjusting {
          let offset = CMTimeSubtract(currentSampleEndTime, lastSampleEndTime)
          recordingTimeOffset = CMTimeAdd(recordingTimeOffset, offset)
          lastSampleEndTime = currentSampleEndTime
          isRecordingDisconnected = false
        }
        return
      }

      if output == outputForOffsetAdjusting {
        lastSampleEndTime = currentSampleEndTime
      }

      if output == captureVideoOutput.avOutput {
        let nextBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        let nextSampleTime = CMTimeSubtract(sampleTime, recordingTimeOffset)
        if let nextBuffer = nextBuffer, nextSampleTime > lastAppendedVideoSampleTime {
          let _ = videoAdaptor?.append(nextBuffer, withPresentationTime: nextSampleTime)
          lastAppendedVideoSampleTime = nextSampleTime
        }
      } else {
        if recordingTimeOffset.value != 0 {
          if let adjustedSampleBuffer = copySampleBufferWithAdjustedTime(
            sampleBuffer,
            by: recordingTimeOffset)
          {
            newAudioSample(adjustedSampleBuffer)
          }
        } else {
          newAudioSample(sampleBuffer)
        }
      }
    }
  }

  private func handleSampleBufferStreaming(_ sampleBuffer: CMSampleBuffer) {
    guard isStreamingImages,
      let eventSink = imageStreamHandler?.eventSink,
      streamingPendingFramesCount < maxStreamingPendingFramesCount
    else {
      return
    }

    // Non-pixel buffer samples, such as audio samples, are ignored for streaming
    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
      return
    }

    streamingPendingFramesCount += 1

    // Must lock base address before accessing the pixel data
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)

    let imageWidth = CVPixelBufferGetWidth(pixelBuffer)
    let imageHeight = CVPixelBufferGetHeight(pixelBuffer)

    var planes: [PlatformCameraImagePlane] = []

    let isPlanar = CVPixelBufferIsPlanar(pixelBuffer)
    let planeCount = isPlanar ? CVPixelBufferGetPlaneCount(pixelBuffer) : 1

    for i in 0..<planeCount {
      let planeAddress: UnsafeMutableRawPointer?
      let bytesPerRow: Int
      let height: Int
      let width: Int

      if isPlanar {
        planeAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, i)
        bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, i)
        height = CVPixelBufferGetHeightOfPlane(pixelBuffer, i)
        width = CVPixelBufferGetWidthOfPlane(pixelBuffer, i)
      } else {
        planeAddress = CVPixelBufferGetBaseAddress(pixelBuffer)
        bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        height = CVPixelBufferGetHeight(pixelBuffer)
        width = CVPixelBufferGetWidth(pixelBuffer)
      }

      let length = bytesPerRow * height
      let bytes = Data(bytes: planeAddress!, count: length)

      let planeBuffer = PlatformCameraImagePlane(
        bytes: FlutterStandardTypedData(bytes: bytes),
        bytesPerRow: Int64(bytesPerRow),
        width: Int64(width),
        height: Int64(height)
      )
      planes.append(planeBuffer)
    }

    // Lock the base address before accessing pixel data, and unlock it afterwards.
    // Done accessing the `pixelBuffer` at this point.
    CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)

    let imageBuffer = PlatformCameraImageData(
      formatCode: Int64(videoFormat),
      width: Int64(imageWidth),
      height: Int64(imageHeight),
      planes: planes,
      lensAperture: Double(captureDevice.lensAperture),
      sensorExposureTimeNanoseconds: Int64(captureDevice.exposureDuration.seconds * 1_000_000_000),
      sensorSensitivity: Double(captureDevice.iso)
    )

    DispatchQueue.main.async {
      eventSink.success(imageBuffer)
    }
  }

  private func copySampleBufferWithAdjustedTime(_ sample: CMSampleBuffer, by offset: CMTime)
    -> CMSampleBuffer?
  {
    var count: CMItemCount = 0
    CMSampleBufferGetSampleTimingInfoArray(
      sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)

    let timingInfo = UnsafeMutablePointer<CMSampleTimingInfo>.allocate(capacity: Int(count))
    defer { timingInfo.deallocate() }

    CMSampleBufferGetSampleTimingInfoArray(
      sample, entryCount: count, arrayToFill: timingInfo, entriesNeededOut: &count)

    for i in 0..<count {
      timingInfo[Int(i)].decodeTimeStamp = CMTimeSubtract(
        timingInfo[Int(i)].decodeTimeStamp, offset)
      timingInfo[Int(i)].presentationTimeStamp = CMTimeSubtract(
        timingInfo[Int(i)].presentationTimeStamp, offset)
    }

    var adjustedSampleBuffer: CMSampleBuffer?
    CMSampleBufferCreateCopyWithNewTiming(
      allocator: nil,
      sampleBuffer: sample,
      sampleTimingEntryCount: count,
      sampleTimingArray: timingInfo,
      sampleBufferOut: &adjustedSampleBuffer)

    return adjustedSampleBuffer
  }

  private func newAudioSample(_ sampleBuffer: CMSampleBuffer) {
    guard videoWriter?.status == .writing else {
      if videoWriter?.status == .failed, let error = videoWriter?.error {
        reportErrorMessage("\(error)")
      }
      return
    }
    if !(audioWriterInput?.append(sampleBuffer) ?? false) {
      reportErrorMessage("Unable to write to audio input")
    }
  }

  func close() {
    stop()
    for input in videoCaptureSession.inputs {
      videoCaptureSession.removeInput(input)
    }
    for output in videoCaptureSession.outputs {
      videoCaptureSession.removeOutput(output)
    }
    for input in audioCaptureSession.inputs {
      audioCaptureSession.removeInput(input)
    }
    for output in audioCaptureSession.outputs {
      audioCaptureSession.removeOutput(output)
    }
  }

  /// Records delivery timing. A gap much longer than the frame interval is the
  /// blink itself, so it is logged the moment it is measured rather than only
  /// showing up in the per-second average.
  private func recordFrameArrival() {
    let now = CACurrentMediaTime()
    let gap = lastFrameArrival > 0 ? now - lastFrameArrival : 0
    lastFrameArrival = now

    handoffStatsLock.lock()
    handoffStats.framesDelivered += 1
    if gap > handoffStats.longestGap {
      handoffStats.longestGap = gap
    }
    handoffStatsLock.unlock()

    if gap > 0.2 {
      writeDiag("preview frame gap " + String(format: "%.0f", gap * 1000) + " ms")
    }
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    var pixelBuffer: CVPixelBuffer?
    pixelBufferSynchronizationQueue.sync {
      // Deliberately not cleared. The engine asks for a frame more than once for
      // the same composite (prepare, then draw), and an empty answer is drawn as
      // nothing — one blank frame, which is what the flicker looked like. Keeping
      // the last frame means a repeat ask gets the picture the screen already had.
      // The buffer is replaced on the next arrival, so this holds one frame, not a
      // queue.
      pixelBuffer = latestPixelBuffer
    }

    handoffStatsLock.lock()
    handoffStats.framesPulled += 1
    if pixelBuffer == nil {
      handoffStats.emptyPulls += 1
    }
    handoffStatsLock.unlock()

    if let buffer = pixelBuffer {
      return Unmanaged.passRetained(buffer)
    } else {
      return nil
    }
  }

  /// Reports the given error message to the Dart side of the plugin.
  ///
  /// Can be called from any thread.
  private func reportErrorMessage(_ errorMessage: String) {
    ensureToRunOnMainQueue { [weak self] in
      self?.dartAPI?.error(message: errorMessage) { _ in
        // Ignore any errors, as this is just an event broadcast.
      }
    }
  }

  deinit {
    stopHandoffStatsReporting()
    #if os(iOS)
      motionManager.stopAccelerometerUpdates()
    #endif
  }
}
