import XCTest
@testable import Engine

/// The engine's messages ship in French (the source) and English; the app picks one with the user's languages.
final class LocalizationTests: XCTestCase {
    private func table(_ language: String) throws -> Bundle {
        // Some `swift build` toolchains (Xcode 26 on CI) copy the string catalog as it is instead of compiling it into
        // `.lproj` tables. Xcode compiles it when it builds the app, so there is nothing to check here then.
        if Bundle.module.path(forResource: language, ofType: "lproj") == nil,
           Bundle.module.url(forResource: "Localizable", withExtension: "xcstrings") != nil {
            throw XCTSkip("this toolchain does not compile Localizable.xcstrings into .lproj tables")
        }
        let path = try XCTUnwrap(Bundle.module.path(forResource: language, ofType: "lproj"), "\(language).lproj missing")
        return try XCTUnwrap(Bundle(path: path))
    }

    func testEnglishAndFrenchAreBundled() throws {
        let english = try table("en")
        let french = try table("fr")
        XCTAssertEqual(english.localizedString(forKey: "lecture seule", value: nil, table: nil), "read-only")
        XCTAssertEqual(french.localizedString(forKey: "lecture seule", value: nil, table: nil), "lecture seule")
        XCTAssertEqual(
            english.localizedString(forKey: "%lld documents concernés, au-delà du plafond du journal (%lld) : écriture refusée", value: nil, table: nil),
            "%lld documents affected, above the journal cap (%lld): write refused"
        )
    }

    /// A message without arguments is not a format: `%40` stays as written.
    func testPercentEscapesInAPlainMessageSurvive() throws {
        let english = try table("en")
        let key = "Identifiants illisibles : encode @ en %40 et : en %3A."
        XCTAssertEqual(english.localizedString(forKey: key, value: nil, table: nil), "Unreadable credentials: encode @ as %40 and : as %3A.")
    }
}
