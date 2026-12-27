import AVFoundation

/// Plays a 48 kHz mono sound file into the recognizer in real time instead of a microphone, then silence.
/// For testing listening without sound in the room: `Glide --mic-file speech.wav`.
final class FileMicrophone: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.glide.file-mic", qos: .userInteractive)
    private let file: AVAudioFile
    private let onBuffer: @Sendable (AVAudioPCMBuffer) -> Void
    private var timer: DispatchSourceTimer?

    init?(path: String, onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
        self.file = file
        self.onBuffer = onBuffer
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(1))
        timer.setEventHandler { [file, onBuffer] in
            let frames = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else { return }
            try? file.read(into: buffer, frameCount: frames)
            if buffer.frameLength == 0 {
                buffer.frameLength = frames
                buffer.floatChannelData?[0].update(repeating: 0, count: Int(frames))
            }
            onBuffer(buffer)
        }
        self.timer = timer
        timer.resume()
    }

    func stop() { timer?.cancel(); timer = nil }
}

/// Records the Mac's own microphone, whatever the system's input is. Uses a capture session because
/// `AVAudioEngine` keeps the default device's format (e.g. AirPods) when pointed at another one.
final class BuiltInMicrophone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "app.glide.built-in-mic", qos: .userInteractive)
    private let onBuffer: @Sendable (AVAudioPCMBuffer) -> Void
    private static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!

    /// Nil when this Mac has no built-in microphone or it can't be opened.
    init?(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        self.onBuffer = onBuffer
        super.init()
        let builtIn: Int32 = 0x626C_746E // 'bltn'
        guard let device = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
            .devices.first(where: { $0.transportType == builtIn }),
              let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return nil }
        session.addInput(input)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { return nil }
        session.addOutput(output)
    }

    func start() { queue.async { [session] in session.startRunning() } }
    func stop() { queue.async { [session] in session.stopRunning() } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames),
                                                           into: buffer.mutableAudioBufferList) == noErr else { return }
        onBuffer(buffer)
    }
}
