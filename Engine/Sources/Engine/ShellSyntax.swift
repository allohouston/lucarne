import Foundation

public enum ShellSyntax {
    public enum Error: Swift.Error, Equatable {
        case notImplemented
    }

    public static func parse(_ text: String) throws -> [String: Any] {
        throw Error.notImplemented
    }
}
