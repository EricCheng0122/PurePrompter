import Foundation
import AVFoundation
import os

struct AudioRouteSnapshot {
    let displayName: String
    let isExternal: Bool
    let kind: MicInputKind
    let activeUID: String
    let availableInputs: [AudioInputOption]
    let routeChanged: Bool
}

/// Owns `AVAudioSession` configuration, USB-C/Bluetooth/Built-in routing priority, hot-plug rebinding,
/// playback speaker override, and external mic silence detection strictly on `sessionQueue` (Iron Rule #8, PP-008).
final class CameraAudioRouteCoordinator {
    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "AudioRoute")
    private var externalMicDetector = ExternalMicSilenceDetector()

    private var lastAudioRebindTime: Date = .distantPast
    private var lastActiveAudioRouteUID: String?
    /// nil = Auto priority (USB > [optional Bluetooth HFP] > Built-in); non-nil = user explicitly picked UID
    private(set) var manualPreferredInputUID: String?

    var onRouteDiagnosticEvent: ((String) -> Void)?

    func setManualPreferredInputUID(_ uid: String?) {
        manualPreferredInputUID = uid
        onRouteDiagnosticEvent?(uid.map { "manual:\($0)" } ?? "auto:priority")
    }

    /// Configures AVAudioSession with `.allowBluetooth` + `.defaultToSpeaker` (Iron Rule #8).
    func configureApplicationAudioSession() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: [.allowBluetooth, .defaultToSpeaker]
            )
            // Allow Taptic Engine haptics in standby while audio session is active;
            // recording-time haptics are STRICTLY forbidden everywhere (Iron Rule #8).
            try audioSession.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try audioSession.setActive(true)
        } catch {
            logger.error("Failed configuring AVAudioSession: \(error.localizedDescription)")
        }
    }

    /// Forces built-in phone speaker for playback even when a USB-C receiver (e.g. DJI Mic RX) is attached (Iron Rule #8).
    func configurePlaybackSpeakerAudioSession() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(.playback, mode: .default, options: [])
            try audioSession.setActive(true)
            try? audioSession.overrideOutputAudioPort(.speaker)

            let outputs = audioSession.currentRoute.outputs
            let routingToBuiltInSpeaker = outputs.contains { $0.portType == .builtInSpeaker }
            if !routingToBuiltInSpeaker {
                try audioSession.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
                try audioSession.setActive(true)
                try audioSession.overrideOutputAudioPort(.speaker)
            }
        } catch {
            logger.error("Failed entering playback audio mode: \(error.localizedDescription)")
        }
    }

    func restoreFromPlaybackAudioSession(allowBTAuto: Bool) {
        let audioSession = AVAudioSession.sharedInstance()
        try? audioSession.overrideOutputAudioPort(.none)
        configureApplicationAudioSession()
        applyPreferredAudioInput(allowBTAuto: allowBTAuto)
    }

    /// Auto priority: USB-C/wired external mic > [Bluetooth HFP ONLY if allowBTAuto == true] > built-in mic.
    func applyPreferredAudioInput(allowBTAuto: Bool) {
        let audioSession = AVAudioSession.sharedInstance()
        let inputs = audioSession.availableInputs ?? []

        let targetPort: AVAudioSessionPortDescription?
        if let manualUID = manualPreferredInputUID,
           let matchedManual = inputs.first(where: { $0.uid == manualUID }) {
            targetPort = matchedManual
        } else {
            let usbPort = inputs.first(where: { $0.portType == .usbAudio })
            let wiredPort = inputs.first(where: { $0.portType == .headsetMic || $0.portType == .lineIn })
            let btPort = allowBTAuto ? inputs.first(where: { $0.portType == .bluetoothHFP }) : nil
            let builtInPort = inputs.first(where: { $0.portType == .builtInMic })
            targetPort = usbPort ?? wiredPort ?? btPort ?? builtInPort
        }

        if audioSession.preferredInput?.uid != targetPort?.uid {
            do {
                try audioSession.setPreferredInput(targetPort)
                let portName = targetPort?.portName ?? "Default"
                logger.info("Set preferred audio input to: \(portName)")
                onRouteDiagnosticEvent?("preferred:\(portName)")
            } catch {
                logger.error("Failed setting preferred audio input: \(error.localizedDescription)")
            }
        }
    }

    func shouldRebindForHotPlug(isConfigured: Bool, now: Date = Date()) -> Bool {
        let currentUID = AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid
        let should = isConfigured
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            && (lastActiveAudioRouteUID != currentUID || now.timeIntervalSince(lastAudioRebindTime) > 0.6)
        if should {
            lastAudioRebindTime = now
            lastActiveAudioRouteUID = currentUID
        }
        return should
    }

    func shouldRebindAfterSettle(isConfigured: Bool) -> Bool {
        let settledUID = AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid
        guard settledUID != lastActiveAudioRouteUID,
              isConfigured,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            return false
        }
        lastActiveAudioRouteUID = settledUID
        return true
    }

    func addAudioInputInsideConfigurationIfNeeded(
        session: AVCaptureSession,
        currentAudioInput: inout AVCaptureDeviceInput?
    ) {
        if let existing = currentAudioInput, session.inputs.contains(existing) {
            return
        }
        guard let audioDevice = AVCaptureDevice.default(for: .audio) else {
            logger.error("No default audio capture device found while attaching audio input")
            return
        }
        do {
            let aInput = try AVCaptureDeviceInput(device: audioDevice)
            if session.canAddInput(aInput) {
                session.addInput(aInput)
                currentAudioInput = aInput
                logger.info("Audio input attached to capture session")
            } else {
                logger.error("AVCaptureSession refused to add audio input")
            }
        } catch {
            logger.error("Failed to create audio capture input: \(error.localizedDescription)")
        }
    }

    func ensureAudioInputAttachedIfAuthorized(
        session: AVCaptureSession,
        isConfigured: Bool,
        currentAudioInput: inout AVCaptureDeviceInput?
    ) {
        guard isConfigured else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        let hasAudioInput = currentAudioInput.map { session.inputs.contains($0) } ?? false
        guard !hasAudioInput else { return }

        session.beginConfiguration()
        addAudioInputInsideConfigurationIfNeeded(session: session, currentAudioInput: &currentAudioInput)
        session.commitConfiguration()
    }

    func rebindAudioInput(
        session: AVCaptureSession,
        isRecording: Bool,
        currentAudioInput: inout AVCaptureDeviceInput?
    ) {
        guard !isRecording else { return }
        guard let audioDevice = AVCaptureDevice.default(for: .audio) else { return }
        do {
            let newAudioInput = try AVCaptureDeviceInput(device: audioDevice)
            session.beginConfiguration()
            if let existing = currentAudioInput, session.inputs.contains(existing) {
                session.removeInput(existing)
            }
            if session.canAddInput(newAudioInput) {
                session.addInput(newAudioInput)
                currentAudioInput = newAudioInput
                logger.info("Rebound capture audio input after hot-plug: \(audioDevice.localizedName)")
            } else if let existing = currentAudioInput, session.canAddInput(existing) {
                session.addInput(existing)
            }
            session.commitConfiguration()
        } catch {
            logger.error("Failed rebinding audio input on hot-plug: \(error.localizedDescription)")
        }
    }

    static func micKind(for portType: AVAudioSession.Port) -> MicInputKind {
        switch portType {
        case .builtInMic:
            return .builtIn
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE:
            return .bluetooth
        case .usbAudio, .headsetMic, .lineIn:
            return .usbExternal
        default:
            return .usbExternal
        }
    }

    func refreshRouteSnapshot() -> AudioRouteSnapshot {
        let audioSession = AVAudioSession.sharedInstance()
        let route = audioSession.currentRoute
        let input = route.inputs.first
        let kind: MicInputKind = input.map { Self.micKind(for: $0.portType) } ?? .builtIn
        let isExternal = (kind != .builtIn)
        let displayName = (isExternal ? input?.portName : nil) ?? "iPhone 麦克风"
        let activeUID = input?.uid ?? ""

        let options: [AudioInputOption] = (audioSession.availableInputs ?? []).map { port in
            let k = Self.micKind(for: port.portType)
            let label = (k == .builtIn) ? "iPhone 麦克风" : port.portName
            return AudioInputOption(uid: port.uid, name: label, portType: port.portType, kind: k)
        }

        let routeChanged = externalMicDetector.updateRoute(isExternal: isExternal, micName: displayName)
        if routeChanged {
            onRouteDiagnosticEvent?("route:\(displayName)")
        }

        return AudioRouteSnapshot(
            displayName: displayName,
            isExternal: isExternal,
            kind: kind,
            activeUID: activeUID,
            availableInputs: options,
            routeChanged: routeChanged
        )
    }

    // MARK: - External Mic Silence Detector Forwarding
    func resetSilenceWindow(clearHistory: Bool) {
        externalMicDetector.resetWindow(clearHistory: clearHistory)
    }

    func disableSilenceAlert() {
        externalMicDetector.disableAlert()
    }

    func evaluateExternalMicSignal(
        avgDB: Float,
        peakDB: Float,
        segments: Int,
        alertEnabled: Bool,
        isRecording: Bool
    ) -> ExternalMicSilenceTransition {
        externalMicDetector.evaluate(
            avgDB: avgDB,
            peakDB: peakDB,
            segments: segments,
            alertEnabled: alertEnabled,
            isRecording: isRecording
        )
    }

    func noSignalWarningMicName(alertEnabled: Bool) -> String? {
        externalMicDetector.noSignalWarningMicName(alertEnabled: alertEnabled)
    }
}
