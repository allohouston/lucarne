import Crypto
import Foundation
import Testing
@testable import Engine

struct OpenSSHKnownHostsTests {
    let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
    let other = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    var fingerprint: String { try! SSHHostKeyVerifier.fingerprint(openSSHPublicKey: key) }

    @Test func plainHostOnDefaultPort() {
        let file = "example.com,10.0.0.1 \(key)\n"
        #expect(OpenSSHKnownHosts.trusts(file, host: "10.0.0.1", port: 22, fingerprint: fingerprint))
        #expect(OpenSSHKnownHosts.trusts(file, host: "Example.com", port: 22, fingerprint: fingerprint))
        #expect(!OpenSSHKnownHosts.trusts(file, host: "example.com", port: 2222, fingerprint: fingerprint))
        #expect(!OpenSSHKnownHosts.trusts(file, host: "other.com", port: 22, fingerprint: fingerprint))
    }

    @Test func bracketedPort() {
        let file = "[example.com]:2222 \(key)\n"
        #expect(OpenSSHKnownHosts.trusts(file, host: "example.com", port: 2222, fingerprint: fingerprint))
        #expect(!OpenSSHKnownHosts.trusts(file, host: "example.com", port: 22, fingerprint: fingerprint))
    }

    @Test func otherKeyIsNotTrusted() {
        let file = "example.com \(other)\n"
        #expect(!OpenSSHKnownHosts.trusts(file, host: "example.com", port: 22, fingerprint: fingerprint))
    }

    @Test func hashedHost() {
        let salt = Data((0..<20).map { UInt8($0) })
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data("203.0.113.10".utf8), using: SymmetricKey(data: salt))
        let file = "|1|\(salt.base64EncodedString())|\(Data(mac).base64EncodedString()) \(key)\n"
        #expect(OpenSSHKnownHosts.trusts(file, host: "203.0.113.10", port: 22, fingerprint: fingerprint))
        #expect(!OpenSSHKnownHosts.trusts(file, host: "203.0.113.11", port: 22, fingerprint: fingerprint))
    }

    @Test func wildcardsAndNegation() {
        let file = "*.example.com,!bad.example.com \(key)\n"
        #expect(OpenSSHKnownHosts.trusts(file, host: "db.example.com", port: 22, fingerprint: fingerprint))
        #expect(!OpenSSHKnownHosts.trusts(file, host: "bad.example.com", port: 22, fingerprint: fingerprint))
    }

    @Test func revokedWinsAndCommentsAreSkipped() {
        let file = "# comment\nexample.com \(key)\n@revoked example.com \(key)\n@cert-authority * \(key)\n"
        #expect(!OpenSSHKnownHosts.trusts(file, host: "example.com", port: 22, fingerprint: fingerprint))
    }
}
