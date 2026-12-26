import AVFoundation
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var voiceAudio: VoiceAudio?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    voiceAudio = VoiceAudio(messenger: engineBridge.applicationRegistrar.messenger())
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
