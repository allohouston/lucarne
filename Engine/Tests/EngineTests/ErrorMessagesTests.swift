import BSON
import Citadel
import MongoClient
import NIOCore
import XCTest
@testable import Engine

final class ErrorMessagesTests: XCTestCase {
    func testPreservesEngineSpecificMessages() {
        XCTAssertEqual(
            ErrorMessages.shortMessage(for: SwiftEngineError.failure("passphrase incorrecte")),
            "passphrase incorrecte"
        )
        XCTAssertEqual(
            ErrorMessages.shortMessage(for: SwiftEngineError.failure("passphrase requise")),
            "passphrase requise"
        )
        let unreadable = "clé SSH illisible : seules les clés RSA et ed25519 sont prises en charge"
        XCTAssertEqual(ErrorMessages.shortMessage(for: SwiftEngineError.failure(unreadable)), unreadable)
        XCTAssertEqual(
            ErrorMessages.shortMessage(for: SwiftEngineError.failure("le tunnel ne gère pas TLS")),
            "le tunnel ne gère pas TLS"
        )
        let changed = SwiftEngineError.hostKeyChanged("Clé d’hôte SSH modifiée pour host:22.")
        XCTAssertEqual(ErrorMessages.shortMessage(for: changed), changed.errorDescription)
    }

    func testMongoAuthenticationAndTimeout() {
        XCTAssertEqual(
            ErrorMessages.shortMessage(for: MongoError(.authenticationFailure, reason: .scramFailure)),
            "Authentification MongoDB refusée."
        )
        XCTAssertEqual(
            ErrorMessages.shortMessage(for: MongoError(.queryTimeout, reason: nil)),
            "Délai de connexion dépassé."
        )
    }

    func testMongoHostUnreachable() {
        XCTAssertEqual(
            ErrorMessages.shortMessage(for: MongoError(.cannotConnect, reason: .noAvailableHosts)),
            "Hôte injoignable."
        )
    }

    func testMongoNamespaceNotFound() throws {
        var document = Document()
        document["ok"] = 0
        document["errmsg"] = "ns not found"
        document["code"] = 26
        document["codeName"] = "NamespaceNotFound"
        let reply = try BSONDecoder().decode(MongoGenericErrorReply.self, from: document)
        XCTAssertEqual(ErrorMessages.shortMessage(for: reply), "Base ou collection introuvable.")
    }

    func testSSHAuthenticationAndNetwork() {
        XCTAssertEqual(
            ErrorMessages.shortMessage(for: SSHClientError.allAuthenticationOptionsFailed),
            "Authentification SSH refusée."
        )
        XCTAssertEqual(
            ErrorMessages.shortMessage(for: SocketAddressError.failedToParseIPString("not-an-ip")),
            "Hôte injoignable."
        )
        XCTAssertEqual(
            ErrorMessages.shortMessage(for: ChannelError.connectTimeout(.seconds(4))),
            "Délai de connexion dépassé."
        )
    }
}
