import XCTest
@testable import Engine

final class ConnectionURITests: XCTestCase {
    func testStripsCredentialsAndKeepsTheRest() throws {
        let parsed = try ConnectionURI.parse(
            "mongodb+srv://admin:s3cret@cluster0.ab1cd.mongodb.net/shop?authSource=admin&tls=true&replicaSet=rs0&readPreference=secondary"
        )
        XCTAssertEqual(parsed.user, "admin")
        XCTAssertEqual(parsed.password, "s3cret")
        XCTAssertEqual(
            parsed.uri,
            "mongodb+srv://cluster0.ab1cd.mongodb.net/shop?authSource=admin&tls=true&replicaSet=rs0&readPreference=secondary"
        )
    }

    func testDecodesUserAndPassword() throws {
        let parsed = try ConnectionURI.parse("mongodb://j%40doe%3Ax:p%40ss%3Aw%2Fo%25rd@h1:27017,h2:27018/?replicaSet=rs")
        XCTAssertEqual(parsed.user, "j@doe:x")
        XCTAssertEqual(parsed.password, "p@ss:w/o%rd")
        XCTAssertEqual(parsed.uri, "mongodb://h1:27017,h2:27018/?replicaSet=rs")
    }

    func testKeepsPlusAndUnencodedAtSign() throws {
        let parsed = try ConnectionURI.parse("mongodb://me:a+b@c@host")
        XCTAssertEqual(parsed.user, "me")
        XCTAssertEqual(parsed.password, "a+b@c")
        XCTAssertEqual(parsed.uri, "mongodb://host")
    }

    func testAtSignInOptionsIsNotUserInfo() throws {
        let parsed = try ConnectionURI.parse("mongodb://host/db?appname=me@work")
        XCTAssertNil(parsed.user)
        XCTAssertNil(parsed.password)
        XCTAssertEqual(parsed.uri, "mongodb://host/db?appname=me@work")
    }

    func testUserWithoutPassword() throws {
        let parsed = try ConnectionURI.parse("  mongodb://reader@host/db\n")
        XCTAssertEqual(parsed.user, "reader")
        XCTAssertNil(parsed.password)
        XCTAssertEqual(parsed.uri, "mongodb://host/db")
    }

    func testEmptyPassword() throws {
        let parsed = try ConnectionURI.parse("mongodb://reader:@host")
        XCTAssertEqual(parsed.user, "reader")
        XCTAssertEqual(parsed.password, "")
    }

    func testWithoutCredentialsIsUnchanged() throws {
        let parsed = try ConnectionURI.parse("mongodb://127.0.0.1:27017")
        XCTAssertEqual(parsed, ConnectionURI(uri: "mongodb://127.0.0.1:27017", user: nil, password: nil))
    }

    func testRefusesWhatIsNotAMongoURI() {
        for text in ["", "localhost:27017", "http://host", "mongodb:/host"] {
            XCTAssertThrowsError(try ConnectionURI.parse(text), text) {
                XCTAssertEqual($0.localizedDescription, "L’URI doit commencer par mongodb:// ou mongodb+srv://.")
            }
        }
    }

    func testRefusesAMissingHost() {
        for text in ["mongodb://", "mongodb://u:p@", "mongodb:///db", "mongodb+srv://?tls=true", "mongodb://u:p@/db"] {
            XCTAssertThrowsError(try ConnectionURI.parse(text), text) {
                XCTAssertEqual($0.localizedDescription, "L’URI ne contient aucun hôte.")
            }
        }
    }

    func testRefusesBadPercentEncoding() {
        for text in ["mongodb://us%er:p@host", "mongodb://u:p%zz@host"] {
            XCTAssertThrowsError(try ConnectionURI.parse(text), text) {
                XCTAssertEqual($0.localizedDescription, "Identifiants illisibles : encode @ en %40 et : en %3A.")
            }
        }
    }

    // MARK: - mongodb+srv TXT record

    func testAuthSourceFromTXT() {
        XCTAssertEqual(SwiftEngine.authSource(fromTXT: ["authSource=admin&replicaSet=atlas-x-shard-0"]), "admin")
        XCTAssertEqual(SwiftEngine.authSource(fromTXT: ["replicaSet=rs", "AUTHSOURCE=my%24db"]), "my$db")
        XCTAssertNil(SwiftEngine.authSource(fromTXT: ["replicaSet=rs", "authSource="]))
        XCTAssertNil(SwiftEngine.authSource(fromTXT: []))
    }
}
