import XCTest
@testable import Engine

final class SSHPathsTests: XCTestCase {
    private let home = "/Users/alice"

    func testExpandUsesTheGivenHome() {
        XCTAssertEqual(SSHPaths.expand("~/.ssh/id_demo", home: home), "/Users/alice/.ssh/id_demo")
        XCTAssertEqual(SSHPaths.expand("~", home: home), "/Users/alice")
        XCTAssertEqual(SSHPaths.expand("/etc/key", home: home), "/etc/key")
        XCTAssertEqual(SSHPaths.expand("~other/key", home: home), "~other/key")
        XCTAssertEqual(SSHPaths.directory(home: home), "/Users/alice/.ssh")
    }

    func testRealHomeIsNotTheSandboxContainer() {
        XCTAssertTrue(SSHPaths.realHome.hasPrefix("/"))
        XCTAssertFalse(SSHPaths.realHome.contains("/Library/Containers/"))
    }

    func testIsInside() {
        let ssh = "/Users/alice/.ssh"
        XCTAssertTrue(SSHPaths.isInside("/Users/alice/.ssh/id_ed25519", directory: ssh))
        XCTAssertTrue(SSHPaths.isInside("/Users/alice/.ssh", directory: ssh))
        XCTAssertTrue(SSHPaths.isInside("/Users/alice/.ssh/../.ssh/config", directory: ssh))
        XCTAssertFalse(SSHPaths.isInside("/Users/alice/.ssh2/id", directory: ssh))
        XCTAssertFalse(SSHPaths.isInside("/Users/alice/.ssh/../Documents/key", directory: ssh))
        XCTAssertFalse(SSHPaths.isInside("/Users/alice/key", directory: ssh))
    }

    func testKeyAccessPrefersTheKeyBookmark() {
        let folder = "/Users/alice/.ssh"
        XCTAssertEqual(
            SSHPaths.keyAccess("~/.ssh/id_demo", hasKeyBookmark: true, grantedFolder: folder, home: home), .bookmark
        )
        XCTAssertEqual(
            SSHPaths.keyAccess("~/.ssh/id_demo", hasKeyBookmark: false, grantedFolder: folder, home: home), .folder
        )
        XCTAssertEqual(
            SSHPaths.keyAccess("/Users/alice/.ssh/id_demo", hasKeyBookmark: false, grantedFolder: folder, home: home), .folder
        )
    }

    func testKeyAccessOutsideTheGrantedFolder() {
        let folder = "/Users/alice/.ssh"
        XCTAssertEqual(
            SSHPaths.keyAccess("~/keys/id_demo", hasKeyBookmark: false, grantedFolder: folder, home: home), .none
        )
        XCTAssertEqual(SSHPaths.keyAccess("~/.ssh/id_demo", hasKeyBookmark: false, grantedFolder: nil, home: home), .none)
        XCTAssertEqual(
            SSHPaths.keyAccess("~/keys/id_demo", hasKeyBookmark: false, grantedFolder: home, home: home), .folder
        )
    }

    func testLooksLikeSSHFolder() {
        XCTAssertTrue(SSHPaths.looksLikeSSHFolder("/Users/alice/.ssh", entries: []))
        XCTAssertTrue(SSHPaths.looksLikeSSHFolder("/tmp/backup", entries: ["config", "known_hosts"]))
        XCTAssertTrue(SSHPaths.looksLikeSSHFolder("/tmp/backup", entries: ["id_ed25519", "id_ed25519.pub"]))
        XCTAssertFalse(SSHPaths.looksLikeSSHFolder("/Users/alice/Documents", entries: ["notes.txt"]))
    }
}
