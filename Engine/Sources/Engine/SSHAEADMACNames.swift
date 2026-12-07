import NIOCore
import NIOSSH

/// Offers MAC names that AES-GCM never uses, so that hardened servers accept the handshake.
///
/// With AES-GCM (the only ciphers enabled, both AEAD) the MAC negotiated is ignored: OpenSSH skips it, and NIOSSH's
/// GCM schemes accept any. NIOSSH still requires a MAC name common to both sides and, having no MAC scheme, offers
/// only "hmac-sha2-256". A server that allows only encrypt-then-MAC MACs (`hmac-sha2-512-etm@openssh.com`, …), as
/// hardened configurations do, then fails with `NIOSSHError.keyExchangeNegotiationFailure`.
///
/// This scheme only adds those names to the offer. Its cipher name is one no server supports, so it is never
/// negotiated, and a MAC negotiated through it is never applied: NIOSSH picks the scheme whose cipher was
/// negotiated, and the GCM schemes declare no MAC. If a non-AEAD cipher were enabled one day, a MAC it does not
/// implement would make the handshake fail, not run without a MAC.
final class SSHAEADMACNames: NIOSSHTransportProtection {
    static let cipherName = "lucarne-aead-mac-names@getlucarne.app"
    /// The plain names first, then the encrypt-then-MAC ones.
    static let macNames = [
        "hmac-sha2-256", "hmac-sha2-512",
        "hmac-sha2-256-etm@openssh.com", "hmac-sha2-512-etm@openssh.com", "umac-128-etm@openssh.com",
    ]
    static let cipherBlockSize = 16

    static func keySizes(forMac mac: String?) throws -> ExpectedKeySizes {
        throw Unusable()
    }

    var macBytes: Int { 0 }

    init(initialKeys: NIOSSHSessionKeys, mac: String?) throws {
        throw Unusable()
    }

    func updateKeys(_ newKeys: NIOSSHSessionKeys) throws {
        throw Unusable()
    }

    func decryptFirstBlock(_ source: inout ByteBuffer) throws {
        throw Unusable()
    }

    func decryptAndVerifyRemainingPacket(_ source: inout ByteBuffer, sequenceNumber: UInt32) throws -> ByteBuffer {
        throw Unusable()
    }

    func encryptPacket(_ packet: NIOSSHEncryptablePayload, to outboundBuffer: inout ByteBuffer, sequenceNumber: UInt32) throws {
        throw Unusable()
    }

    private struct Unusable: Error {}
}
