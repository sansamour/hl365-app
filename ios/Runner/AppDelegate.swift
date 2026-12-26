import AVFoundation
import AVKit
import CoreMedia
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var voiceAudio: VoiceAudio?
  private var floating: FloatingChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    voiceAudio = VoiceAudio(messenger: engineBridge.applicationRegistrar.messenger())
    floating = FloatingChannel(messenger: engineBridge.applicationRegistrar.messenger())
  }
}

/// iPhone side of the "navbridge/audio" channel (Android: MainActivity.kt).
/// Without it every recorded voice clip and chime was silent on iPhone.
///
/// The session is `playback`, so guidance is heard with the ring/silent switch
/// on silent and with the screen locked; music is lowered while it speaks.
/// iOS lets no app change the system volume, so "boost"/"restore" do nothing.
final class VoiceAudio: NSObject, AVAudioPlayerDelegate {
  private let channel: FlutterMethodChannel
  private var player: AVAudioPlayer?
  /// Set while a caller waits for the current clip to end.
  private var waiting: FlutterResult?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "navbridge/audio", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result)
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "pause":
      result(activate())
    case "resume":
      deactivate()
      result(nil)
    case "boost", "restore":
      result(nil)
    case "playAsset":
      let args = call.arguments as? [String: Any] ?? [:]
      guard let asset = args["asset"] as? String else {
        result(FlutterError(code: "ARG", message: "Missing asset argument", details: nil))
        return
      }
      play(
        asset,
        speed: (args["speed"] as? NSNumber)?.floatValue ?? 1.0,
        wait: args["wait"] as? Bool ?? false,
        result)
    case "stopAsset":
      finish(false)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func activate() -> Bool {
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(
        .playback, mode: .voicePrompt,
        options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
      try session.setActive(true)
      return true
    } catch {
      NSLog("VOICE: audio session: \(error)")
      return false
    }
  }

  /// Give the volume back to music. Not while a clip plays, and not when the
  /// microphone took the session over (voice commands).
  private func deactivate() {
    let session = AVAudioSession.sharedInstance()
    guard player == nil, session.category == .playback else { return }
    try? session.setActive(false, options: .notifyOthersOnDeactivation)
    // The floating window needs a session, one that does not lower the music.
    if FloatingChannel.needsSession { FloatingChannel.holdSession(true) }
  }

  private func play(_ asset: String, speed: Float, wait: Bool, _ result: @escaping FlutterResult) {
    // Never two clips over each other.
    finish(false)
    let key = FlutterDartProject.lookupKey(forAsset: asset)
    guard let path = Bundle.main.path(forResource: key, ofType: nil) else {
      result(FlutterError(code: "PLAY_ERR", message: "No such asset: \(asset)", details: nil))
      return
    }
    _ = activate()
    do {
      let p = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
      p.delegate = self
      p.enableRate = true
      p.rate = min(max(speed, 0.5), 2.0)
      player = p
      guard p.play() else {
        player = nil
        result(false)
        return
      }
      if wait { waiting = result } else { result(true) }
    } catch {
      player = nil
      result(FlutterError(code: "PLAY_ERR", message: error.localizedDescription, details: nil))
    }
  }

  /// End the current clip and release whoever waits for it.
  private func finish(_ ok: Bool) {
    player?.delegate = nil
    player?.stop()
    player = nil
    let w = waiting
    waiting = nil
    w?(ok)
  }

  func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
    guard p === player else { return }
    let waited = waiting != nil
    finish(flag)
    // A queued clip is followed by "resume" from Dart; a lone chime is not.
    if !waited { deactivate() }
  }

  func audioPlayerDecodeErrorDidOccur(_ p: AVAudioPlayer, error: Error?) {
    if p === player { finish(false) }
  }
}

/// iPhone side of the "navbridge/pip" channel (Android: MainActivity.kt).
///
/// iOS lets no app draw over another one. The one window that does float is the
/// Picture-in-Picture video window, so guidance is drawn as a "video": one
/// picture per second with speed, posted limit and the next turn.
final class FloatingChannel: NSObject {
  /// True while the floating window (or its automatic start) needs an active
  /// audio session: [VoiceAudio] must not leave the session switched off.
  static private(set) var needsSession = false

  private let channel: FlutterMethodChannel
  private var window: AnyObject?  // FloatingWindow, iOS 15+

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "navbridge/pip", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result)
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    guard #available(iOS 15.0, *), AVPictureInPictureController.isPictureInPictureSupported()
    else {
      switch call.method {
      case "isSupported", "isInPip", "enter": result(false)
      default: result(nil)
      }
      return
    }
    let w = floatingWindow()
    switch call.method {
    case "isSupported":
      result(true)
    case "isInPip":
      result(w.isActive)
    case "enter":
      w.setShape(args["aspect"] as? String)
      w.start(result)
    case "setAutoEnter":
      w.setAuto(args["active"] as? Bool ?? false)
      result(nil)
    case "update":
      w.update(args)
      result(nil)
    case "setAspect":
      w.setShape(args["aspect"] as? String)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  @available(iOS 15.0, *)
  private func floatingWindow() -> FloatingWindow {
    if let w = window as? FloatingWindow { return w }
    let w = FloatingWindow { [weak self] active in
      self?.channel.invokeMethod("onFloatingChanged", arguments: ["active": active])
    }
    window = w
    return w
  }

  /// Picture-in-Picture starts only with an active `playback` session. Mixed
  /// with others, so music keeps playing at its own volume.
  static func holdSession(_ on: Bool) {
    needsSession = on
    guard on else { return }
    let session = AVAudioSession.sharedInstance()
    guard session.category != .playAndRecord, session.category != .record else { return }
    do {
      try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try session.setActive(true)
    } catch {
      NSLog("FLOAT: audio session: \(error)")
    }
  }
}

@available(iOS 15.0, *)
final class FloatingWindow: NSObject, AVPictureInPictureControllerDelegate,
  AVPictureInPictureSampleBufferPlaybackDelegate
{
  /// Upright (360 x 640) or lying (640 x 360): the window takes the shape of
  /// the picture, also while it is open.
  private var upright = false
  private var size: CGSize {
    upright ? CGSize(width: 360, height: 640) : CGSize(width: 640, height: 360)
  }

  private let video = AVSampleBufferDisplayLayer()
  private let host = UIView(frame: CGRect(x: 0, y: 0, width: 240, height: 135))
  private let onChange: (Bool) -> Void
  private var pip: AVPictureInPictureController?
  private var timer: Timer?
  private var pending: FlutterResult?
  /// A trip is running: leaving the app opens the window by itself.
  private var auto = false

  // What is drawn; every value comes from Dart (`floatingWindowData`).
  private var kmh: Int?
  private var limit: Int?
  private var maneuver: Int?
  private var distance = ""
  private var street = ""
  private var remaining = ""
  private var arrival = ""
  private var camera: String?
  private var updatedAt = Date.distantPast

  var isActive: Bool { pip?.isPictureInPictureActive ?? false }

  init(onChange: @escaping (Bool) -> Void) {
    self.onChange = onChange
    super.init()
    video.frame = host.bounds
    video.videoGravity = .resizeAspect
    host.layer.addSublayer(video)
    host.isUserInteractionEnabled = false
    // Back in the app the window has done its job.
    NotificationCenter.default.addObserver(
      self, selector: #selector(appReturned),
      name: UIApplication.willEnterForegroundNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(appLeaving),
      name: UIApplication.willResignActiveNotification, object: nil)
  }

  deinit { NotificationCenter.default.removeObserver(self) }

  @objc private func appReturned() {
    if isActive { pip?.stopPictureInPicture() }
  }

  /// The spoken guidance may have switched the session off; without one iOS does
  /// not open the window.
  @objc private func appLeaving() {
    if auto && !isActive { FloatingChannel.holdSession(true) }
  }

  func setAuto(_ on: Bool) {
    auto = on
    if on {
      _ = prepare()
    } else {
      if isActive { pip?.stopPictureInPicture() } else { rest() }
    }
    pip?.canStartPictureInPictureAutomaticallyFromInline = on
  }

  func setShape(_ aspect: String?) {
    let u = aspect == "portrait"
    guard u != upright else { return }
    upright = u
    let c = host.center
    host.bounds = CGRect(x: 0, y: 0, width: u ? 135 : 240, height: u ? 240 : 135)
    host.center = c
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    video.frame = host.bounds
    CATransaction.commit()
    if timer != nil { render() }
  }

  func start(_ result: @escaping FlutterResult) {
    guard prepare() else {
      result(false)
      return
    }
    if isActive {
      result(true)
      return
    }
    settle(false)
    pending = result
    tryStart(attemptsLeft: 15)
  }

  func update(_ a: [String: Any]) {
    kmh = (a["kmh"] as? NSNumber)?.intValue
    limit = (a["limit"] as? NSNumber)?.intValue
    maneuver = (a["maneuver"] as? NSNumber)?.intValue
    distance = a["distance"] as? String ?? ""
    street = a["street"] as? String ?? ""
    remaining = a["remaining"] as? String ?? ""
    arrival = a["arrival"] as? String ?? ""
    camera = a["camera"] as? String
    updatedAt = Date()
    if timer != nil { render() }
  }

  /// The picture has to be on screen (it sits behind the map) and playing
  /// before iOS allows the window. "Possible" takes a moment to turn true.
  private func prepare() -> Bool {
    if host.window == nil {
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      let windows = scenes.flatMap { $0.windows }
      guard let w = windows.first(where: { $0.isKeyWindow }) ?? windows.first else { return false }
      host.center = CGPoint(x: w.bounds.midX, y: w.bounds.midY)
      w.insertSubview(host, at: 0)
    }
    FloatingChannel.holdSession(true)
    render()
    if timer == nil {
      let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.render() }
      RunLoop.main.add(t, forMode: .common)
      timer = t
    }
    if pip == nil {
      let source = AVPictureInPictureController.ContentSource(
        sampleBufferDisplayLayer: video, playbackDelegate: self)
      let c = AVPictureInPictureController(contentSource: source)
      c.delegate = self
      c.requiresLinearPlayback = true
      pip = c
    }
    return true
  }

  private func tryStart(attemptsLeft: Int) {
    guard pending != nil, let c = pip else { return }
    if c.isPictureInPicturePossible {
      c.startPictureInPicture()
    } else if attemptsLeft == 0 {
      NSLog("FLOAT: picture in picture not possible")
      settle(false)
      if !auto { rest() }
    } else {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
        self?.tryStart(attemptsLeft: attemptsLeft - 1)
      }
    }
  }

  private func settle(_ ok: Bool) {
    let p = pending
    pending = nil
    p?(ok)
  }

  /// Nothing floats and no trip runs: stop drawing.
  private func rest() {
    timer?.invalidate()
    timer = nil
    FloatingChannel.holdSession(false)
  }

  // MARK: window events

  func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
    settle(true)
    onChange(true)
  }

  func pictureInPictureController(
    _ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error
  ) {
    NSLog("FLOAT: start failed: \(error)")
    settle(false)
    if !auto { rest() }
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
    onChange(false)
    if !auto { rest() }
  }

  func pictureInPictureController(
    _ c: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler:
      @escaping (Bool) -> Void
  ) {
    completionHandler(true)
  }

  // MARK: "playback" (a live picture that never pauses)

  func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {}

  func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController)
    -> CMTimeRange
  {
    CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
  }

  func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool {
    false
  }

  func pictureInPictureController(
    _ c: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {}

  func pictureInPictureController(
    _ c: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    completionHandler()
  }

  // MARK: drawing

  private func render() {
    let w = Int(size.width)
    let h = Int(size.height)
    let attrs: [String: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
      kCVPixelBufferCGImageCompatibilityKey as String: true,
      kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
    ]
    var made: CVPixelBuffer?
    CVPixelBufferCreate(
      kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &made)
    guard let pixels = made else { return }

    CVPixelBufferLockBaseAddress(pixels, [])
    if let ctx = CGContext(
      data: CVPixelBufferGetBaseAddress(pixels), width: w, height: h, bitsPerComponent: 8,
      bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        | CGBitmapInfo.byteOrder32Little.rawValue)
    {
      ctx.translateBy(x: 0, y: CGFloat(h))
      ctx.scaleBy(x: 1, y: -1)
      UIGraphicsPushContext(ctx)
      draw()
      UIGraphicsPopContext()
    }
    CVPixelBufferUnlockBaseAddress(pixels, [])

    var format: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescriptionOut: &format)
    guard let desc = format else { return }
    var timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: 1),
      presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
      decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(
      allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescription: desc,
      sampleTiming: &timing, sampleBufferOut: &sample)
    guard let frame = sample else { return }
    if let list = CMSampleBufferGetSampleAttachmentsArray(frame, createIfNecessary: true),
      CFArrayGetCount(list) > 0
    {
      let first = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(
        first,
        Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    if video.status == .failed || video.requiresFlushToResumeDecoding { video.flush() }
    video.enqueue(frame)
  }

  private static func rgb(_ hex: Int) -> UIColor {
    UIColor(
      red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
      blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
  }

  private func draw() {
    Self.rgb(0x202124).setFill()
    UIRectFill(CGRect(origin: .zero, size: size))
    if upright {
      drawUpright()
    } else if let m = maneuver {
      Self.rgb(0x0B6E4F).setFill()
      UIRectFill(CGRect(x: 0, y: 0, width: 640, height: 200))
      symbol(Self.arrow(m), CGRect(x: 24, y: 34, width: 132, height: 132), .white)
      text(distance, CGRect(x: 182, y: 14, width: 446, height: 90), 74, .bold, .white, .left)
      text(street, CGRect(x: 182, y: 106, width: 446, height: 86), 34, .semibold, .white, .left)
      speedBox(CGRect(x: 16, y: 212, width: 190, height: 136), number: 84, unit: 26)
      limitSign(CGRect(x: 224, y: 215, width: 130, height: 130), number: 58)
      if let cam = camera {
        cameraLine(cam, CGRect(x: 374, y: 212, width: 254, height: 46))
      }
      text(remaining, CGRect(x: 374, y: 260, width: 254, height: 44), 36, .bold, .white, .left)
      text(
        arrival, CGRect(x: 374, y: 306, width: 254, height: 40), 30, .medium, Self.rgb(0xBDC1C6),
        .left)
    } else {
      speedBox(CGRect(x: 24, y: 40, width: 300, height: 280), number: 160, unit: 44)
      limitSign(CGRect(x: 372, y: 40, width: 200, height: 200), number: 90)
      if let cam = camera {
        cameraLine(cam, CGRect(x: 372, y: 262, width: 250, height: 58))
      }
    }
  }

  private func drawUpright() {
    if let m = maneuver {
      Self.rgb(0x0B6E4F).setFill()
      UIRectFill(CGRect(x: 0, y: 0, width: 360, height: 292))
      symbol(Self.arrow(m), CGRect(x: 115, y: 18, width: 130, height: 112), .white)
      text(distance, CGRect(x: 10, y: 134, width: 340, height: 78), 64, .bold, .white, .center)
      text(street, CGRect(x: 10, y: 212, width: 340, height: 76), 30, .semibold, .white, .center)
      speedBox(CGRect(x: 14, y: 308, width: 186, height: 142), number: 86, unit: 28)
      limitSign(CGRect(x: 214, y: 313, width: 132, height: 132), number: 58)
      if let cam = camera {
        cameraLine(cam, CGRect(x: 84, y: 464, width: 262, height: 50))
      }
      text(remaining, CGRect(x: 10, y: 520, width: 340, height: 54), 44, .bold, .white, .center)
      text(
        arrival, CGRect(x: 10, y: 578, width: 340, height: 46), 36, .medium, Self.rgb(0xBDC1C6),
        .center)
    } else {
      speedBox(CGRect(x: 24, y: 28, width: 312, height: 270), number: 160, unit: 44)
      limitSign(CGRect(x: 80, y: 322, width: 200, height: 200), number: 90)
      if let cam = camera {
        cameraLine(cam, CGRect(x: 74, y: 554, width: 270, height: 58))
      }
    }
  }

  /// Red above the limit; "--" when no fresh speed arrived for 20 s.
  private func speedBox(_ r: CGRect, number: CGFloat, unit: CGFloat) {
    let fresh = Date().timeIntervalSince(updatedAt) < 20
    let v = fresh ? kmh : nil
    let over = (v ?? 0) > (limit ?? Int.max)
    Self.rgb(over ? 0xD93025 : 0x3C4043).setFill()
    UIBezierPath(roundedRect: r, cornerRadius: 24).fill()
    let unitH = unit * 1.35
    let top = CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height - unitH)
    text(v.map { "\($0)" } ?? "--", top, number, .bold, .white, .center)
    text(
      "km/h", CGRect(x: r.minX, y: r.maxY - unitH - 4, width: r.width, height: unitH), unit,
      .medium, .white, .center)
  }

  private func limitSign(_ r: CGRect, number: CGFloat) {
    guard let l = limit, l > 0, Date().timeIntervalSince(updatedAt) < 20 else { return }
    UIColor.white.setFill()
    UIBezierPath(ovalIn: r).fill()
    let ring = r.width * 0.11
    let p = UIBezierPath(ovalIn: r.insetBy(dx: ring / 2, dy: ring / 2))
    p.lineWidth = ring
    Self.rgb(0xD93025).setStroke()
    p.stroke()
    text("\(l)", r, l > 99 ? number * 0.8 : number, .bold, Self.rgb(0x202124), .center)
  }

  private func cameraLine(_ s: String, _ r: CGRect) {
    let side = r.height * 0.85
    symbol(
      "camera.fill", CGRect(x: r.minX, y: r.midY - side / 2, width: side, height: side),
      Self.rgb(0xFF6B5E))
    text(
      s, CGRect(x: r.minX + side + 12, y: r.minY, width: r.width - side - 12, height: r.height),
      r.height * 0.78, .bold, Self.rgb(0xFF6B5E), .left)
  }

  /// Text centred in height; the last line that fits ends in "…".
  private func text(
    _ s: String, _ r: CGRect, _ size: CGFloat, _ weight: UIFont.Weight, _ color: UIColor,
    _ align: NSTextAlignment
  ) {
    guard !s.isEmpty else { return }
    let style = NSMutableParagraphStyle()
    style.alignment = align
    style.lineBreakMode = .byWordWrapping
    let t = NSAttributedString(
      string: s,
      attributes: [
        .font: UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color,
        .paragraphStyle: style,
      ])
    let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
    let need = t.boundingRect(with: r.size, options: options, context: nil).height
    let y = r.minY + max(0, (r.height - need) / 2)
    t.draw(
      with: CGRect(x: r.minX, y: y, width: r.width, height: min(need.rounded(.up), r.height)),
      options: options, context: nil)
  }

  private func symbol(_ name: String, _ r: CGRect, _ color: UIColor) {
    let conf = UIImage.SymbolConfiguration(pointSize: r.height, weight: .bold)
    guard
      let img = UIImage(systemName: name, withConfiguration: conf)
        ?? UIImage(systemName: "arrow.up", withConfiguration: conf)
    else { return }
    let k = min(r.width / img.size.width, r.height / img.size.height)
    let w = img.size.width * k
    let h = img.size.height * k
    img.withTintColor(color, renderingMode: .alwaysOriginal)
      .draw(in: CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h))
  }

  /// `mapManeuver…` ids of lib/core/map_protocol.dart.
  private static func arrow(_ id: Int) -> String {
    switch id {
    case 1: return "arrow.turn.up.left"
    case 2: return "arrow.turn.up.right"
    case 3: return "arrow.up.left"
    case 4: return "arrow.up.right"
    case 5: return "arrow.uturn.down"
    case 6: return "arrow.counterclockwise"
    case 7: return "flag.fill"
    default: return "arrow.up"
    }
  }
}
