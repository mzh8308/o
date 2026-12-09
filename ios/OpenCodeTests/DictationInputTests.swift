import AVFoundation
import Synchronization
import Testing
@testable import OpenCode

/// The microphone starts before the speech recognizer is ready;
/// `DictationInput` holds what it hears until the recognizer connects.
struct DictationInputTests {
  private let micFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!

  /// A microphone buffer whose samples all carry `value`, to tell buffers apart.
  private func buffer(_ value: Int16) -> AVAudioPCMBuffer {
    let buffer = AVAudioPCMBuffer(pcmFormat: micFormat, frameCapacity: 480)!
    buffer.frameLength = 480
    let sample = Float(value) / Float(Int16.max)
    for index in 0..<480 { buffer.floatChannelData![0][index] = sample }
    return buffer
  }

  private func connect(_ input: DictationInput) -> AsyncStream<AVAudioPCMBuffer> {
    let (stream, builder) = AsyncStream<AVAudioPCMBuffer>.makeStream()
    input.connect { builder.yield($0) }
    return stream
  }

  private func values(_ stream: AsyncStream<AVAudioPCMBuffer>, count: Int) async -> [Int16] {
    var iterator = stream.makeAsyncIterator()
    var values: [Int16] = []
    for _ in 0..<count {
      guard let buffer = await iterator.next() else { break }
      guard buffer.frameLength > 0 else { continue }
      let sample = withExtendedLifetime(buffer) {
        buffer.floatChannelData?[0][Int(buffer.frameLength) - 1]
      }
      if let sample { values.append(Int16((sample * Float(Int16.max)).rounded())) }
    }
    return values
  }

  /// The first words, spoken while the model loaded, reach it first and in order.
  @Test func audioHeardWhileTheModelPreparesReachesItFirst() async {
    let input = DictationInput()
    input.append(buffer(1))
    input.append(buffer(2))
    input.append(buffer(3))
    let stream = connect(input)
    input.append(buffer(4))
    input.end()
    #expect(await values(stream, count: 4) == [1, 2, 3, 4])
  }

  /// Letting go before the model is ready: it still gets everything heard.
  @Test func stoppingBeforeTheModelIsReadyKeepsTheAudio() async {
    let input = DictationInput()
    input.append(buffer(1))
    input.end()
    input.append(buffer(2))
    #expect(await values(connect(input), count: 1) == [1])
  }

  /// A cancel throws away what was heard and anything after.
  @Test func cancellingDiscardsTheAudio() async {
    let input = DictationInput()
    input.append(buffer(1))
    input.discard()
    input.append(buffer(2))
    #expect(input.isDiscarded)
    let received = Mutex(false)
    input.connect { _ in received.withLock { $0 = true } }
    input.append(buffer(3))
    #expect(received.withLock { $0 } == false)
  }

  /// The tap's buffers are only valid during its callback: the input hands the
  /// recognizer a copy, so a reused buffer never changes words already heard.
  @Test func handsOnACopyOfTheTapsBuffer() async {
    let input = DictationInput()
    let original = buffer(5)
    input.append(original)
    for index in 0..<480 { original.floatChannelData![0][index] = 0 }
    input.end()
    #expect(await values(connect(input), count: 1) == [5])
  }
}
