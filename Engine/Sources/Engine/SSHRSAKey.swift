import CCryptoBoringSSL
import Citadel
import Crypto
import Foundation
import NIOCore
import NIOSSH

/// An RSA private key that signs SSH authentication requests with SHA-2 (RFC 8332).
///
/// Citadel 0.12.1 reads RSA keys only in the OpenSSH format and signs only with SHA-1 (`ssh-rsa`),
/// which OpenSSH 8.8 and later refuse. This key reads the OpenSSH, PEM (PKCS#1) and PKCS#8 formats,
/// encrypted or not, and signs with BoringSSL. Immutable once read, so it can sign from any thread.
final class SSHRSAKey: @unchecked Sendable {
    /// RSA_* from BoringSSL, owned.
    private let rsa: OpaquePointer
    /// The public exponent and the modulus, as SSH mpints (RFC 4251).
    let publicKeyBody: [UInt8]

    private init(rsa: OpaquePointer) {
        self.rsa = rsa
        var body = [UInt8]()
        for number in [CCryptoBoringSSL_RSA_get0_e(rsa)!, CCryptoBoringSSL_RSA_get0_n(rsa)!] {
            var bytes = [UInt8](repeating: 0, count: Int(CCryptoBoringSSL_BN_num_bytes(number)))
            CCryptoBoringSSL_BN_bn2bin(number, &bytes)
            if let first = bytes.first, first & 0x80 != 0 { bytes.insert(0, at: 0) }
            body += Self.sshString(bytes)
        }
        publicKeyBody = body
    }

    deinit {
        CCryptoBoringSSL_RSA_free(rsa)
    }

    static func sshString(_ bytes: some Collection<UInt8>) -> [UInt8] {
        withUnsafeBytes(of: UInt32(bytes.count).bigEndian, Array.init) + bytes
    }

    // MARK: - Reading

    /// A PEM key (`BEGIN RSA PRIVATE KEY`, `BEGIN PRIVATE KEY` or `BEGIN ENCRYPTED PRIVATE KEY`).
    /// Returns nil when the key decodes but is not RSA.
    static func pem(_ text: String, passphrase: String?) throws -> SSHRSAKey? {
        CCryptoBoringSSL_ERR_clear_error()
        defer { CCryptoBoringSSL_ERR_clear_error() }
        let bytes = Array(text.utf8)
        let key: OpaquePointer? = bytes.withUnsafeBytes { buffer in
            guard let bio = CCryptoBoringSSL_BIO_new_mem_buf(buffer.baseAddress, buffer.count) else { return nil }
            defer { CCryptoBoringSSL_BIO_free(bio) }
            // With no callback, BoringSSL reads the passphrase from `userdata` as a C string; no passphrase fails an encrypted key.
            guard let passphrase, !passphrase.isEmpty else {
                return CCryptoBoringSSL_PEM_read_bio_PrivateKey(bio, nil, nil, nil)
            }
            return passphrase.withCString { CCryptoBoringSSL_PEM_read_bio_PrivateKey(bio, nil, nil, UnsafeMutableRawPointer(mutating: $0)) }
        }
        guard let key else {
            if text.contains("ENCRYPTED") {
                throw SwiftEngineError.failure(
                    String(localized: (passphrase ?? "").isEmpty ? "passphrase requise" : "passphrase incorrecte", bundle: .module)
                )
            }
            throw SwiftEngineError.failure(String(localized: "clé SSH illisible", bundle: .module))
        }
        defer { CCryptoBoringSSL_EVP_PKEY_free(key) }
        guard let rsa = CCryptoBoringSSL_EVP_PKEY_get1_RSA(key) else { return nil }
        return SSHRSAKey(rsa: rsa)
    }

    /// An OpenSSH key (`BEGIN OPENSSH PRIVATE KEY`) of type `ssh-rsa`, which Citadel decodes and decrypts.
    static func openSSH(_ key: Insecure.RSA.PrivateKey) throws -> SSHRSAKey {
        // Citadel keeps the private exponent internal; the modulus and the exponent come from the public key.
        guard let d = Mirror(reflecting: key).children.first(where: { $0.label == "privateExponent" })?.value
                as? UnsafeMutablePointer<BIGNUM>,
              let publicKey = key.publicKey as? Insecure.RSA.PublicKey else {
            throw SwiftEngineError.failure(String(localized: "clé SSH illisible", bundle: .module))
        }
        var buffer = ByteBuffer(data: publicKey.rawRepresentation)
        guard let e = readBignum(&buffer), let n = readBignum(&buffer) else {
            throw SwiftEngineError.failure(String(localized: "clé SSH illisible", bundle: .module))
        }
        defer {
            CCryptoBoringSSL_BN_free(e)
            CCryptoBoringSSL_BN_free(n)
        }
        // The key comes without p and q: BoringSSL then signs with d alone.
        guard let rsa = CCryptoBoringSSL_RSA_new_private_key_no_crt(n, e, d) else {
            throw SwiftEngineError.failure(String(localized: "clé SSH illisible", bundle: .module))
        }
        return SSHRSAKey(rsa: rsa)
    }

    private static func readBignum(_ buffer: inout ByteBuffer) -> UnsafeMutablePointer<BIGNUM>? {
        guard let length = buffer.readInteger(as: UInt32.self), let bytes = buffer.readBytes(length: Int(length)) else {
            return nil
        }
        return CCryptoBoringSSL_BN_bin2bn(bytes, bytes.count, nil)
    }

    // MARK: - Signing

    /// RFC 8332. Citadel sends a single offer per connection: rsa-sha2-256 is the one that OpenSSH 7.2+
    /// and Dropbear 2020.79+ both accept (Dropbear does not know rsa-sha2-512).
    static let algorithm = "rsa-sha2-256"

    func signature(for data: some DataProtocol) throws -> [UInt8] {
        let message = Array(data)
        var digest = [UInt8](repeating: 0, count: Int(SHA256_DIGEST_LENGTH))
        CCryptoBoringSSL_SHA256(message, message.count, &digest)
        var signature = [UInt8](repeating: 0, count: Int(CCryptoBoringSSL_RSA_size(rsa)))
        var length: UInt32 = 0
        guard CCryptoBoringSSL_RSA_sign(NID_sha256, digest, digest.count, &signature, &length, rsa) == 1 else {
            CCryptoBoringSSL_ERR_clear_error()
            throw SwiftEngineError.failure(String(localized: "clé SSH illisible", bundle: .module))
        }
        return Array(signature.prefix(Int(length)))
    }

    func authentication(user: String) -> SSHAuthenticationMethod {
        let key = NIOSSHPrivateKey(custom: SSHRSAPrivateKey(key: self))
        return .custom(SSHRSAAuthentication(user: user, key: key))
    }
}

// MARK: - NIOSSH custom keys

struct SSHRSAPrivateKey: NIOSSHPrivateKeyProtocol {
    static var keyPrefix: String { SSHRSAKey.algorithm }
    let key: SSHRSAKey

    var publicKey: NIOSSHPublicKeyProtocol { SSHRSAPublicKey(key: key) }

    func signature<D: DataProtocol>(for data: D) throws -> NIOSSHSignatureProtocol {
        SSHRSASignature(rawRepresentation: Data(try key.signature(for: data)))
    }
}

struct SSHRSAPublicKey: NIOSSHPublicKeyProtocol {
    /// NIOSSH writes this prefix both as the algorithm name of the request and at the head of the key blob.
    static var publicKeyPrefix: String { SSHRSAKey.algorithm }
    let key: SSHRSAKey

    var rawRepresentation: Data { Data(key.publicKeyBody) }

    func isValidSignature<D: DataProtocol>(_ signature: NIOSSHSignatureProtocol, for data: D) -> Bool {
        false
    }

    /// RFC 8332: the algorithm name is rsa-sha2-256, but the key blob still starts with ssh-rsa.
    /// NIOSSH has just written the prefix in front of the blob: step back over it and write ssh-rsa instead.
    /// The returned count is relative to where NIOSSH believes the body starts.
    func write(to buffer: inout ByteBuffer) -> Int {
        let prefix = 4 + Self.publicKeyPrefix.utf8.count
        buffer.moveWriterIndex(to: buffer.writerIndex - prefix)
        return buffer.writeBytes(SSHRSAKey.sshString(Array("ssh-rsa".utf8)) + key.publicKeyBody) - prefix
    }

    static func read(from buffer: inout ByteBuffer) throws -> Self {
        throw SwiftEngineError.failure(String(localized: "clé SSH illisible", bundle: .module))
    }
}

struct SSHRSASignature: NIOSSHSignatureProtocol {
    static var signaturePrefix: String { SSHRSAKey.algorithm }
    let rawRepresentation: Data

    func write(to buffer: inout ByteBuffer) -> Int {
        buffer.writeBytes(SSHRSAKey.sshString(Array(rawRepresentation)))
    }

    static func read(from buffer: inout ByteBuffer) throws -> Self {
        guard let length = buffer.readInteger(as: UInt32.self), let bytes = buffer.readBytes(length: Int(length)) else {
            throw SwiftEngineError.failure(String(localized: "clé SSH illisible", bundle: .module))
        }
        return Self(rawRepresentation: Data(bytes))
    }
}

/// Offers the key once; Citadel then reports a refusal as `allAuthenticationOptionsFailed`.
final class SSHRSAAuthentication: NIOSSHClientUserAuthenticationDelegate {
    private let user: String
    private let key: NIOSSHPrivateKey
    private var offered = false

    init(user: String, key: NIOSSHPrivateKey) {
        self.user = user
        self.key = key
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard availableMethods.contains(.publicKey), !offered else {
            nextChallengePromise.fail(SSHClientError.allAuthenticationOptionsFailed)
            return
        }
        offered = true
        nextChallengePromise.succeed(
            NIOSSHUserAuthenticationOffer(username: user, serviceName: "", offer: .privateKey(.init(privateKey: key)))
        )
    }
}
