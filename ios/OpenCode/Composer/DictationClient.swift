import AVFoundation
import ComposableArchitecture
import os
import Speech
import Synchronization
import UIKit

/// On-device dictation via `SFSpeechRecognizer`: fully offline, streams live
/// partial results, and finalizes the last words on stop.
nonisolated struct DictationClient: Sendable {
  /// Downloads the on-device speech model if needed so the first mic tap
  /// doesn't stall behind a silent multi-minute install. Safe to call
  /// repeatedly; a no-op once installed.
  var prepare: @Sendable () async -> Void
  /// A new press: starts its microphone capture at once, from the touch
  /// itself, without waiting for an effect to run (effects start on the main
  /// actor, behind whatever the press redraws). Returns the press's token,
  /// which `start`, `stop` and `cancel` name, so a late call for one press
  /// never reaches another.
  var begin: @Sendable () -> Int = { 0 }
  /// Adopts `press`'s recording and streams the transcript so far: finalized
  /// text plus the current volatile tail. Each element replaces the previous.
  /// Cancelling the stream's reader stops capture, like `stop`.
  var start: @Sendable (_ press: Int) async throws -> AsyncThrowingStream<String, Error>
  /// Stops `press`'s capture and finalizes: any pending final transcript is
  /// delivered on the stream, which then finishes. Before capture began,
  /// it never begins.
  var stop: @Sendable (_ press: Int) async -> Void
  /// Discards `press`: stops capture at once (or keeps it from starting),
  /// drops audio not yet transcribed, and releases the audio session without
  /// waiting for the model. For a cancel.
  var cancel: @Sendable (_ press: Int) async -> Void = { _ in }
  /// How `press` ends, said before its `stop` (or when Send or the Live
  /// Activity's Stop changes it while finalizing): it decides how long the
  /// audio session stays ready afterwards. A `cancel` needs none.
  var ends: @Sendable (_ press: Int, _ end: DictationEnd) -> Void = { _, _ in }
  /// The composer moved on: a held audio session ends now if `reason`
  /// applies to it (`DictationHoldRelease`), and a recording still running
  /// or finalizing isn't held after it. Returns once that's done.
  var releaseHold: @Sendable (_ reason: DictationHoldRelease) async -> Void = { _ in }
  /// Whether dictation is recording, finalizing, or holding the audio
  /// session: a call then starts only once `releaseHold(.call)` returns.
  var holdsAudio: @Sendable () -> Bool = { false }
}

nonisolated extension DictationClient: DependencyKey {
  static let liveValue: Self = {
#if DEBUG
    // Native lab: a scripted transcript with the live client's shape (each
    // element replaces the previous), so composer overflow is reproducible
    // without a microphone.
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_DICTATION"] == "1" {
      // The final transcript ends in a line of heavy block glyphs, delivered
      // when the script runs out or, as the live engine's finalize does, on
      // stop, so tests can find the newest line after either.
      struct Run {
        var continuation: AsyncThrowingStream<String, Error>.Continuation
        var transcript = ""
      }
      let current = LockIsolated<Run?>(nil)
      // `OPENCODE_LAB_DICTATION_TEXT` speaks these words instead, a word at
      // a time, and waits for Stop or Send; its final transcript is the text.
      let script = ProcessInfo.processInfo.environment["OPENCODE_LAB_DICTATION_TEXT"]
      let discard: @Sendable () -> Void = {
        DictationLevels.shared.set(0)
        current.withValue {
          $0?.continuation.finish()
          $0 = nil
        }
      }
      let finalize: @Sendable () -> Void = {
        DictationLevels.shared.set(0)
        current.withValue {
          guard let run = $0 else { return }
          run.continuation.yield(script ?? (run.transcript + "\n████████████"))
          run.continuation.finish()
          $0 = nil
        }
      }
      return Self(
        prepare: {},
        // The scripted mic is live from the touch, as the live client's is.
        begin: {
          DictationLatency.mark("client_start")
          DictationLatency.mark("mic_live")
          return 0
        },
        start: { _ in
          DictationLatency.mark("client_start")
          DictationLatency.mark("mic_live")
          return AsyncThrowingStream { continuation in
            current.withValue { $0 = Run(continuation: continuation) }
            let task = Task {
              if let script {
                let words = script.split(separator: " ")
                for index in words.indices {
                  try? await Task.sleep(for: .milliseconds(index == 0 ? 450 : 130))
                  guard !Task.isCancelled else { return }
                  DictationLevels.shared.set(.random(in: 0.3...0.9))
                  current.withValue {
                    guard var run = $0 else { return }
                    run.transcript = words[...index].joined(separator: " ")
                    run.continuation.yield(run.transcript)
                    $0 = run
                  }
                }
                DictationLevels.shared.set(0)
                return
              }
              let count = ProcessInfo.processInfo.environment["OPENCODE_LAB_DICTATION_SENTENCES"].flatMap(Int.init) ?? 14
              for index in 1...max(1, count) {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                DictationLevels.shared.set(.random(in: 0.25...0.9))
                current.withValue {
                  guard var run = $0 else { return }
                  run.transcript += (index == 1 ? "" : " ") + "Dictated sentence number \(index) keeps the composer growing."
                  run.continuation.yield(run.transcript)
                  $0 = run
                }
              }
              try? await Task.sleep(for: .milliseconds(250))
              guard !Task.isCancelled else { return }
              finalize()
            }
            continuation.onTermination = { _ in task.cancel() }
          }
        },
        stop: { _ in finalize() },
        cancel: { _ in discard() }
      )
    }
#endif
    @Dependency(\.dictationAudio) var audio
    let live = LiveDictation(engine: .live(audio: audio))
    return Self(
      prepare: { await live.prepare() },
      begin: { live.begin() },
      start: { try await live.start($0) },
      stop: { await live.stop($0) },
      cancel: { await live.cancel($0) },
      ends: { live.ends($0, $1) },
      releaseHold: { await audio.endHoldAndWait($0) },
      holdsAudio: { audio.isInUse }
    )
  }()

  static let testValue = Self(
    prepare: {},
    start: { _ in .finished() },
    stop: { _ in }
  )
}

nonisolated extension DependencyValues {
  var dictation: DictationClient {
    get { self[DictationClient.self] }
    set { self[DictationClient.self] = newValue }
  }
}

/// The microphone's live level while dictating, for the recording button's
/// halo. Kept outside TCA, like `VoiceAudioLevels`, so per-buffer updates
/// never become store actions.
nonisolated final class DictationLevels: Sendable {
  static let shared = DictationLevels()
  private let value = Mutex<Float>(0)

  /// 0 (silence) to 1 (loud speech).
  var level: Float { value.withLock { $0 } }

  func update(_ buffer: AVAudioPCMBuffer) {
    guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
    let frames = Int(buffer.frameLength)
    var sumSquares: Float = 0
    for index in 0..<frames { sumSquares += channel[index] * channel[index] }
    // The same −48…−12 dB speech window as the voice call's meter.
    let db = 20 * log10(sqrt(sumSquares / Float(frames)) + 1e-6)
    set((db + 48) / 36)
  }

  func set(_ level: Float) {
    value.withLock { $0 = max(0, min(1, level)) }
  }
}

/// How long a press takes to become a hot mic and then words: milliseconds
/// from the touch landing on the mic to each step, recorded once per press
/// in the diagnostics timeline (Developer Mode traces, lab marks) as
/// `dictation_<step>_ms` and as signpost events for Instruments.
nonisolated enum DictationLatency {
  private struct Press {
    var touchDown: ContinuousClock.Instant
    var marks: [String: Int] = [:]
  }

  private static let press = Mutex<Press?>(nil)
  private static let signposter = OSSignposter(subsystem: "ai.opencode.mobilecode", category: "Dictation")
  /// The steps also written to `AppLog`: the session up, and the mic live.
  private static let logged: Set<String> = ["session_active", "mic_live"]

  /// The finger landed on the mic: a new press's clock starts.
  static func touchDown(at instant: ContinuousClock.Instant = .now) {
    press.withLock { $0 = Press(touchDown: instant) }
    signposter.emitEvent("touch_down")
  }

  /// The finger landed at `uptime`, a `UITouch` timestamp: the press is
  /// counted from the touch itself, including any wait before the app saw it.
  static func touchDown(uptime: TimeInterval) {
    let age = ProcessInfo.processInfo.systemUptime - uptime
    touchDown(at: .now - .seconds(0...5 ~= age ? age : 0))
  }

  /// `step` happened now. Only its first time in a press counts; with no
  /// press (VoiceOver's action, a test) the clock starts here.
  static func mark(_ step: StaticString) {
    let name = "\(step)"
    let elapsed: Int? = press.withLock { press in
      if press == nil { press = Press(touchDown: .now) }
      guard press?.marks[name] == nil, let start = press?.touchDown else { return nil }
      let duration = ContinuousClock.now - start
      let milliseconds = Int(duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000)
      press?.marks[name] = milliseconds
      return milliseconds
    }
    guard let elapsed else { return }
    signposter.emitEvent(step)
    // In problem reports: a slow session or mic start outlives the press.
    if logged.contains(name) { AppLog.voice.notice("Dictation \(name) \(elapsed) ms after the touch") }
    // Also the diagnostics timeline (Developer Mode traces).
    LabMarks.mark("dictation_\(name)_ms=\(elapsed)")
  }

  /// The current press's steps, for tests.
  static var marks: [String: Int] { press.withLock { $0?.marks ?? [:] } }
}

nonisolated enum DictationError: Error, LocalizedError {
  case microphoneDenied
  case localeUnsupported
  case onDeviceUnavailable
  case audioFormatUnavailable

  var errorDescription: String? {
    switch self {
    case .microphoneDenied: "Microphone or speech recognition access is off for OpenCode. Enable it in Settings."
    case .localeUnsupported: "Dictation isn’t available for your language yet."
    case .onDeviceUnavailable: "Dictation on this device doesn’t support offline recognition for your language."
    case .audioFormatUnavailable: "Dictation couldn’t start an audio session."
    }
  }
}

/// What `LiveDictation` drives: the shared audio session, the microphone and
/// the speech model. Behind a seam so the ordering of presses, stops and
/// cancels is testable without either.
nonisolated struct DictationEngine: Sendable {
  /// Already granted: the press starts without the async permission hop.
  var isPermissionGranted: @Sendable () -> Bool = { false }
  var requestPermission: @Sendable () async -> Bool
  /// Takes the shared audio session for a recording; returns the owner token
  /// it holds until a call or another press claims the session.
  var claimSession: @Sendable () -> Int
  /// Who owns the session now.
  var sessionOwner: @Sendable () -> Int
  /// Activates the session and starts the mic, feeding `input`. `onEvent`
  /// hears what ends a recording from outside.
  var startCapture: @Sendable (_ input: DictationInput, _ onEvent: @escaping @Sendable (DictationCaptureEvent) -> Void) throws -> DictationCapture
  /// Lets go of the session after a recording that ended as `end`, given
  /// the owner token its press claimed: once a call or a newer press has
  /// claimed the session since, only dictation's own preferences go.
  var releaseSession: @Sendable (_ end: DictationEnd, _ owner: Int) -> Void
  /// A transcriber with its model installed and loaded.
  var loadModel: @Sendable () async throws -> DictationModel
}

nonisolated enum DictationCaptureEvent: Sendable {
  /// A phone call, Siri, a voice call taking the session, or a route change
  /// stalled or changed the mic.
  case interrupted
}

nonisolated struct DictationCapture: @unchecked Sendable {
  /// The microphone's format.
  var format: AVAudioFormat
  /// Stops the mic. Safe to call more than once.
  var stop: @Sendable () -> Void
}

nonisolated struct DictationResult: Equatable, Sendable {
  var text: String
  var isFinal: Bool
}

/// One loaded speech model, used for one recording.
nonisolated struct DictationModel: Sendable {
  /// Starts transcribing `input`, heard in `format`.
  var start: @Sendable (_ input: DictationInput, _ format: AVAudioFormat) async throws -> AsyncThrowingStream<DictationResult, Error>
  /// Transcribes to the end of the input, then ends the results.
  var finish: @Sendable () async -> Void
  /// Ends at once, transcribing nothing more.
  var cancel: @Sendable () async -> Void
}

nonisolated extension DictationEngine {
  static func live(audio: DictationAudio) -> Self {
    Self(
      isPermissionGranted: {
        AVAudioApplication.shared.recordPermission == .granted
          && SFSpeechRecognizer.authorizationStatus() == .authorized
      },
      requestPermission: {
        guard await AVAudioApplication.requestRecordPermission() else { return false }
        return await SpeechAuthorization.request()
      },
      claimSession: {
        DictationAudioSession.claim()
        // A held session is taken as it is.
        audio.cancelHold()
        return AudioSessionGeneration.value
      },
      sessionOwner: { AudioSessionGeneration.value },
      startCapture: { input, onEvent in try LiveCapture.start(audio: audio, input: input, onEvent: onEvent) },
      releaseSession: { audio.release($0, owner: $1) },
      loadModel: { try await SpeechModel.load() }
    )
  }
}

/// Speech recognition permission, separate from the microphone's.
nonisolated private enum SpeechAuthorization {
  static func request() async -> Bool {
    await withCheckedContinuation { continuation in
      SFSpeechRecognizer.requestAuthorization { status in
        continuation.resume(returning: status == .authorized)
      }
    }
  }
}

/// One recording's `SFSpeechRecognizer` and its audio request. The recognizer
/// streams cumulative transcripts; `LiveDictation` expects each element to
/// carry the whole transcript so far, which is exactly what it gets.
nonisolated final class SpeechModel: @unchecked Sendable {
  private struct State: @unchecked Sendable {
    var request: SFSpeechAudioBufferRecognitionRequest?
    var task: SFSpeechRecognitionTask?
  }

  private let recognizer: SFSpeechRecognizer
  /// Read from the audio thread while `start` and `finish` run on the
  /// dictation actor, so the pair lives behind one lock.
  private let state = Mutex(State())

  private init(recognizer: SFSpeechRecognizer) {
    self.recognizer = recognizer
  }

  static func load() async throws -> DictationModel {
    guard let locale = bestLocale(),
          let recognizer = SFSpeechRecognizer(locale: locale) else {
      throw DictationError.localeUnsupported
    }
    // The app promises dictation audio never leaves the phone; without an
    // on-device model the request would go to Apple's servers instead.
    guard recognizer.supportsOnDeviceRecognition else {
      throw DictationError.onDeviceUnavailable
    }
    let model = SpeechModel(recognizer: recognizer)
    return DictationModel(
      start: { input, _ in try await model.start(input) },
      finish: { model.finish() },
      cancel: { model.cancel() }
    )
  }

  private func start(_ input: DictationInput) async throws -> AsyncThrowingStream<DictationResult, Error> {
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.taskHint = .dictation
    request.addsPunctuation = true
    request.requiresOnDeviceRecognition = true
    state.withLock { $0.request = request }
    return AsyncThrowingStream { continuation in
      guard let request = self.state.withLock({ $0.request }) else {
        continuation.finish()
        return
      }
      let task = self.recognizer.recognitionTask(with: request) { result, error in
        if let result {
          let text = result.bestTranscription.formattedString
          continuation.yield(DictationResult(text: text, isFinal: result.isFinal))
          if result.isFinal { continuation.finish() }
        } else if let error {
          continuation.finish(throwing: error)
        } else {
          continuation.finish()
        }
      }
      self.state.withLock { $0.task = task }
      input.connect { buffer in self.state.withLock { $0.request }?.append(buffer) }
      continuation.onTermination = { [self] _ in
        state.withLock { state in
          state.task?.cancel()
          state.request?.endAudio()
        }
      }
    }
  }

  private func finish() {
    state.withLock { $0.request }?.endAudio()
  }

  private func cancel() {
    let (task, request) = state.withLock { ($0.task, $0.request) }
    task?.cancel()
    request?.endAudio()
  }

  /// The first locale the recognizer can run entirely on device, so the
  /// privacy promise holds; `supportedLocales` alone includes server-only
  /// languages. Stays inside the device's own language: transcribing Mandarin
  /// with an English model yields gibberish, so having no on-device model at
  /// all is a hard failure rather than a silent switch.
  private static func bestLocale() -> Locale? {
    let supported = SFSpeechRecognizer.supportedLocales()
    let current = Locale.current
    let language = current.language.languageCode
    // Same-language variants only — `en-GB` may lack a model where `en-US`
    // has one — and each identifier once: every probe is an XPC round trip.
    var seen = Set<String>()
    let candidates = ([current] + supported.filter { $0.language.languageCode == language })
      .filter { seen.insert($0.identifier).inserted }
    return candidates.first {
      SFSpeechRecognizer(locale: $0)?.supportsOnDeviceRecognition == true
    }
  }
}

/// Microphone audio on its way to the speech recognizer. The mic starts
/// before the recognizer is ready, so buffers wait here (copied, bounded)
/// until `connect`; from then on each copy is handed straight on. Used from
/// the audio render thread and the dictation actor.
nonisolated final class DictationInput: Sendable {
  private struct State: @unchecked Sendable {
    var pending: [AVAudioPCMBuffer] = []
    var pendingFrames: AVAudioFramePosition = 0
    var handler: (@Sendable (AVAudioPCMBuffer) -> Void)?
    var ended = false
    var discarded = false
  }

  /// About two minutes at 48 kHz bounds what waits for a model that never loads.
  private static let maxPendingFrames: AVAudioFramePosition = 48_000 * 120
  private let state = Mutex(State())

  func append(_ buffer: AVAudioPCMBuffer) {
    guard let copy = buffer.copied() else { return }
    let handler: (@Sendable (AVAudioPCMBuffer) -> Void)? = state.withLock { state in
      guard !state.ended else { return nil }
      if let handler = state.handler { return handler }
      if state.pendingFrames < Self.maxPendingFrames {
        state.pending.append(copy)
        state.pendingFrames += AVAudioFramePosition(copy.frameLength)
      }
      return nil
    }
    handler?(copy)
  }

  /// Hands over the audio heard so far, then everything that follows.
  func connect(_ handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
    state.withLock { state in
      guard !state.discarded else { return }
      for buffer in state.pending { handler(buffer) }
      state.pending = []
      state.pendingFrames = 0
      state.handler = handler
    }
  }

  /// The mic stopped: nothing more is accepted.
  func end() {
    state.withLock { $0.ended = true }
  }

  /// Cancelled: nothing heard so far, or from now on, reaches the recognizer.
  func discard() {
    state.withLock { state in
      state.pending = []
      state.pendingFrames = 0
      state.discarded = true
      state.ended = true
      state.handler = nil
    }
  }

  var isDiscarded: Bool { state.withLock { $0.discarded } }
}

nonisolated private extension AVAudioPCMBuffer {
  /// The tap's buffers are only valid during the callback; keep a copy.
  func copied() -> AVAudioPCMBuffer? {
    guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else { return nil }
    copy.frameLength = frameLength
    let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
    let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
    for (from, to) in zip(source, destination) {
      guard let fromData = from.mData, let toData = to.mData else { return nil }
      memcpy(toData, fromData, Int(min(from.mDataByteSize, to.mDataByteSize)))
    }
    return copy
  }
}

/// Converts microphone buffers to a fixed PCM transport format on the audio
/// render thread (used by the voice call's capture). `@unchecked Sendable`:
/// only the tap ever touches it.
nonisolated final class BufferConverter: @unchecked Sendable {
  private let converter: AVAudioConverter?
  private let source: AVAudioFormat
  private let target: AVAudioFormat
  private let hasValidFormats: Bool

  init(from source: AVAudioFormat, to target: AVAudioFormat) {
    // The transport wants mono 16-bit signed integer PCM; normalizing here
    // keeps any non-Int16 or multi-channel target from trapping downstream.
    let validTargetRate = target.sampleRate > 0 && target.sampleRate.isFinite
    let target = target.commonFormat == .pcmFormatInt16 && target.channelCount == 1 && validTargetRate
      ? target
      : AVAudioFormat(
          commonFormat: .pcmFormatInt16,
          sampleRate: validTargetRate ? target.sampleRate : 16_000,
          channels: 1,
          interleaved: true
        ) ?? target
    self.source = source
    self.target = target
    hasValidFormats = source.channelCount > 0
      && source.sampleRate > 0
      && source.sampleRate.isFinite
      && target.commonFormat == .pcmFormatInt16
      && target.channelCount == 1
      && target.sampleRate > 0
      && target.sampleRate.isFinite
    converter = hasValidFormats && source != target ? AVAudioConverter(from: source, to: target) : nil
    converter?.primeMethod = .none
  }

  func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
    // A route change can swap the hardware format under an installed tap;
    // feeding a mismatched buffer to AVAudioConverter raises an exception.
    // Never fall back to an unconverted buffer when AVAudioConverter is nil.
    guard hasValidFormats, buffer.format == source, buffer.frameLength > 0 else { return nil }
    if source == target { return buffer }
    guard let converter else { return nil }
    let ratio = target.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
    guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
    var supplied = false
    var error: NSError?
    converter.convert(to: converted, error: &error) { _, status in
      if supplied {
        status.pointee = .noDataNow
        return nil
      }
      supplied = true
      status.pointee = .haveData
      return buffer
    }
    guard error == nil, converted.frameLength > 0 else { return nil }
    return converted
  }
}

@Reducer
struct DictationFeature {
  @ObservableState
  struct State: Equatable {
    enum Phase: Equatable {
      case idle
      /// Mic is on but the engine is still setting up (possibly downloading
      /// the on-device model on first use) — no words can appear yet.
      case preparing
      case recording
      /// The mic was stopped intentionally and the engine is finalizing; its
      /// last (often only) transcript is still welcome in the draft. With a
      /// delivery, the draft is sent that way once it lands.
      case finishing(send: OpenCodeDelivery?)
    }

    struct Sending: Equatable {
      var recording: Int
      var draft: SessionFeature.State.DraftState
      var delivery: OpenCodeDelivery
      var base = ""
      /// The session it was sent in; nil for a draft. It goes out only there.
      var sessionID: String?
      /// Stopped from the Live Activity, or the app left: its words wait as
      /// a draft instead of sending.
      var keepsAsDraft = false
    }

    struct Hold: Equatable {
      /// The draft as it will read with the words so far, typed text first.
      var text: String
      /// Slid up or tapped: recording continues hands-free until Send or Cancel.
      var isLocked = false
      /// What letting go will do instead of sending, while the finger is
      /// still down: sliding only arms; releasing commits. A recording locked
      /// by sliding keeps `.lock`; a tap leaves it nil.
      var armed: Arm?
      enum Arm: Equatable { case lock, cancel }

      /// What the screen draws of a hold: everything but its words.
      struct Pose: Equatable {
        var isLocked = false
        var armed: Arm?
      }

      var pose: Pose { Pose(isLocked: isLocked, armed: armed) }
    }

    struct Discarded: Equatable {
      var recording: Int
      var press: Int
    }

    struct Carried: Equatable {
      var phase: Phase
      var recording: Int
      var press: Int
      var hold: Hold?
      var transcript: String
      /// An earlier recording still finalizing for the session it was sent in.
      var sending: Sending?
      /// It was answering a pending request here: it ends with this screen
      /// instead of following to the next (`discarded`).
      var isAnswer = false
    }

    var phase: Phase = .idle
    var error: String?
    /// What was typed before the recording, spaced for its words to follow.
    /// The engine streams only the words; they land after this.
    var base = ""
    /// Which recording the dictation events belong to. A press while the
    /// last recording finalizes to send starts a new one; the last keeps
    /// finalizing as `sending` and goes out on its own.
    var recording = 0
    /// The dictation client's token for the live recording's press, so a
    /// stop or cancel that lands late only ever ends its own press.
    var press = 0
    /// A recording let go to send whose last words are still finalizing
    /// while a newer press records. It carries its own draft.
    var sending: Sending?
    /// When the last recording ended (sent, stopped, cancelled or yielded),
    /// for Raise to Talk's grace after it.
    var endedAt: Date?
    /// Recording a message by voice, Telegram style: the mic was held (and
    /// maybe locked), words collect here instead of in the draft, and they
    /// are sent when recording ends. Nil for VoiceOver's tap-to-dictate,
    /// which streams into the draft. Kept as its pose and its words: the
    /// screen draws the pose, and the words, which change with every
    /// hypothesis while speaking (10–25 a second), redraw nothing.
    var hold: Hold? {
      get { holdPose.map { Hold(text: heldText, isLocked: $0.isLocked, armed: $0.armed) } }
      set {
        holdPose = newValue?.pose
        heldText = newValue?.text ?? ""
      }
    }
    private(set) var holdPose: Hold.Pose?
    /// The hold's words (`Hold.text`); never observed, nothing draws them.
    @ObservationStateIgnored private(set) var heldText = ""
    /// `stopped` scheduled `deferredSendReady`; while waiting for it, the
    /// draft edit observer must not strip the attachments that send will use.
    var sendPending = false
    /// An answer's recording carried from the last screen, to be discarded
    /// when this screen's `.task` starts.
    var discarded: Discarded?

    var isDictating: Bool {
      phase == .preparing || phase == .recording
    }

    var isPreparing: Bool { phase == .preparing }

    var isFinishing: Bool {
      if case .finishing = phase { true } else { false }
    }

    /// Recording, or finalizing its last words.
    var hasLive: Bool { isDictating || isFinishing }

    /// How long after a recording ends Raise to Talk stays quiet: lifting
    /// the phone to read what was just dictated, or bringing it down from the
    /// face after talking into it, often covers the proximity sensor. 3 s
    /// outlasts that, and is far shorter than anyone waits before raising
    /// the phone on purpose to start a call.
    nonisolated static let raiseToTalkGrace: TimeInterval = 3

    /// Raise to Talk never starts a call while the mic records or finalizes
    /// a message (held, locked, or tapped dictation, or an earlier one still
    /// finalizing to send), nor within `raiseToTalkGrace` after one ends.
    func blocksRaise(at now: () -> Date) -> Bool {
      if hasLive || sending != nil { return true }
      guard let ended = endedAt else { return false }
      return now().timeIntervalSince(ended) < Self.raiseToTalkGrace
    }

    static func base(after typed: String) -> String {
      typed.isEmpty || typed.hasSuffix(" ") || typed.hasSuffix("\n") ? typed : typed + " "
    }

    /// The words heard so far, without what was typed before them.
    func transcript(in draft: String) -> String {
      let text = hold?.text ?? draft
      return text.hasPrefix(base) ? String(text.dropFirst(base.count)) : ""
    }

    /// Shows the words after what was typed: in the hold while the mic is
    /// held or locked, otherwise returns the updated draft text.
    mutating func show(_ transcript: String) -> String? {
      let text = base + transcript
      if hold != nil {
        hold?.text = text
        return nil
      }
      return text
    }

    /// The typed text changed under a running recording (something shared,
    /// Catch Up's composer coming back): its words follow the new text.
    mutating func rebase(onto typed: String, draft: String) -> String? {
      let current = transcript(in: draft)
      base = Self.base(after: typed)
      if hold != nil {
        _ = show(current)
        return typed
      }
      return show(current)
    }

    mutating func enterBackground() {
      if case .finishing(send: .some) = phase {
        phase = .finishing(send: nil)
      }
      sending?.keepsAsDraft = true
    }
  }

  enum Action: Equatable {
    case micTapped
    /// Touch down on the mic: dictate while held.
    case micPressBegan
    /// Finger slid onto or off the lock or cancel zone while holding the mic.
    case micPressArmed(State.Hold.Arm?)
    /// Let go of a held mic: lock or cancel if armed, otherwise finish and send.
    case micPressReleased
    /// Tapped the mic (didn't hold): lock into hands-free recording.
    case micPressLocked
    /// The system took a held mic's touch (Control Center, a call banner,
    /// the app leaving): lock so the words wait for Stop or Send.
    case micPressInterrupted
    /// Tapped Cancel in the locked dictation bar, or released on Slide to cancel.
    case micPressCancelled
    /// Tapped Stop in the dictation bar: finish and place the words in the draft.
    case insertTapped
    /// Tapped Send in the dictation bar: finish, then send the draft with the
    /// default delivery (steer).
    case sendTapped
    /// Chose Queue from Send's menu in the dictation bar mid-run.
    case queueTapped
    /// Stop on the dictation Live Activity: finish into the draft, never send.
    case stopRequested
    case ready
    case updated(String, recording: Int = 0)
    case stopped(errorMessage: String?, recording: Int = 0)
  }

  nonisolated enum CancelID: Hashable, Sendable {
    case recording(Int)
  }

  @Dependency(\.dictation) var dictation
  @Dependency(\.haptics) var haptics

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case let .micPressArmed(arm):
        guard let hold = state.hold, !hold.isLocked, hold.armed != arm, state.isDictating else { return .none }
        state.hold?.armed = arm
        // The same for lock and cancel: a tap arming, a tick disarming.
        if arm == nil { haptics.play(.selection) } else { haptics.play(.threshold) }
        return .none

      case .micPressInterrupted, .micPressLocked:
        // The permission prompt, Control Center, a banner, another finger, or
        // the app leaving: none of them is a choice to stop or send, so
        // recording carries on locked and the user picks Stop or Send.
        guard let hold = state.hold, !hold.isLocked, state.isDictating else { return .none }
        state.hold?.isLocked = true
        state.hold?.armed = nil
        if action == .micPressLocked { haptics.play(.selection) }
        return .none

      case .insertTapped:
        guard state.isDictating else { return .none }
        haptics.play(.tap)
        return Self.finish(&state, send: nil, dictation: dictation)

      case .stopRequested:
        state.sending?.keepsAsDraft = true
        // Stop on the Live Activity: like the bar's Stop, the words go to
        // the draft; a send still waiting on its last words doesn't happen.
        if case .finishing(send: .some) = state.phase {
          state.phase = .finishing(send: nil)
          return Self.ends(state.press, .insert, dictation: dictation)
        }
        return Self.finish(&state, send: nil, dictation: dictation)

      case .sendTapped, .queueTapped:
        let delivery: OpenCodeDelivery = if case .queueTapped = action { .queue } else { .steer }
        if case .finishing(send: nil) = state.phase {
          // Send after Stop, while the last words are still landing: they
          // go out with the draft instead.
          haptics.play(.tap)
          state.phase = .finishing(send: delivery)
          return Self.ends(state.press, .send, dictation: dictation)
        }
        guard state.isDictating else { return .none }
        haptics.play(.tap)
        return Self.finish(&state, send: delivery, dictation: dictation)

      case .ready:
        guard state.phase == .preparing else { return .none }
        state.phase = .recording
        return .none

      case let .updated(transcript, recording) where recording != state.recording:
        if let sending = state.sending, sending.recording == recording {
          state.sending?.draft.text = sending.base + transcript
        }
        return .none

      case .micTapped, .micPressBegan, .micPressReleased, .micPressCancelled, .updated, .stopped:
        return .none
      }
    }
  }

  static func start(
    _ state: inout State,
    draft: String,
    dictation: DictationClient
  ) -> Effect<Action> {
    state.error = nil
    state.phase = .preparing
    // The engine streams whole-session transcripts; they land after
    // whatever was already typed. The base lives in state, not here: a
    // session switch moves the recording to a composer with other text.
    state.base = State.base(after: draft)
    let recording = state.recording
    // The mic starts now, from the touch: the effect below runs on the main
    // actor, after the press's redraw, and only adopts the press's recording.
    let press = dictation.begin()
    state.press = press
    return .run { send in
      DictationLatency.mark("effect_start")
      let transcripts: AsyncThrowingStream<String, Error>
      do {
        transcripts = try await dictation.start(press)
      } catch is CancellationError where !Task.isCancelled {
        // Stopped before it reached the mic, or it yielded the session to a
        // call: over, with no words. (A cancelled effect sends nothing.)
        await send(.stopped(errorMessage: nil, recording: recording))
        return
      }
      await send(.ready)
      for try await transcript in transcripts {
        await send(.updated(transcript, recording: recording))
      }
      await send(.stopped(errorMessage: nil, recording: recording))
    } catch: { error, send in
      await send(.stopped(errorMessage: error is CancellationError ? nil : error.localizedDescription, recording: recording))
    }
    .cancellable(id: CancelID.recording(recording), cancelInFlight: true)
  }

  /// Discards dictation: tears down the mic at once, drops audio not yet
  /// transcribed, and cancels the transcript stream so nothing else lands in
  /// the draft. For cancels, sends and manual edits, where a late result
  /// would clobber what the user committed to. Safe to call
  /// unconditionally: a no-op unless dictation is active.
  static func stop(
    _ state: inout State,
    endedAt: Date?,
    dictation: DictationClient
  ) -> Effect<Action> {
    let phase = state.phase
    state.phase = .idle
    state.hold = nil
    guard phase != .idle else { return .none }
    if let endedAt { state.endedAt = endedAt }
    let press = state.press
    return .merge(
      .cancel(id: CancelID.recording(state.recording)),
      .run { _ in await dictation.cancel(press) }
    )
  }

  /// Finishes dictation intentionally (mic tap): stops capture but keeps the
  /// transcript stream alive so the engine's finalized text — often the only
  /// accurate result — still lands in the draft before the stream ends.
  static func finish(
    _ state: inout State,
    send delivery: OpenCodeDelivery?,
    dictation: DictationClient
  ) -> Effect<Action> {
    guard state.isDictating else { return .none }
    state.phase = .finishing(send: delivery)
    let press = state.press
    let end: DictationEnd = delivery == nil ? .insert : .send
    return .run { _ in
      dictation.ends(press, end)
      await dictation.stop(press)
    }
  }

  /// Tells the client how `press` ends now, for the audio hold after it.
  static func ends(_ press: Int, _ end: DictationEnd, dictation: DictationClient) -> Effect<Action> {
    .run { _ in dictation.ends(press, end) }
  }

  static func discardPending(
    _ state: inout State,
    dictation: DictationClient
  ) -> Effect<Action> {
    guard let discarded = state.discarded else { return .none }
    state.discarded = nil
    return .merge(
      .cancel(id: CancelID.recording(discarded.recording)),
      .run { _ in await dictation.cancel(discarded.press) }
    )
  }
}
