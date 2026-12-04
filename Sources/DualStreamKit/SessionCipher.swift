import Foundation
import CryptoKit
import CommonCrypto
import os
import DualStreamCrypto

// MARK: - Firmware Lookup Tables (Decoded Once on First Access)

private enum HandshakeKeyTables {
    static let legacyEchoA: [UInt8] = [
        0x01, 0x49, 0x87, 0x9b, 0x65, 0x39, 0x8b, 0x39,
        0x4b, 0x3a, 0x8d, 0x48, 0xc3, 0x0a, 0xef, 0x51
    ]

    static let legacyEchoB: [UInt8] = [
        0xe1, 0xec, 0x9c, 0x3a, 0xdd, 0xbd, 0x08, 0x85,
        0xfc, 0x0e, 0x1d, 0x78, 0x90, 0x32, 0xc0, 0x04
    ]

    static let legacyPairingBase: [UInt8] = [
        0x3f, 0x1c, 0xc4, 0xb6, 0xdc, 0xbb, 0x3e, 0xcc,
        0x50, 0xba, 0xed, 0xef, 0x97, 0x34, 0xc7, 0xc9
    ]

    static let hmacKeyPS5 = SymmetricKey(data: [
        0x46, 0x46, 0x87, 0xb3, 0x49, 0xca, 0x8c, 0xe8,
        0x59, 0xc5, 0x27, 0x0f, 0x5d, 0x7a, 0x69, 0xd6
    ] as [UInt8])

    static let hmacKeyPS4Modern = SymmetricKey(data: [
        0x20, 0xd6, 0x6f, 0x59, 0x04, 0xea, 0x7c, 0x14,
        0xe5, 0x57, 0xff, 0xc5, 0x2e, 0x48, 0x8a, 0xc8
    ] as [UInt8])

    static let hmacKeyPS4Legacy = SymmetricKey(data: [
        0xac, 0x07, 0x88, 0x83, 0xc8, 0x3a, 0x1f, 0xe8,
        0x11, 0x46, 0x3a, 0xf3, 0x9e, 0xe3, 0xe3, 0x77
    ] as [UInt8])

    static let ps4PrimarySBox: [UInt8] = Array(Data(base64Encoded: """
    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
    """)!)

    static let ps5PrimarySBox: [UInt8] = Array(Data(base64Encoded: """
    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
    """)!)

    static let ps4SecondarySBox: [UInt8] = Array(Data(base64Encoded: """
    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
    """)!)

    static let ps5SecondarySBox: [UInt8] = Array(Data(base64Encoded: """
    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
    """)!)

    static let ps4PairingMask0: [UInt8] = Array(Data(base64Encoded: """
    vs5d8MF9tdDLMBNdqlYj+8S88Y84V/vU1D8mOLXO7WohvDjQHmjMe0XRvkIaCKoW/bDA9No16RL9IQdINMH8n4y2y12ynITgGvqg\
    x+s6k7Oz8RWvE70hq+pbgFBrMR18HUC6PFYO55Q6W6FAgHQKrSjPR99CpmnpXrvAwA6yxYruCAPShOWRAB1GBlUJnTmf2Of9rZ6T\
    l8Xq56MQp/Kik38HBLTuu7+II5xup2KxS2ceuDsfZJNameza/Qxqt/7kEnYyZbhBI9EXCZwkLVydEnneoc5prKS8OS9XOIRhLSro\
    BPjVnQv/flYM7IcKHqvfk4ET7s8yAlq/sBe3urV/8AF74cs5fmBtpHVuKZJFpk90AIZ4c779PuDRDGwLSQmDbIWKHcsWzoF8Scks\
    Y2He4j+YsnPwmux7fPHJ4X+lGYtL6DikNH30KP4NTRFXDJXxr9c0gPTrm1Dmal3qzgyFTsVbk0TEJJiA/PdynDEL7olns6JpT7N5\
    WhQCcO1QE3UAavPGBRoAMzT1rJ4E28IAsBvE85edf764I42Z58t0N0xX7NJpSUZ1dK9RQKQRe7MvUdri7zNzEhglOQMJykncjvGU\
    14AXnodGwQR40eU9JYjscjooQWgUbhDkyVd1kP4iGmOO9LiNGjb9tstywpdSn5FyG3VXkDv9WpOM2/yjA98=
    """)!)

    static let ps5PairingMask0: [UInt8] = Array(Data(base64Encoded: """
    JNjCaUxneHHuMb0rg7IdYcmnju2a02prXMg1eack4hcGYC7f9NsnEFXZ6hZOkAy/QG9UpTFwLV0eJ983QLqdXf/hBXCA1LfCln8v\
    QutaCN7BtVIV9rXy2Wmlx8R/RmSk/UaYp+Eqjm+vZUIoucJvPuPkTuRbnWAQuFqwfQQMTCR4vbi624/joHVtKMIzWzKD3VGwpY0J\
    ZuRcuHAL5oIUttKwwuBV84StnTr4d/Wdmql98UUbm1Ul2MH/A6VICxsZDL3gzUjzLJkZ1ri71jVDb3Hj7z6XuOlAqEfg4AEWnafl\
    lEsd0oCif/KYEDgNuFbDektMhewvI4mv1bqarbBhnFG0bQJJJqQ0hCA1MCMKRxQyGpYO6A+WltS6aDpnFXTg1mBMaFBzFC8RWazI\
    MtHbTIqUdTNh0dT9qmphaNiuMU+4B3snD/kLsMJks3Lqi4dACbSCtK12+TYFYInIIOul8VELJ6fwdoSW67EuwoUovEg01AGNWyVU\
    4MRPoPqZjW16ZLGpXaT59SLrmvSoenhLf+KLBFBDfSYtGZg4ak8tMBUuT825zp6NEsn+M4uEzltA439ybWyKap5U8eNkXW5/rBrn\
    9/oAIu0rI/pYxetEkl3MqoKfI/umyWUq4HkSZSw0xSMWycwFMPOWC5BnGqdpTD5DJJ1OaL2LdW6dB28aaro=
    """)!)

    static let ps4SessionMask1: [UInt8] = Array(Data(base64Encoded: """
    yEjCtAjriPdfSgktWR8JzRwY9HooSpZts1lxU3V+glBX5Fmz9ElpQOsXyZ8Xl3GuyWB/+C4IlOhD6tpr5RlZMx+JrkdXexxm/v+V\
    v1Vr1ZMn6qYkZzmf0wyqJkLnZk3YGHX+RANG7j74PLeFlwMHBpL/WRcnCyH3BX9pkA44kcZnI0i6CI5X3ZHQQEccW7/IBj+WoNwA\
    5Zr1O5CAZrsPkzAHK1ZFoJqxsHIM5N1w3Xxav9ToDco35Q79Eu55ml6nHjGvH0ZSyvNCAD3yiXwcd2C3SoB2R0s/tpEvnMLxrUQp\
    yzKMCo0FdUah+NoapyDeMln+cLWH85L9tN/0puN9mDvhuhjbYdHCpu4IJfqGinv+vAK9Il8lMFFdKDZaKY5S60kUKH8KxGklhWvs\
    MzNXq1ATz+dzeCMGTR+7OBGxbmxvzUsOQoWAu6g5aMlbu0ZYhohXiF7qfDff/QI5RYku8uTwCMC265xueoGjJkb+4XA8PhF6Ms5F\
    An0yzQgHBqOo9zT+7gawFNZrLS4Br3cR7B8xOBec0ODFTaTWrbnm4ePinkSRml4myszaTdd4anWmGa3MYse2DRSxvuvLEM+p7uJC\
    CDWKXLzxSf5keANJDIXw5Hcm0l71wTs9LczPKqztiFJ0bb+yufdYURxQ9j3yxEcKITBHgS3kdQ2PLSKwYyc=
    """)!)

    static let ps5SessionMask1: [UInt8] = Array(Data(base64Encoded: """
    eU14MP4QUkyokFuafl/T4RPg8Q+j57tFf9yO1fEEXHhR7/hlWQM5hDeuWd8jtmA05kvi9UwTxtr5/bNlhNZF7CwA8u3cy5NuYUbl\
    1gGU7niFDmhetVvN02NB/IFDHG98uui9hjHVcH+1SpA+hOFx4AKZ9HHnAu02r95WwpDgrsL5r1PG2GIWMif7bptIxur/b3gCIpgs\
    H7+wjqk5vN8X3tcO4XoBDsOH/Krkaw9bCvEYGYrlLDabQDCZJJRI10eyr2uMQJ5NbTQHwSYvuxT3vDZSvYT+Spr0its0iarxDZQL\
    kvQc5Gx5LW7AGQrVVZQUBRPCYiOz1CbERFZ6zRzq1HS5NkCfCPtJYgWSmK0dn4p2i9QPIUB2thaRRZNmzBLqTfQJ4qwz0G9DUQc+\
    15UsHh8MJLMOOu+V9et33SDyNZjyrqlm5hPvXTotZu3iHukySkC/N8ZwKdmMoWFKKT3HVZyUnskRRRAopyfR09CEecepsPavRYw8\
    1N879w2iTxOXeCfwSMClq4MBBdAS1x4SOk6Yd666sU61O1nKbaURgJGcB2lZWlNwfJWXEW1mjaO9uy2wv5sQy8cPW35n4rBLuhAS\
    ubyX/UjkisEPoTCdViAkGn1boLS+nThPtFaoTRN8ROiEl+t4LFKF5KL289lxnu64EUf7qRvHQMbhGW1QoSo=
    """)!)
}

// MARK: - Handshake & Control Channel Cipher (AES-128-CFB128 + HMAC-SHA256 IV)

public final class DSHandshakeCipher: @unchecked Sendable {
    public let platform: DSConsolePlatform
    public let cipherKey: [UInt8]     // 16 bytes
    public let seedVector: [UInt8]    // 16 bytes

    private var ecbCryptor: CCCryptorRef?
    private let lock = DSUnfairLock()

    internal init(platform: DSConsolePlatform, cipherKey: [UInt8], seedVector: [UInt8]) throws {
        guard cipherKey.count == 16, seedVector.count == 16 else {
            throw DualStreamError.cryptoFailure("Invalid 128-bit handshake key dimensions")
        }
        self.platform = platform
        self.cipherKey = cipherKey
        self.seedVector = seedVector

        var ref: CCCryptorRef?
        let status = cipherKey.withUnsafeBytes { keyPtr in
            CCCryptorCreate(
                CCOperation(kCCEncrypt),
                CCAlgorithm(kCCAlgorithmAES),
                CCOptions(kCCOptionECBMode),
                keyPtr.baseAddress,
                kCCKeySizeAES128,
                nil,
                &ref
            )
        }
        guard status == kCCSuccess, let validRef = ref else {
            throw DualStreamError.cryptoFailure("CCCryptorCreate failed with status \(status)")
        }
        self.ecbCryptor = validRef
    }

    deinit {
        if let ref = ecbCryptor {
            CCCryptorRelease(ref)
        }
    }

    /// Derives session authentication cipher from console challenge nonce and paired RP-Key (`morningKey`).
    public convenience init(
        authPlatform platform: DSConsolePlatform,
        nonce: Data,
        morningKey: Data
    ) throws {
        guard nonce.count >= 16, morningKey.count >= 16 else {
            throw DualStreamError.cryptoFailure("Auth nonce or morning key shorter than 16 bytes")
        }
        let n = Array(nonce.prefix(16))
        let m = Array(morningKey.prefix(16))
        var key = [UInt8](repeating: 0, count: 16)
        var seed = [UInt8](repeating: 0, count: 16)

        if platform == .ps4Legacy8 || platform == .ps4Legacy9 {
            for i in 0..<16 {
                var s = n[i] &- UInt8(i) &- 0x27
                s ^= HandshakeKeyTables.legacyEchoA[i]
                seed[i] = s

                var k = m[i] &- UInt8(i) &+ 0x34
                k ^= HandshakeKeyTables.legacyEchoB[i]
                k ^= n[i]
                key[i] = k
            }
        } else {
            let isPS5 = platform.isPS5
            let tableA = isPS5 ? HandshakeKeyTables.ps5PrimarySBox : HandshakeKeyTables.ps4PrimarySBox
            let tableB = isPS5 ? HandshakeKeyTables.ps5SecondarySBox : HandshakeKeyTables.ps4SecondarySBox

            let baseA = Int(n[0] >> 3) * 0x70
            for i in 0..<16 {
                var v = n[i]
                if isPS5 {
                    v = v &- 0x2d &- UInt8(i)
                } else {
                    v = v &+ 0x36 &+ UInt8(i)
                }
                seed[i] = v ^ tableA[baseA + i]
            }

            let baseB = Int(n[7] >> 3) * 0x70
            if isPS5 {
                for i in 0..<16 {
                    var v = m[i] &+ 0x18 &+ UInt8(i)
                    v ^= n[i]
                    v ^= tableB[baseB + i]
                    key[i] = v
                }
            } else {
                for i in 0..<16 {
                    var v = tableB[baseB + i] ^ m[i]
                    v = v &+ 0x21 &+ UInt8(i)
                    v ^= n[i]
                    key[i] = v
                }
            }
        }

        try self.init(platform: platform, cipherKey: key, seedVector: seed)
    }

    /// Derives console registration cipher from random 16-byte seed vector, key table offset, and 8-digit PIN.
    public convenience init(
        pairingPlatform platform: DSConsolePlatform,
        seedVector: Data,
        offset: Int,
        pinCode: UInt32
    ) throws {
        guard seedVector.count >= 16 else {
            throw DualStreamError.cryptoFailure("Pairing seed vector shorter than 16 bytes")
        }
        let seed = Array(seedVector.prefix(16))

        if platform == .ps4Legacy8 || platform == .ps4Legacy9 {
            var key = HandshakeKeyTables.legacyPairingBase
            key[0] ^= UInt8((pinCode >> 24) & 0xff)
            key[1] ^= UInt8((pinCode >> 16) & 0xff)
            key[2] ^= UInt8((pinCode >> 8) & 0xff)
            key[3] ^= UInt8(pinCode & 0xff)
            try self.init(platform: .ps4Legacy9, cipherKey: key, seedVector: seed)
        } else {
            guard offset >= 0 && offset < 0x20 else {
                throw DualStreamError.cryptoFailure("Pairing key offset out of range")
            }
            let mask0 = platform.isPS5 ? HandshakeKeyTables.ps5PairingMask0 : HandshakeKeyTables.ps4PairingMask0
            var key = [UInt8](repeating: 0, count: 16)
            for i in 0..<16 {
                key[i] = mask0[i * 0x20 + offset]
            }
            key[12] ^= UInt8((pinCode >> 24) & 0xff)
            key[13] ^= UInt8((pinCode >> 16) & 0xff)
            key[14] ^= UInt8((pinCode >> 8) & 0xff)
            key[15] ^= UInt8(pinCode & 0xff)
            try self.init(platform: platform, cipherKey: key, seedVector: seed)
        }
    }

    /// Computes 16-byte obfuscated session token (`aeropause`) embedded in registration payloads.
    public static func computeSessionToken(
        platform: DSConsolePlatform,
        offset: Int,
        seedVector: Data
    ) throws -> Data {
        guard seedVector.count >= 16 else {
            throw DualStreamError.cryptoFailure("Seed vector shorter than 16 bytes")
        }
        let seed = Array(seedVector.prefix(16))
        var out = [UInt8](repeating: 0, count: 16)

        if platform == .ps4Legacy8 || platform == .ps4Legacy9 {
            for i in 0..<16 {
                let v = seed[i] &- UInt8(i) &- 0x29
                out[i] = v ^ HandshakeKeyTables.legacyEchoB[i]
            }
            return Data(out)
        }

        guard offset >= 0 && offset < 0x20 else {
            throw DualStreamError.cryptoFailure("Session mask offset out of bounds")
        }
        let mask1 = platform.isPS5 ? HandshakeKeyTables.ps5SessionMask1 : HandshakeKeyTables.ps4SessionMask1
        let delta: UInt8 = platform.isPS5 ? UInt8(bitPattern: -0x2d) : 0x29
        for i in 0..<16 {
            let k = mask1[i * 0x20 + offset]
            out[i] = (seed[i] ^ k) &+ delta &+ UInt8(i)
        }
        return Data(out)
    }

    public func deriveIV(counter: UInt64) -> [UInt8] {
        var msg = [UInt8](repeating: 0, count: 24)
        for i in 0..<16 { msg[i] = seedVector[i] }
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { ptr in
            for i in 0..<8 { msg[16 + i] = ptr[i] }
        }

        let hmacKey: SymmetricKey
        if platform == .ps5 || platform == .ps5Unknown {
            hmacKey = HandshakeKeyTables.hmacKeyPS5
        } else if platform == .ps4Legacy8 || platform == .ps4Legacy9 {
            hmacKey = HandshakeKeyTables.hmacKeyPS4Legacy
        } else {
            hmacKey = HandshakeKeyTables.hmacKeyPS4Modern
        }

        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: hmacKey)
        return Array(mac.prefix(16))
    }

    public func encrypt(counter: UInt64, data: Data) throws -> Data {
        try processCFB128(counter: counter, data: data, encrypting: true)
    }

    public func decrypt(counter: UInt64, data: Data) throws -> Data {
        try processCFB128(counter: counter, data: data, encrypting: false)
    }

    private func processCFB128(counter: UInt64, data: Data, encrypting: Bool) throws -> Data {
        if data.isEmpty { return Data() }
        var shiftReg = deriveIV(counter: counter)
        var keystreamBlock = [UInt8](repeating: 0, count: 16)
        var out = Data(count: data.count)

        lock.lock()
        defer { lock.unlock() }

        guard let cryptor = ecbCryptor else {
            throw DualStreamError.cryptoFailure("Disposed handshake cipher")
        }

        var status: CCCryptorStatus = CCCryptorStatus(kCCSuccess)
        out.withUnsafeMutableBytes { outRaw in
            data.withUnsafeBytes { inRaw in
                guard let outPtr = outRaw.bindMemory(to: UInt8.self).baseAddress,
                      let inPtr = inRaw.bindMemory(to: UInt8.self).baseAddress else { return }

                var ivOff = 0
                for idx in 0..<data.count {
                    if ivOff == 0 {
                        var moved = 0
                        status = CCCryptorUpdate(
                            cryptor,
                            &shiftReg,
                            16,
                            &keystreamBlock,
                            16,
                            &moved
                        )
                        if status != kCCSuccess { return }
                        shiftReg = keystreamBlock
                    }
                    let srcByte = inPtr[idx]
                    if encrypting {
                        let c = srcByte ^ shiftReg[ivOff]
                        shiftReg[ivOff] = c
                        outPtr[idx] = c
                    } else {
                        let p = srcByte ^ shiftReg[ivOff]
                        shiftReg[ivOff] = srcByte
                        outPtr[idx] = p
                    }
                    ivOff = (ivOff + 1) & 0x0F
                }
            }
        }

        guard status == kCCSuccess else {
            throw DualStreamError.cryptoFailure("AES-CFB128 block transform failed (\(status))")
        }
        return out
    }
}

// MARK: - 64-Bit Wrapping Key Position Tracker

public final class DSKeyPositionTracker: @unchecked Sendable {
    private var previousPosition: UInt64 = 0
    private let lock = DSUnfairLock()

    public init() {}

    @inline(__always)
    public func resolve(low32: UInt32, commit: Bool) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }

        let prevLow = UInt32(truncatingIfNeeded: previousPosition)
        var high = UInt32(truncatingIfNeeded: previousPosition >> 32)

        if DSSeq32.greaterThan(low32, prevLow) && low32 < prevLow {
            high &+= 1
        } else if DSSeq32.lessThan(low32, prevLow) && low32 > prevLow && high > 0 {
            high &-= 1
        }

        let resolved = (UInt64(high) << 32) | UInt64(low32)
        if commit {
            previousPosition = resolved
        }
        return resolved
    }

    @inline(__always)
    public func commit(_ position: UInt64) {
        lock.lock()
        previousPosition = position
        lock.unlock()
    }
}

// MARK: - Real-Time Takion Stream Cipher (Hardware AES-128-CTR + 16-Byte Nonce GMAC)

public final class DSStreamCipher: @unchecked Sendable {
    public static let blockSize = 16
    public static let gmacTagLength = 4
    private static let gmacKeyRefreshStride: UInt64 = 45_000
    private static let gmacKeyRefreshIVStep: UInt64 = 44_910

    public let streamIndex: UInt8
    private let keyBase: [UInt8]          // 16 bytes
    private let ivBase: [UInt8]           // 16 bytes
    private let gmacBaseKey: [UInt8]      // 16 bytes

    private var ecbCryptor: CCCryptorRef?
    private var currentGMACIndex: UInt64 = 0
    private var currentGMACKey: SymmetricKey
    private let lock = DSUnfairLock()

    /// Initializes Takion stream cipher (`streamIndex = 2` for client->console, `3` for console->client).
    public init(streamIndex: UInt8, handshakeKey: Data, sharedSecret: Data) throws {
        guard handshakeKey.count >= 16, sharedSecret.count == 32 else {
            throw DualStreamError.cryptoFailure("Invalid Takion stream key material lengths")
        }
        self.streamIndex = streamIndex

        var kdfInput = [UInt8]()
        kdfInput.reserveCapacity(21)
        kdfInput.append(contentsOf: [0x01, streamIndex, 0x00])
        kdfInput.append(contentsOf: handshakeKey.prefix(16))
        kdfInput.append(contentsOf: [0x01, 0x00])

        let masterMAC = HMAC<SHA256>.authenticationCode(
            for: kdfInput,
            using: SymmetricKey(data: sharedSecret)
        )
        let masterBytes = Array(masterMAC)
        let derivedKeyBase = Array(masterBytes[0..<16])
        let derivedIVBase = Array(masterBytes[16..<32])

        self.keyBase = derivedKeyBase
        self.ivBase = derivedIVBase

        let initialGMAC = Self.deriveGMACKeyBytes(
            index: 0,
            baseKey: derivedKeyBase,
            ivBase: derivedIVBase
        )
        self.gmacBaseKey = initialGMAC
        self.currentGMACIndex = 0
        self.currentGMACKey = SymmetricKey(data: initialGMAC)

        var ref: CCCryptorRef?
        let status = derivedKeyBase.withUnsafeBytes { keyPtr in
            CCCryptorCreate(
                CCOperation(kCCEncrypt),
                CCAlgorithm(kCCAlgorithmAES),
                CCOptions(kCCOptionECBMode),
                keyPtr.baseAddress,
                kCCKeySizeAES128,
                nil,
                &ref
            )
        }
        guard status == kCCSuccess, let validRef = ref else {
            throw DualStreamError.cryptoFailure("Failed to create hardware AES-CTR handle (\(status))")
        }
        self.ecbCryptor = validRef
    }

    deinit {
        if let ref = ecbCryptor {
            CCCryptorRelease(ref)
        }
    }

    @inline(__always)
    internal static func addLittleEndianCounter(
        into dst: UnsafeMutablePointer<UInt8>,
        base: [UInt8],
        increment: UInt64
    ) {
        var carry = increment
        var i = 0
        repeat {
            let sum = UInt64(base[i]) &+ (carry & 0xFF)
            let fullSum = UInt64(base[i]) &+ carry
            _ = sum
            dst[i] = UInt8(truncatingIfNeeded: fullSum)
            carry = fullSum >> 8
            i += 1
        } while i < 16 && carry != 0

        while i < 16 {
            dst[i] = base[i]
            i += 1
        }
    }

    private static func deriveGMACKeyBytes(
        index: UInt64,
        baseKey: [UInt8],
        ivBase: [UInt8]
    ) -> [UInt8] {
        var seed = [UInt8](repeating: 0, count: 32)
        for i in 0..<16 { seed[i] = baseKey[i] }
        seed.withUnsafeMutableBufferPointer { ptr in
            addLittleEndianCounter(
                into: ptr.baseAddress! + 16,
                base: ivBase,
                increment: index &* gmacKeyRefreshIVStep
            )
        }
        let digest = Array(SHA256.hash(data: seed))
        var out = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 {
            out[i] = digest[i] ^ digest[i + 16]
        }
        return out
    }

    /// Zero-heap-allocation in-place AES-128-CTR encryption/decryption for UDP media/feedback packets.
    public func transformInPlace(
        keyPosition: UInt64,
        buffer: UnsafeMutableRawPointer,
        count: Int
    ) throws {
        if count <= 0 { return }
        let prePadding = Int(keyPosition & 0x0F)
        let alignedBlocksBytes = (prePadding + count + 15) & ~15
        let firstBlockOffset = (keyPosition - UInt64(prePadding)) >> 4

        var cryptStatus: CCCryptorStatus = CCCryptorStatus(kCCSuccess)

        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: alignedBlocksBytes) { scratch in
            guard let scratchBase = scratch.baseAddress else { return }

            let blockCount = alignedBlocksBytes >> 4
            for b in 0..<blockCount {
                Self.addLittleEndianCounter(
                    into: scratchBase + (b << 4),
                    base: ivBase,
                    increment: firstBlockOffset &+ UInt64(b)
                )
            }

            lock.lock()
            if let cryptor = ecbCryptor {
                var moved = 0
                cryptStatus = CCCryptorUpdate(
                    cryptor,
                    scratchBase,
                    alignedBlocksBytes,
                    scratchBase,
                    alignedBlocksBytes,
                    &moved
                )
            } else {
                cryptStatus = CCCryptorStatus(kCCParamError)
            }
            lock.unlock()

            guard cryptStatus == kCCSuccess else { return }

            let dst = buffer.assumingMemoryBound(to: UInt8.self)
            let ks = scratchBase + prePadding

            var idx = 0
            while idx + 8 <= count {
                let a = UnsafeRawPointer(dst + idx).loadUnaligned(as: UInt64.self)
                let b = UnsafeRawPointer(ks + idx).loadUnaligned(as: UInt64.self)
                UnsafeMutableRawPointer(dst + idx).storeBytes(of: a ^ b, as: UInt64.self)
                idx += 8
            }
            while idx < count {
                dst[idx] ^= ks[idx]
                idx += 1
            }
        }

        guard cryptStatus == kCCSuccess else {
            throw DualStreamError.cryptoFailure("Hardware AES-CTR keystream failed (\(cryptStatus))")
        }
    }

    public func transform(_ data: inout Data, keyPosition: UInt64) throws {
        let count = data.count
        if count == 0 { return }
        try data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                try transformInPlace(keyPosition: keyPosition, buffer: base, count: count)
            }
        }
    }

    /// Computes 4-byte AES-128-GMAC tag using a 16-byte little-endian counter IV.
    public func computeGMAC(
        keyPosition: UInt64,
        buffer: UnsafeRawPointer,
        count: Int,
        tagOut: UnsafeMutablePointer<UInt8>
    ) throws {
        // IV built on the stack (no heap array per packet).
        var ivTuple: (UInt64, UInt64) = (0, 0)
        let nonce: AES.GCM.Nonce = try withUnsafeMutableBytes(of: &ivTuple) { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            Self.addLittleEndianCounter(into: p, base: ivBase, increment: keyPosition >> 4)
            return try AES.GCM.Nonce(data: UnsafeRawBufferPointer(raw))
        }

        let targetKeyIndex = (keyPosition > 0 ? keyPosition - 1 : 0) / Self.gmacKeyRefreshStride
        let activeKey: SymmetricKey

        lock.lock()
        if targetKeyIndex == currentGMACIndex {
            activeKey = currentGMACKey
            lock.unlock()
        } else if targetKeyIndex > currentGMACIndex {
            let refreshed = Self.deriveGMACKeyBytes(
                index: targetKeyIndex,
                baseKey: gmacBaseKey,
                ivBase: ivBase
            )
            let sym = SymmetricKey(data: refreshed)
            currentGMACIndex = targetKeyIndex
            currentGMACKey = sym
            activeKey = sym
            lock.unlock()
        } else {
            lock.unlock()
            if targetKeyIndex == 0 {
                activeKey = SymmetricKey(data: gmacBaseKey)
            } else {
                let historical = Self.deriveGMACKeyBytes(
                    index: targetKeyIndex,
                    baseKey: gmacBaseKey,
                    ivBase: ivBase
                )
                activeKey = SymmetricKey(data: historical)
            }
        }

        let aad = UnsafeRawBufferPointer(start: buffer, count: count)
        let sealed = try AES.GCM.seal(Data(), using: activeKey, nonce: nonce, authenticating: aad)
        sealed.tag.withUnsafeBytes { tagRaw in
            for i in 0..<4 {
                tagOut[i] = tagRaw[i]
            }
        }
    }
}

// MARK: - secp256k1 ECDH Key Agreement + Handshake Signature Verification

public final class DSECDHKeyAgreement: Sendable {
    public static let secretLength = 32
    public static let privateKeyLength = 32
    public static let uncompressedPublicKeyLength = 65

    public let privateKey: Data
    public let localPublicKey: Data

    public init() throws {
        var priv = [UInt8](repeating: 0, count: Self.privateKeyLength)
        var pub = [UInt8](repeating: 0, count: Self.uncompressedPublicKeyLength)
        let rc = ds_secp256k1_generate_keypair(&priv, &pub)
        guard rc == 0 else {
            throw DualStreamError.cryptoFailure("Failed to generate secp256k1 keypair")
        }
        self.privateKey = Data(priv)
        self.localPublicKey = Data(pub)
    }

    public init(privateKey: Data) throws {
        guard privateKey.count == Self.privateKeyLength else {
            throw DualStreamError.cryptoFailure("Invalid secp256k1 private key length")
        }
        var pub = [UInt8](repeating: 0, count: Self.uncompressedPublicKeyLength)
        let rc = privateKey.withUnsafeBytes { privRaw -> Int32 in
            guard let p = privRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            return ds_secp256k1_public_from_private(p, &pub)
        }
        guard rc == 0 else {
            throw DualStreamError.cryptoFailure("Invalid secp256k1 scalar")
        }
        self.privateKey = privateKey
        self.localPublicKey = Data(pub)
    }

    /// Computes local HMAC-SHA256 signature over `localPublicKey` keyed by 16-byte `handshakeKey`.
    public func localPublicKeySignature(handshakeKey: Data) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(
            for: localPublicKey,
            using: SymmetricKey(data: handshakeKey.prefix(16))
        )
        return Data(mac)
    }

    /// Validates remote console's secp256k1 public key + HMAC-SHA256 signature and derives the 32-byte shared secret.
    public func deriveSharedSecret(
        remotePublicKey: Data,
        handshakeKey: Data,
        remoteSignature: Data
    ) throws -> Data {
        guard remotePublicKey.count == Self.uncompressedPublicKeyLength,
              handshakeKey.count >= 16,
              remoteSignature.count == 32 else {
            throw DualStreamError.cryptoFailure("Malformed remote ECDH parameters")
        }

        let isValidSig = HMAC<SHA256>.isValidAuthenticationCode(
            remoteSignature,
            authenticating: remotePublicKey,
            using: SymmetricKey(data: handshakeKey.prefix(16))
        )
        guard isValidSig else {
            throw DualStreamError.cryptoFailure("Remote ECDH HMAC signature mismatch")
        }

        var shared = [UInt8](repeating: 0, count: Self.secretLength)
        let rc = privateKey.withUnsafeBytes { privRaw -> Int32 in
            remotePublicKey.withUnsafeBytes { pubRaw -> Int32 in
                guard let privPtr = privRaw.bindMemory(to: UInt8.self).baseAddress,
                      let pubPtr = pubRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return ds_secp256k1_compute_shared_secret(privPtr, pubPtr, remotePublicKey.count, &shared)
            }
        }
        guard rc == 0 else {
            throw DualStreamError.cryptoFailure("secp256k1 point validation failed")
        }
        return Data(shared)
    }
}

// MARK: - PSN (Internet) Registration Cipher

extension DSHandshakeCipher {
    /// Registration cipher used when pairing over PSN instead of with a PIN
    /// (chiaki-ng `chiaki_rpcrypt_init_regist_psn` + `chiaki_rpcrypt_aeropause_psn`).
    /// The key mixes the firmware table with `customData1` encrypted by (data1, data2).
    /// Returns the cipher and the 16-byte token to embed in the request.
    static func psnRegistration(
        platform: DSConsolePlatform,
        seedVector: Data,
        key0Offset: Int,
        key1Offset: Int,
        customData1: Data,
        data1: Data,
        data2: Data
    ) throws -> (cipher: DSHandshakeCipher, token: Data) {
        guard seedVector.count >= 16, customData1.count >= 16, data1.count >= 16, data2.count >= 16,
              (0..<0x20).contains(key0Offset), (0..<0x20).contains(key1Offset) else {
            throw DualStreamError.cryptoFailure("Paramètres d'enregistrement PSN invalides")
        }
        let customCipher = try DSHandshakeCipher(platform: platform, cipherKey: Array(data1.prefix(16)), seedVector: Array(data2.prefix(16)))
        let encryptedCustom = Array(try customCipher.encrypt(counter: 0, data: customData1.prefix(16)))

        let mask0 = platform.isPS5 ? HandshakeKeyTables.ps5PairingMask0 : HandshakeKeyTables.ps4PairingMask0
        var key = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { key[i] = mask0[i * 0x20 + key0Offset] ^ encryptedCustom[i] }
        let seed = Array(seedVector.prefix(16))
        let cipher = try DSHandshakeCipher(platform: platform, cipherKey: key, seedVector: seed)

        let mask1 = platform.isPS5 ? HandshakeKeyTables.ps5SessionMask1 : HandshakeKeyTables.ps4SessionMask1
        let delta: UInt8 = platform.isPS5 ? 0x2B : UInt8(bitPattern: -0x29)
        var token = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 {
            token[i] = (seed[i] &- UInt8(i) &+ delta) ^ mask1[i * 0x20 + key1Offset]
        }
        return (cipher, Data(token))
    }
}
