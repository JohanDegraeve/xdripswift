import Foundation
import AVFoundation
import MediaPlayer
import UIKit
import os

/// Allows playback and cancellation to be tested without producing audio.
protocol AlarmAudioPlaying: AnyObject {
    var numberOfLoops: Int { get set }
    var delegate: AVAudioPlayerDelegate? { get set }
    func play() -> Bool
    func pause()
    func stop()
}

extension AVAudioPlayer: AlarmAudioPlaying {}

/// Allows the alarm volume rules to be tested without changing the volume of a device.
protocol SystemVolumeSetting: AnyObject {
    /// System output volume between 0 and 1.
    var current: Float { get }
    /// True while sound plays from the device's own speaker and from nowhere else.
    var usesBuiltInSpeaker: Bool { get }
    /// Call `ready` once the volume can be set. A new call replaces one that is still waiting.
    func prepare(_ ready: @escaping () -> Void)
    /// Set the volume. Has no effect before `ready` or after `release()`.
    func set(_ volume: Float)
    /// Withdraw a waiting call to `prepare` and give up the means to set the volume.
    func release()
}

/// Sets the system output volume through the slider of a hidden `MPVolumeView`. iOS has no API
/// for this and the slider only works while its view is in a window, so the volume can stay as
/// it is. The sound then keeps playing at that volume.
final class SystemVolume: SystemVolumeSetting {
    /// The slider ignores a value set before its view has been in a window for a moment.
    private static let sliderDelay = 0.3

    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryPlaySound)
    private lazy var volumeView = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
    private var preparationID: UUID?

    var current: Float { AVAudioSession.sharedInstance().outputVolume }

    var usesBuiltInSpeaker: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return !outputs.isEmpty && outputs.allSatisfy { $0.portType == .builtInSpeaker }
    }

    func prepare(_ ready: @escaping () -> Void) {
        if volumeView.window == nil {
            guard let window = Self.window() else {
                trace("could not prepare the system volume, no window available", log: log, category: ConstantsLog.categoryPlaySound, type: .error)
                return
            }
            volumeView.alpha = 0.0001
            volumeView.isUserInteractionEnabled = false
            window.addSubview(volumeView)
        }
        let preparationID = UUID()
        self.preparationID = preparationID
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sliderDelay) { [weak self] in
            guard let self, self.preparationID == preparationID else { return }
            self.preparationID = nil
            ready()
        }
    }

    func set(_ volume: Float) {
        guard volumeView.window != nil, let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first else {
            trace("could not set the system volume, no volume slider available", log: log, category: ConstantsLog.categoryPlaySound, type: .error)
            return
        }
        trace("setting the system volume from %{public}@ to %{public}@", log: log, category: ConstantsLog.categoryPlaySound, type: .info, current.description, volume.description)
        slider.setValue(volume, animated: false)
    }

    func release() {
        preparationID = nil
        volumeView.removeFromSuperview()
    }

    /// The scene can be in the background when an alarm starts, so any window will do.
    private static func window() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first { $0.activationState == .foregroundActive }
        return active?.windows.first { $0.isKeyWindow } ?? scenes.flatMap(\.windows).first
    }
}

/// Plays audio through the playback session, overriding the silent switch.
class SoundPlayer: NSObject, AVAudioPlayerDelegate {
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryPlaySound)
    // Audio route negotiation must not block the main thread.
    private static let activationQueue = DispatchQueue(label: "SoundPlayer.audioSessionActivation")

    private var audioPlayer: AlarmAudioPlaying?
    private var playbackID: UUID?
    private var activationID: UUID?
    private var repeats = false
    private var interrupted = false
    private var paused = false
    private var completion: (() -> Void)?
    private var repeatVibration: (() -> Void)?
    private var vibrationID: UUID?
    private var cancelVibration: (() -> Void)?
    private var minimumVolume: Float = 0
    private var volumeControlInUse = false
    private var raisedVolume: (from: Float, to: Float)?
    private var observers = [NSObjectProtocol]()
    private let activateSession: (@escaping (Error?) -> Void) -> Void
    private let makePlayer: (URL) throws -> AlarmAudioPlaying
    private let scheduleVibration: (@escaping () -> Void) -> (() -> Void)
    private let systemVolume: SystemVolumeSetting

    init(
        activateSession: @escaping (@escaping (Error?) -> Void) -> Void = SoundPlayer.activateAudioSession,
        makePlayer: @escaping (URL) throws -> AlarmAudioPlaying = { try AVAudioPlayer(contentsOf: $0) },
        scheduleVibration: @escaping (@escaping () -> Void) -> (() -> Void) = SoundPlayer.scheduleRepeatedVibration,
        systemVolume: SystemVolumeSetting = SystemVolume()
    ) {
        self.activateSession = activateSession
        self.makePlayer = makePlayer
        self.scheduleVibration = scheduleVibration
        self.systemVolume = systemVolume
        super.init()
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
            let options = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            self?.handleInterruption(type: type, shouldResume: AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume))
        })
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            self?.interrupted = false
            self?.stopPlaying()
        })
    }

    static func activateAudioSession(completion: @escaping (Error?) -> Void) {
        activationQueue.async {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, options: .mixWithOthers)
                try session.setActive(true)
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    private static func scheduleRepeatedVibration(action: @escaping () -> Void) -> (() -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        // Repeat the standard vibration once per second while the sound loops.
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler(handler: action)
        timer.resume()
        return { timer.cancel() }
    }

    /// Play the file once unless repetition is requested.
    func playSound(soundFileName: String, repeatSound: Bool = false, repeatVibration: (() -> Void)? = nil, minimumVolume: Float = 0, onFinished: (() -> Void)? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.playSound(soundFileName: soundFileName, repeatSound: repeatSound, repeatVibration: repeatVibration, minimumVolume: minimumVolume, onFinished: onFinished)
            }
            return
        }
        stopPlaying()
        playbackID = UUID()
        repeats = repeatSound
        self.repeatVibration = repeatVibration
        self.minimumVolume = minimumVolume
        completion = onFinished
        do {
            guard let url = Bundle.main.url(forResource: soundFileName, withExtension: "") else {
                throw CocoaError(.fileNoSuchFile)
            }
            audioPlayer = try makePlayer(url)
            audioPlayer?.delegate = self
            audioPlayer?.numberOfLoops = repeatSound ? -1 : 0
            activateAndPlay()
        } catch {
            playbackFailed(error)
        }
    }

    private func activateAndPlay() {
        guard let playbackID, !paused, activationID == nil else { return }
        // iOS does not always send an interruption end. Let a new attempt activate the session.
        interrupted = false
        let activationID = UUID()
        self.activationID = activationID
        activateSession { [weak self] error in
            let finish = {
                guard let self, self.playbackID == playbackID,
                      self.activationID == activationID, !self.interrupted, !self.paused else { return }
                self.activationID = nil
                if let error {
                    self.playbackFailed(error)
                } else if self.audioPlayer?.play() != true {
                    self.playbackFailed(CocoaError(.fileReadUnknown))
                } else {
                    self.raiseVolume()
                    self.startRepeatedVibration()
                }
            }
            if Thread.isMainThread { finish() } else { DispatchQueue.main.async(execute: finish) }
        }
    }

    private func startRepeatedVibration() {
        stopRepeatedVibration()
        guard repeats, repeatVibration != nil, let playbackID, !paused, !interrupted else { return }
        // Ignore callbacks queued before a pause or a replacement alarm.
        let vibrationID = UUID()
        self.vibrationID = vibrationID
        cancelVibration = scheduleVibration { [weak self] in
            guard let self, self.playbackID == playbackID, self.vibrationID == vibrationID,
                  !self.paused, !self.interrupted else { return }
            self.repeatVibration?()
        }
    }

    private func stopRepeatedVibration() {
        vibrationID = nil
        cancelVibration?()
        cancelVibration = nil
    }

    /// Raise the system volume once per sound, and only when it is below the requested minimum.
    private func raiseVolume() {
        let minimum = minimumVolume
        // A resumed sound must not raise a volume the user has lowered in the meantime.
        minimumVolume = 0
        guard minimum > 0, let playbackID else { return }
        guard raisedVolume == nil else {
            // The alarm that this sound replaced has raised the volume, so it can be set at once.
            raiseVolume(to: minimum)
            return
        }
        volumeControlInUse = true
        // Read the volume only when it can be set, so that a volume turned up in the meantime is not lowered.
        systemVolume.prepare { [weak self] in
            guard let self, self.playbackID == playbackID else { return }
            self.raiseVolume(to: minimum)
            if self.raisedVolume == nil { self.putVolumeBack() }
        }
    }

    /// Each output has its own volume. Only the speaker is raised, so that headphones are never left loud.
    private func raiseVolume(to minimum: Float) {
        guard systemVolume.usesBuiltInSpeaker else {
            trace("system volume not raised, the sound does not play from the speaker", log: log, category: ConstantsLog.categoryPlaySound, type: .info)
            return
        }
        let current = systemVolume.current
        guard current < minimum else { return }
        raisedVolume = (current, minimum)
        systemVolume.set(minimum)
    }

    /// Put the volume back on the next turn of the main queue. A more urgent alarm can replace
    /// this one in the same turn. It then keeps the raised volume, instead of relying on the
    /// system to report the restored volume in time for the new alarm to raise it again.
    private func restoreVolume() {
        guard volumeControlInUse else { return }
        // Capturing self keeps a player that is released on stop until the volume is back.
        DispatchQueue.main.async {
            if self.playbackID == nil { self.putVolumeBack() }
        }
    }

    private func putVolumeBack() {
        guard volumeControlInUse else { return }
        volumeControlInUse = false
        if let raisedVolume {
            let onSpeaker = systemVolume.usesBuiltInSpeaker
            let current = systemVolume.current
            // Keep a volume that was changed while the sound was playing, and the volume of another output.
            if onSpeaker, abs(current - raisedVolume.to) < 0.05 {
                systemVolume.set(raisedVolume.from)
            } else {
                trace("system volume not put back, on the speaker: %{public}@, volume %{public}@, raised to %{public}@", log: log, category: ConstantsLog.categoryPlaySound, type: .info, onSpeaker.description, current.description, raisedVolume.to.description)
            }
        }
        raisedVolume = nil
        systemVolume.release()
    }

    /// Keep Speak Glucose suppressed while playback is pending or interrupted.
    func isPlaying() -> Bool {
        return playbackID != nil
    }

    /// Pause previews without losing the current position.
    func pausePlaying() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.pausePlaying() }
            return
        }
        guard playbackID != nil else { return }
        paused = true
        stopRepeatedVibration()
        activationID = nil
        audioPlayer?.pause()
    }

    func resumePlaying() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.resumePlaying() }
            return
        }
        guard playbackID != nil, paused else { return }
        paused = false
        activateAndPlay()
    }

    /// Retry an interrupted repeating alarm during the next alert check.
    func retryInterruptedPlayback() {
        guard repeats, interrupted else { return }
        activateAndPlay()
    }

    func stopPlaying() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.stopPlaying() }
            return
        }
        stopRepeatedVibration()
        repeatVibration = nil
        playbackID = nil
        activationID = nil
        audioPlayer?.stop()
        audioPlayer?.delegate = nil
        audioPlayer = nil
        restoreVolume()
        let onFinished = completion
        completion = nil
        repeats = false
        paused = false
        onFinished?()
    }

    /// Resume only the current alarm after an audio interruption.
    func handleInterruption(type: AVAudioSession.InterruptionType, shouldResume: Bool) {
        switch type {
        case .began:
            interrupted = true
            stopRepeatedVibration()
            activationID = nil
            audioPlayer?.pause()
            if !repeats { stopPlaying() }
        case .ended:
            let wasInterrupted = interrupted
            interrupted = false
            // A new alarm or preview may have already recovered the audio session.
            guard wasInterrupted else { return }
            if shouldResume && playbackID != nil {
                activateAndPlay()
            } else {
                stopPlaying()
            }
        @unknown default:
            break
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard let current = audioPlayer, current === player else { return }
        if !flag { trace("alarm sound did not finish successfully", log: log, category: ConstantsLog.categoryPlaySound, type: .error) }
        stopPlaying()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        guard let current = audioPlayer, current === player else { return }
        playbackFailed(error ?? CocoaError(.fileReadCorruptFile))
    }

    private func playbackFailed(_ error: Error) {
        trace("could not play alarm sound: %{public}@", log: log, category: ConstantsLog.categoryPlaySound, type: .error, error.localizedDescription)
        stopPlaying()
    }

    deinit {
        cancelVibration?()
        observers.forEach(NotificationCenter.default.removeObserver)
        audioPlayer?.stop()
        putVolumeBack()
    }
}
