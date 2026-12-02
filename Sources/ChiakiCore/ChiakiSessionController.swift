import Foundation
import CChiaki

public struct ChiakiStreamOptions: Sendable {
    public var target: ChiakiConsoleTarget
    public var host: String
    public var registKey: Data
    public var morning: Data
    public var videoProfile: ChiakiVideoProfileConfig
    public var videoProfileAutoDowngrade: Bool
    public var disableAudioVideo: ChiakiAudioVideoDisableOption
    public var enableKeyboard: Bool
    public var enableDualSense: Bool
    public var autoRegist: Bool
    public var enableIDROnFECFailure: Bool
    public var packetLossMax: Double
    public var psnDUID: String?
    public var psnAccessToken: String?
    public var psnAccountIDBase64: String?
    public var portGuessingEnabled: Bool
    public var portGuessCount: Int
    public var portGuessSocketCount: Int

    public init(
        target: ChiakiConsoleTarget,
        host: String,
        registKey: Data,
        morning: Data,
        videoProfile: ChiakiVideoProfileConfig = ChiakiVideoProfileConfig(),
        videoProfileAutoDowngrade: Bool = true,
        disableAudioVideo: ChiakiAudioVideoDisableOption = [],
        enableKeyboard: Bool = false,
        enableDualSense: Bool = true,
        autoRegist: Bool = false,
        enableIDROnFECFailure: Bool = true,
        packetLossMax: Double = 0.05,
        psnDUID: String? = nil,
        psnAccessToken: String? = nil,
        psnAccountIDBase64: String? = nil,
        portGuessingEnabled: Bool = false,
        portGuessCount: Int = 75,
        portGuessSocketCount: Int = 250
    ) {
        self.target = target
        self.host = host
        self.registKey = registKey
        self.morning = morning
        self.videoProfile = videoProfile
        self.videoProfileAutoDowngrade = videoProfileAutoDowngrade
        self.disableAudioVideo = disableAudioVideo
        self.enableKeyboard = enableKeyboard
        self.enableDualSense = enableDualSense
        self.autoRegist = autoRegist
        self.enableIDROnFECFailure = enableIDROnFECFailure
        self.packetLossMax = packetLossMax
        self.psnDUID = psnDUID
        self.psnAccessToken = psnAccessToken
        self.psnAccountIDBase64 = psnAccountIDBase64
        self.portGuessingEnabled = portGuessingEnabled
        self.portGuessCount = portGuessCount
        self.portGuessSocketCount = portGuessSocketCount
    }
}

public protocol ChiakiSessionDelegate: AnyObject {
    func chiakiSessionDidReceiveVideoSample(
        _ session: ChiakiSessionController,
        buffer: UnsafePointer<UInt8>,
        size: Int,
        framesLost: Int32,
        frameRecovered: Bool
    ) -> Bool
    func chiakiSessionDidConfigureAudio(_ session: ChiakiSessionController, channels: UInt32, sampleRate: UInt32)
    func chiakiSessionDidReceiveAudioPCM(_ session: ChiakiSessionController, samples: UnsafePointer<Int16>, sampleCount: Int)
    func chiakiSessionDidReceiveHaptics(_ session: ChiakiSessionController, buffer: UnsafePointer<UInt8>, size: Int)
    func chiakiSessionDidUpdateCantDisplay(_ session: ChiakiSessionController, cantDisplay: Bool)
    func chiakiSessionDidReceiveEvent(_ session: ChiakiSessionController, event: ChiakiSessionEvent)
}

public final class ChiakiSessionController: @unchecked Sendable {
    public let logger: ChiakiLogger
    public let options: ChiakiStreamOptions
    public weak var delegate: ChiakiSessionDelegate?

    private var session = ChiakiSession()
    private var opusDecoder = ChiakiOpusDecoder()
    private var opusEncoder = ChiakiOpusEncoder()
    private var holepunchSession: ChiakiHolepunchSession?
    private let lock = NSLock()
    private var sessionInitialized = false
    private var sessionStarted = false
    private var finalized = false
    private var micConnected = false

    public var measuredBitrateMbps: Double {
        lock.lock()
        defer { lock.unlock() }
        guard sessionInitialized else { return 0 }
        return session.stream_connection.measured_bitrate
    }

    public init(options: ChiakiStreamOptions, logger: ChiakiLogger) throws {
        try ChiakiLibrary.initialize()
        self.options = options
        self.logger = logger

        logger.withCLog { logPtr in
            chiaki_opus_decoder_init(&opusDecoder, logPtr)
            chiaki_opus_encoder_init(&opusEncoder, logPtr)
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        chiaki_opus_decoder_set_cb(
            &opusDecoder,
            { channels, rate, user in
                guard let user else { return }
                let ctrl = Unmanaged<ChiakiSessionController>.fromOpaque(user).takeUnretainedValue()
                ctrl.delegate?.chiakiSessionDidConfigureAudio(ctrl, channels: channels, sampleRate: rate)
            },
            { pcmPtr, sampleCount, user in
                guard let user, let pcmPtr else { return }
                let ctrl = Unmanaged<ChiakiSessionController>.fromOpaque(user).takeUnretainedValue()
                ctrl.delegate?.chiakiSessionDidReceiveAudioPCM(ctrl, samples: pcmPtr, sampleCount: sampleCount)
            },
            selfPtr
        )

        var audioSink = ChiakiAudioSink()
        chiaki_opus_decoder_get_sink(&opusDecoder, &audioSink)

        var hapticsSink = ChiakiAudioSink()
        hapticsSink.user = selfPtr
        hapticsSink.frame_cb = { buf, size, user in
            guard let user, let buf else { return }
            let ctrl = Unmanaged<ChiakiSessionController>.fromOpaque(user).takeUnretainedValue()
            ctrl.delegate?.chiakiSessionDidReceiveHaptics(ctrl, buffer: buf, size: size)
        }

        var displaySink = ChiakiCtrlDisplaySink()
        displaySink.user = selfPtr
        displaySink.cantdisplay_cb = { user, cantDisplay in
            guard let user else { return }
            let ctrl = Unmanaged<ChiakiSessionController>.fromOpaque(user).takeUnretainedValue()
            ctrl.delegate?.chiakiSessionDidUpdateCantDisplay(ctrl, cantDisplay: cantDisplay)
        }

        var accountIDBytes = Data(repeating: 0, count: Int(CHIAKI_PSN_ACCOUNT_ID_SIZE))
        if let psnDUID = options.psnDUID, !psnDUID.isEmpty {
            guard let token = options.psnAccessToken, !token.isEmpty else {
                throw ChiakiCoreError.invalidInput("Jeton PSN manquant pour la connexion à distance.")
            }
            if let b64 = options.psnAccountIDBase64,
               let decoded = Data(base64Encoded: b64),
               decoded.count == Int(CHIAKI_PSN_ACCOUNT_ID_SIZE) {
                accountIDBytes = decoded
            }
            let hp = token.withCString { tokenPtr in
                logger.withCLog { logPtr in
                    chiaki_holepunch_session_init(tokenPtr, logPtr)
                }
            }
            guard let hp else {
                throw ChiakiCoreError.invalidInput("Échec d'initialisation de la session PSN Holepunch")
            }
            chiaki_holepunch_session_force_port_guessing(hp, options.portGuessingEnabled)
            chiaki_holepunch_session_set_port_guessing_ports(hp, Int32(options.portGuessCount))
            chiaki_holepunch_session_set_port_guessing_socks(hp, Int32(options.portGuessSocketCount))
            self.holepunchSession = hp
        }

        let isPS5 = options.target.isPS5
        let videoProfileC = options.videoProfile.toCProfile(isPS5: isPS5)

        let initErr: ChiakiErrorCode = options.host.withCString { hostPtr in
            options.registKey.withUnsafeBytes { regBuf in
                options.morning.withUnsafeBytes { morningBuf in
                    accountIDBytes.withUnsafeBytes { accBuf in
                        logger.withCLog { logPtr in
                            chiaki_swift_session_init_and_configure(
                                &session,
                                logPtr,
                                isPS5,
                                hostPtr,
                                regBuf.bindMemory(to: UInt8.self).baseAddress,
                                options.registKey.count,
                                morningBuf.bindMemory(to: UInt8.self).baseAddress,
                                options.morning.count,
                                videoProfileC,
                                options.videoProfileAutoDowngrade,
                                ChiakiDisableAudioVideo(rawValue: options.disableAudioVideo.rawValue),
                                options.enableKeyboard,
                                options.enableDualSense,
                                options.autoRegist,
                                holepunchSession,
                                accBuf.bindMemory(to: UInt8.self).baseAddress,
                                accountIDBytes.count,
                                options.packetLossMax,
                                options.enableIDROnFECFailure,
                                Self.eventCallback,
                                selfPtr,
                                Self.videoCallback,
                                selfPtr,
                                audioSink,
                                hapticsSink,
                                displaySink
                            )
                        }
                    }
                }
            }
        }

        if initErr != CHIAKI_ERR_SUCCESS {
            chiaki_opus_decoder_fini(&opusDecoder)
            chiaki_opus_encoder_fini(&opusEncoder)
            if let hp = holepunchSession {
                chiaki_holepunch_session_fini(hp)
                holepunchSession = nil
            }
            throw ChiakiCoreError(cError: initErr, context: "Initialisation session")
        }

        var micHeader = ChiakiAudioHeader()
        chiaki_audio_header_set(&micHeader, 2, 16, 48000, 480)
        chiaki_opus_encoder_header(&micHeader, &opusEncoder, &session)
        sessionInitialized = true
    }

    deinit {
        cleanupSync()
    }

    public func connectPSNHolepunch() throws {
        guard let duid = options.psnDUID, !duid.isEmpty, let hp = holepunchSession else {
            return
        }
        var duidBytes = [UInt8](repeating: 0, count: 64)
        let parsedLen = duid.withCString { ptr in
            chiaki_swift_parse_hex(&duidBytes, duidBytes.count, ptr)
        }
        guard parsedLen > 0 else {
            throw ChiakiCoreError.invalidInput("DUID PSN invalide")
        }
        let err = logger.withCLog { logPtr in
            chiaki_swift_holepunch_connect(hp, &duidBytes, Int(parsedLen), options.target.isPS5, logPtr)
        }
        if err != CHIAKI_ERR_SUCCESS {
            throw ChiakiCoreError(cError: err, context: "PSN Holepunch")
        }
    }

    public func cancelPSNHolepunch(stopThread: Bool = false) {
        if let hp = holepunchSession {
            chiaki_holepunch_main_thread_cancel(hp, stopThread)
        }
    }

    public func start() throws {
        lock.lock()
        guard sessionInitialized, !finalized else {
            lock.unlock()
            throw ChiakiCoreError.invalidInput("Session déjà terminée")
        }
        sessionStarted = true
        lock.unlock()

        let err = chiaki_session_start(&session)
        if err != CHIAKI_ERR_SUCCESS {
            throw ChiakiCoreError(cError: err, context: "Démarrage session")
        }
    }

    public func stop() {
        lock.lock()
        let initialized = sessionInitialized && !finalized
        lock.unlock()
        if initialized {
            chiaki_session_stop(&session)
        }
    }

    public func shutdownAndJoin() {
        cleanupSync()
    }

    public func gotoBed() {
        guard sessionInitialized, !finalized else { return }
        chiaki_session_goto_bed(&session)
    }

    public func goHome() {
        guard sessionInitialized, !finalized else { return }
        chiaki_session_go_home(&session)
    }

    @discardableResult
    public func requestIDR() -> Bool {
        guard sessionInitialized, !finalized else { return false }
        let err = chiaki_session_request_idr(&session)
        if err == CHIAKI_ERR_SUCCESS {
            if let vr = session.stream_connection.video_receiver {
                chiaki_video_receiver_set_waiting_for_idr(vr, true)
            }
            return true
        }
        return false
    }

    public func setLoginPIN(_ pin: String) {
        guard sessionInitialized, !finalized else { return }
        let data = Array(pin.utf8)
        _ = data.withUnsafeBufferPointer { buf in
            chiaki_session_set_login_pin(&session, buf.baseAddress, buf.count)
        }
    }

    public func sendControllerState(_ state: inout ChiakiControllerState) {
        guard sessionInitialized, !finalized else { return }
        chiaki_session_set_controller_state(&session, &state)
    }

    public func toggleMicrophone(muted: Bool) {
        guard sessionInitialized, !finalized else { return }
        if !micConnected {
            chiaki_session_connect_microphone(&session)
            micConnected = true
        }
        chiaki_session_toggle_microphone(&session, !muted)
    }

    public func sendMicrophonePCMFrame(_ pcmSamples: UnsafeMutablePointer<Int16>) {
        guard sessionInitialized, !finalized else { return }
        chiaki_opus_encoder_frame(pcmSamples, &opusEncoder)
    }

    public func setKeyboardText(_ text: String) {
        guard sessionInitialized, !finalized else { return }
        text.withCString { ptr in
            _ = chiaki_session_keyboard_set_text(&session, ptr)
        }
    }

    public func acceptKeyboard() {
        guard sessionInitialized, !finalized else { return }
        chiaki_session_keyboard_accept(&session)
    }

    public func rejectKeyboard() {
        guard sessionInitialized, !finalized else { return }
        chiaki_session_keyboard_reject(&session)
    }

    private func cleanupSync() {
        lock.lock()
        if finalized {
            lock.unlock()
            return
        }
        finalized = true
        let wasInitialized = sessionInitialized
        let wasStarted = sessionStarted
        let hp = holepunchSession
        holepunchSession = nil
        sessionInitialized = false
        sessionStarted = false
        lock.unlock()

        if wasInitialized {
            if wasStarted {
                chiaki_session_stop(&session)
                chiaki_session_join(&session)
            }
            chiaki_session_fini(&session)
        }
        chiaki_opus_decoder_fini(&opusDecoder)
        chiaki_opus_encoder_fini(&opusEncoder)
        if let hp {
            chiaki_holepunch_session_fini(hp)
        }
    }

    private static let videoCallback: ChiakiVideoSampleCallback = { buf, bufSize, framesLost, frameRecovered, user in
        guard let user, let buf else { return false }
        let ctrl = Unmanaged<ChiakiSessionController>.fromOpaque(user).takeUnretainedValue()
        return ctrl.delegate?.chiakiSessionDidReceiveVideoSample(
            ctrl,
            buffer: buf,
            size: bufSize,
            framesLost: framesLost,
            frameRecovered: frameRecovered
        ) ?? true
    }

    private static let eventCallback: ChiakiEventCallback = { eventPtr, user in
        guard let user, let eventPtr else { return }
        let ctrl = Unmanaged<ChiakiSessionController>.fromOpaque(user).takeUnretainedValue()
        var snap = ChiakiSwiftEventSnapshot()
        chiaki_swift_snapshot_event(eventPtr, &snap)

        let mapped: ChiakiSessionEvent?
        switch snap.type {
        case CHIAKI_EVENT_CONNECTED:
            mapped = .connected
        case CHIAKI_EVENT_LOGIN_PIN_REQUEST:
            mapped = .loginPinRequest(pinIncorrect: snap.login_pin_incorrect)
        case CHIAKI_EVENT_HOLEPUNCH:
            mapped = .holepunch(finished: snap.holepunch_finished)
        case CHIAKI_EVENT_REGIST:
            mapped = .regist(ChiakiRegisteredConsole(cHost: snap.registered_host))
        case CHIAKI_EVENT_NICKNAME_RECEIVED:
            let nick = withUnsafePointer(to: &snap.server_nickname) {
                $0.withMemoryRebound(to: CChar.self, capacity: 0x20) { String(cString: $0) }
            }
            mapped = .nicknameReceived(nick)
        case CHIAKI_EVENT_KEYBOARD_OPEN:
            let txt = withUnsafePointer(to: &snap.keyboard_text) {
                $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
            }
            mapped = .keyboardOpen(txt)
        case CHIAKI_EVENT_KEYBOARD_TEXT_CHANGE:
            let txt = withUnsafePointer(to: &snap.keyboard_text) {
                $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
            }
            mapped = .keyboardTextChange(txt)
        case CHIAKI_EVENT_KEYBOARD_REMOTE_CLOSE:
            mapped = .keyboardRemoteClose
        case CHIAKI_EVENT_RUMBLE:
            mapped = .rumble(left: snap.rumble_left, right: snap.rumble_right)
        case CHIAKI_EVENT_QUIT:
            let detail = withUnsafePointer(to: &snap.quit_reason_str) {
                $0.withMemoryRebound(to: CChar.self, capacity: 512) { String(cString: $0) }
            }
            mapped = .quit(
                reason: ChiakiQuitReasonSwift(cReason: snap.quit_reason),
                detail: detail.isEmpty ? nil : detail
            )
        case CHIAKI_EVENT_TRIGGER_EFFECTS:
            let leftArr = withUnsafeBytes(of: &snap.trigger_left) { Array($0) }
            let rightArr = withUnsafeBytes(of: &snap.trigger_right) { Array($0) }
            mapped = .triggerEffects(
                typeLeft: snap.trigger_type_left,
                left: leftArr,
                typeRight: snap.trigger_type_right,
                right: rightArr
            )
        case CHIAKI_EVENT_MOTION_RESET:
            mapped = .motionReset
        case CHIAKI_EVENT_LED_COLOR:
            mapped = .ledColor(r: snap.led_color.0, g: snap.led_color.1, b: snap.led_color.2)
        case CHIAKI_EVENT_PLAYER_INDEX:
            mapped = .playerIndex(snap.player_index)
        case CHIAKI_EVENT_HAPTIC_INTENSITY:
            mapped = .hapticIntensity(ChiakiEffectIntensity(cIntensity: snap.intensity))
        case CHIAKI_EVENT_TRIGGER_INTENSITY:
            mapped = .triggerIntensity(ChiakiEffectIntensity(cIntensity: snap.intensity))
        case CHIAKI_EVENT_VIDEO_FEC_FAILURE:
            mapped = .videoFecFailure(frameIndex: snap.video_fec_frame_index, idrSent: snap.video_fec_idr_sent)
        default:
            mapped = nil
        }

        if let mapped {
            ctrl.delegate?.chiakiSessionDidReceiveEvent(ctrl, event: mapped)
        }
    }
}
