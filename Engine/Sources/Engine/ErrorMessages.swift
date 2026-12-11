import BSON
import Citadel
import Foundation
import MongoClient
import NIOCore
import NIOPosix

/// Turns MongoKitten, NIO, and Citadel errors into short French phrases for the app.
public enum ErrorMessages {
    /// MongoDB refused the login (not SSH): the error reads « Authentification MongoDB refusée. ».
    static func isMongoAuthenticationFailure(_ error: Error) -> Bool {
        shortMessage(for: error) == String(localized: "Authentification MongoDB refusée.", bundle: .module)
    }

    /// A connection refused for its credentials: MongoDB or SSH refused the login, or the MongoDB password was never
    /// sent. The app shows these in a dialog rather than in the status line.
    public static func isCredentialRefusal(_ message: String) -> Bool {
        [
            String(localized: "Authentification MongoDB refusée.", bundle: .module),
            String(localized: "Authentification SSH refusée.", bundle: .module),
            missingPassword,
        ].contains(message)
    }

    /// A MongoDB user was given without its password (not in the keychain, never typed).
    public static var missingPassword: String {
        String(
            localized: "Aucun mot de passe MongoDB n’a été envoyé : il est introuvable dans le trousseau ou n’a jamais été saisi. Saisissez-le dans la fiche de la connexion.",
            bundle: .module
        )
    }

    public static func shortMessage(for error: Error) -> String {
        if let error = error as? SwiftEngineError {
            return error.errorDescription ?? String(describing: error)
        }

        if let reply = error as? MongoGenericErrorReply {
            return message(for: reply)
        }
        // A reply the driver could not read as an error (a refused login, for one) keeps its document.
        if let error = error as? MongoServerError,
           let reply = try? BSONDecoder().decode(MongoGenericErrorReply.self, from: error.document)
        {
            return message(for: reply)
        }
        if let error = error as? MongoError {
            return message(for: error)
        }
        if error is MongoAuthenticationError {
            return String(localized: "Authentification MongoDB refusée.", bundle: .module)
        }

        switch error {
        case SSHClientError.allAuthenticationOptionsFailed, is AuthenticationFailed:
            return String(localized: "Authentification SSH refusée.", bundle: .module)
        case is NIOConnectionError, is SocketAddressError, is IOError:
            return String(localized: "Hôte injoignable.", bundle: .module)
        case ChannelError.connectTimeout:
            return String(localized: "Délai de connexion dépassé.", bundle: .module)
        default:
            break
        }

        if let localized = error as? LocalizedError, let description = localized.errorDescription, !description.isEmpty {
            return description
        }
        return String(describing: error)
    }

    private static func message(for reply: MongoGenericErrorReply) -> String {
        if reply.code == 26 || reply.codeName == "NamespaceNotFound" {
            return String(localized: "Base ou collection introuvable.", bundle: .module)
        }
        if reply.code == 13 || reply.code == 18 || reply.codeName == "Unauthorized"
            || reply.codeName == "AuthenticationFailed"
        {
            return String(localized: "Authentification MongoDB refusée.", bundle: .module)
        }
        let text = reply.errorMessage?.lowercased() ?? ""
        if text.contains("ns not found") || text.contains("namespace") {
            return String(localized: "Base ou collection introuvable.", bundle: .module)
        }
        if text.contains("auth") || text.contains("credential") || text.contains("user") {
            return String(localized: "Authentification MongoDB refusée.", bundle: .module)
        }
        if let message = reply.errorMessage, !message.isEmpty {
            return message
        }
        return String(localized: "La requête MongoDB a échoué.", bundle: .module)
    }

    private static func message(for error: MongoError) -> String {
        switch error.kind {
        case .authenticationFailure:
            return String(localized: "Authentification MongoDB refusée.", bundle: .module)
        case .queryTimeout:
            return String(localized: "Délai de connexion dépassé.", bundle: .module)
        case .cannotConnect:
            switch error.reason {
            case .noAvailableHosts, .handshakeFailed, .noHostSpecified:
                return String(localized: "Hôte injoignable.", bundle: .module)
            default:
                return String(localized: "Impossible de se connecter à MongoDB.", bundle: .module)
            }
        default:
            break
        }
        return String(describing: error)
    }
}
