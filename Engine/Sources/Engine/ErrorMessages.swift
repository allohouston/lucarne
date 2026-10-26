import BSON
import Citadel
import Foundation
import MongoClient
import NIOCore
import NIOPosix

/// Turns MongoKitten, NIO, and Citadel errors into short French phrases for the app.
public enum ErrorMessages {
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
            return L("Authentification MongoDB refusée.")
        }

        switch error {
        case SSHClientError.allAuthenticationOptionsFailed, is AuthenticationFailed:
            return L("Authentification SSH refusée.")
        case is NIOConnectionError, is SocketAddressError, is IOError:
            return L("Hôte injoignable.")
        case ChannelError.connectTimeout:
            return L("Délai de connexion dépassé.")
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
            return L("Base ou collection introuvable.")
        }
        if reply.code == 13 || reply.code == 18 || reply.codeName == "Unauthorized"
            || reply.codeName == "AuthenticationFailed"
        {
            return L("Authentification MongoDB refusée.")
        }
        let text = reply.errorMessage?.lowercased() ?? ""
        if text.contains("ns not found") || text.contains("namespace") {
            return L("Base ou collection introuvable.")
        }
        if text.contains("auth") || text.contains("credential") || text.contains("user") {
            return L("Authentification MongoDB refusée.")
        }
        if let message = reply.errorMessage, !message.isEmpty {
            return message
        }
        return L("La requête MongoDB a échoué.")
    }

    private static func message(for error: MongoError) -> String {
        switch error.kind {
        case .authenticationFailure:
            return L("Authentification MongoDB refusée.")
        case .queryTimeout:
            return L("Délai de connexion dépassé.")
        case .cannotConnect:
            switch error.reason {
            case .noAvailableHosts, .handshakeFailed, .noHostSpecified:
                return L("Hôte injoignable.")
            default:
                return L("Impossible de se connecter à MongoDB.")
            }
        default:
            break
        }
        return String(describing: error)
    }

    private static func L(_ defaultValue: String) -> String {
        String(localized: String.LocalizationValue(defaultValue), locale: Locale(identifier: "fr"))
    }
}
