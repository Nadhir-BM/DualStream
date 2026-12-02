import Foundation
import CChiaki

public final class ChiakiRegistrationService: @unchecked Sendable {
    public struct Request: Sendable {
        public var host: String
        public var target: ChiakiConsoleTarget
        public var broadcast: Bool
        public var psnID: String // PSN Online-ID for PS4 < 7.0, or Base64 8-byte Account-ID
        public var pin: UInt32
        public var consolePin: UInt32

        public init(
            host: String,
            target: ChiakiConsoleTarget,
            broadcast: Bool = false,
            psnID: String,
            pin: UInt32,
            consolePin: UInt32 = 0
        ) {
            self.host = host
            self.target = target
            self.broadcast = broadcast
            self.psnID = psnID
            self.pin = pin
            self.consolePin = consolePin
        }
    }

    private final class ActiveContext {
        var regist = ChiakiRegist()
        var registLog = ChiakiLog()
        let onLog: (ChiakiLogEntry.Level, String) -> Void
        let onFinish: (ActiveContext, Result<ChiakiRegisteredConsole, Error>) -> Void
        var finished = false

        init(
            logMask: UInt32,
            onLog: @escaping (ChiakiLogEntry.Level, String) -> Void,
            onFinish: @escaping (ActiveContext, Result<ChiakiRegisteredConsole, Error>) -> Void
        ) {
            self.onLog = onLog
            self.onFinish = onFinish
            let ptr = Unmanaged.passUnretained(self).toOpaque()
            chiaki_log_init(&registLog, logMask, { level, msg, user in
                guard let user, let msg else { return }
                let ctx = Unmanaged<ActiveContext>.fromOpaque(user).takeUnretainedValue()
                let swiftLevel = ChiakiLogEntry.Level(rawValue: level.rawValue) ?? .info
                ctx.onLog(swiftLevel, String(cString: msg))
            }, ptr)
        }
    }

    private var activeContext: ActiveContext?
    private let lock = NSLock()

    public init() {}

    public func register(
        request: Request,
        logMask: UInt32 = ChiakiLogger.allLevelsMask,
        onLog: @escaping @Sendable (ChiakiLogEntry.Level, String) -> Void,
        completion: @escaping @Sendable (Result<ChiakiRegisteredConsole, Error>) -> Void
    ) {
        do {
            try ChiakiLibrary.initialize()
        } catch {
            completion(.failure(error))
            return
        }

        let isLegacyPS4 = (request.target == .ps4_8)
        var accountIDBytes = Data()
        if !isLegacyPS4 {
            guard let decoded = Data(base64Encoded: request.psnID.trimmingCharacters(in: .whitespacesAndNewlines)),
                  decoded.count == Int(CHIAKI_PSN_ACCOUNT_ID_SIZE) else {
                completion(.failure(ChiakiCoreError.invalidInput("L'Account-ID PSN doit être une chaîne Base64 de 8 octets.")))
                return
            }
            accountIDBytes = decoded
        }

        let ctx = ActiveContext(logMask: logMask, onLog: onLog) { [weak self] finishedCtx, result in
            DispatchQueue.global(qos: .userInitiated).async {
                if let strongSelf = self {
                    strongSelf.lock.lock()
                    let current = strongSelf.activeContext
                    if current === finishedCtx {
                        strongSelf.activeContext = nil
                    }
                    strongSelf.lock.unlock()
                }
                chiaki_regist_fini(&finishedCtx.regist)
                completion(result)
            }
        }

        lock.lock()
        activeContext = ctx
        lock.unlock()

        let ctxPtr = Unmanaged.passRetained(ctx).toOpaque()
        let err: ChiakiErrorCode = request.host.withCString { cHost in
            if isLegacyPS4 {
                return request.psnID.withCString { cOnlineID in
                    chiaki_swift_regist_start(
                        &ctx.regist,
                        &ctx.registLog,
                        request.target.cTarget,
                        cHost,
                        request.broadcast,
                        cOnlineID,
                        nil,
                        0,
                        request.pin,
                        request.consolePin,
                        Self.registCallback,
                        ctxPtr
                    )
                }
            } else {
                return accountIDBytes.withUnsafeBytes { rawBuf in
                    let bytesPtr = rawBuf.bindMemory(to: UInt8.self).baseAddress
                    return chiaki_swift_regist_start(
                        &ctx.regist,
                        &ctx.registLog,
                        request.target.cTarget,
                        cHost,
                        request.broadcast,
                        nil,
                        bytesPtr,
                        accountIDBytes.count,
                        request.pin,
                        request.consolePin,
                        Self.registCallback,
                        ctxPtr
                    )
                }
            }
        }

        if err != CHIAKI_ERR_SUCCESS {
            _ = Unmanaged<ActiveContext>.fromOpaque(ctxPtr).takeRetainedValue()
            lock.lock()
            activeContext = nil
            lock.unlock()
            completion(.failure(ChiakiCoreError(cError: err, context: "Enregistrement")))
        }
    }

    public func cancel() {
        lock.lock()
        let ctx = activeContext
        lock.unlock()
        if let ctx {
            chiaki_regist_stop(&ctx.regist)
        }
    }

    private static let registCallback: ChiakiRegistCb = { eventPtr, user in
        guard let user, let eventPtr else { return }
        let ctx = Unmanaged<ActiveContext>.fromOpaque(user).takeRetainedValue()
        guard !ctx.finished else { return }
        ctx.finished = true

        let event = eventPtr.pointee
        switch event.type {
        case CHIAKI_REGIST_EVENT_TYPE_FINISHED_SUCCESS:
            if let hostPtr = event.registered_host {
                let console = ChiakiRegisteredConsole(cHost: hostPtr.pointee)
                ctx.onFinish(ctx, .success(console))
            } else {
                ctx.onFinish(ctx, .failure(ChiakiCoreError.invalidInput("Réponse d'enregistrement vide")))
            }
        case CHIAKI_REGIST_EVENT_TYPE_FINISHED_CANCELED:
            ctx.onFinish(ctx, .failure(ChiakiCoreError.invalidInput("Enregistrement annulé")))
        default:
            ctx.onFinish(ctx, .failure(ChiakiCoreError.invalidInput("Échec de l'enregistrement. Vérifiez le code PIN et l'adresse IP.")))
        }
    }
}
