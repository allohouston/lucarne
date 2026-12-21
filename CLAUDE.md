# Lucarne – guide for agents

Lucarne is a native macOS client for MongoDB, published by ALLOHOUSTON on the Mac App Store (TestFlight beta today) and as a notarized `.dmg`. **This repository is meant to be public**: read "Public repository rules" before adding anything.

## Layout

- `App/`: the macOS app, AppKit, no SwiftUI windows. `App/Lucarne.xcodeproj`, scheme **Lucarne**.
  - `MainWindow.swift` (main window, query bar, writes), `ResultsTable.swift`, `Sidebar.swift`, `TabStrip.swift`, `Workbench.swift`.
  - `ConnectionSheet.swift`, `ConnectionStore.swift` (connections, Keychain), `ConnectionImport.swift` (Studio 3T, Compass, URI lists).
  - `Console.swift` and `MongoShell.swift`: the mongosh-like console, run in JavaScriptCore.
  - `Export.swift`, `Import.swift`, `CollectionTransfer.swift` (copy and paste of collections, Operations panel), `WriteHistory.swift` (the restorable journal).
  - `Engine.swift`: the bridge to the engine. The app calls it with method names such as `documents.updateMany`.
  - `Localizable.xcstrings`: **the source language is French**, English is a translation. Every user-facing string goes through `String(localized:)` with the French text as key, and needs its English translation in the catalog.
- `Engine/`: Swift package, the MongoDB and SSH engine (MongoKitten, Citadel, SwiftNIO). `SwiftEngine.swift` holds the operations; `SSHTunnel.swift`, `SSHRSAKey.swift`, `EJSON.swift`, `MongoQueryText.swift` (shell syntax), `Journal.swift`.
- `site/`: the static site getlucarne.app (English with a French section on each page, plus `site/fr/`).
- `docs/`: App Store listing (`store-listing.md`) and the ANSSI cryptography declaration documents (`docs/anssi/`).
- `scripts/`: `install-local.sh` (local Release in /Applications), `release.sh` (Developer ID `.dmg` or `--appstore` upload to TestFlight), `github-release.sh` (tag and GitHub release, called by `release.sh`), icon, DMG and license generators.

## Build and test

- App: build the **Lucarne** scheme in Xcode, or `xcodebuild -project App/Lucarne.xcodeproj -scheme Lucarne build`. Debug signs with a local self-signed identity, "MongoExplorer Local"; without it, change the signing to "Sign to Run Locally".
- Engine: `cd Engine && swift test`. Tests that need a server skip themselves unless these are set: `MONGO_TEST_URI`, `MONGO_TEST_TLS_URI`, `MONGO_TEST_CA_FILE`, `SSH_TEST_HOST`, `SSH_TEST_KEY`, `SSH_TEST_PASSPHRASE`, `SSH_TEST_MONGO_URI`, `SSH_TEST_JUMP`.
- Check a change in the real app, through the user's path, before saying it works. UI probes must not steal focus from the user: no `activate`, windows behind.

## Releases

- Version: `MARKETING_VERSION` in `App/Lucarne.xcodeproj/project.pbxproj`. Build number: UTC date and time, set by `release.sh`.
- Before any release: bump the version and add its section to `CHANGELOG.md` (English, user-visible changes only). `github-release.sh` uses that section as the release notes.
- **Never upload to TestFlight or the App Store unless the maintainer asks.**
- Branches: work happens on feature branches (`feat/…`, `fix/…`) merged into `main` through pull requests. A build for testers comes from `release/<version>`, created from `main` with the version bumped and the changelog written; `release.sh` refuses any other branch (`--any-branch` for a local trial, which skips the GitHub release). The release branch is merged back into `main` by a pull request once the beta is validated.
- Milestones: each release has a GitHub milestone named after its version (`1.2.0`). Link every pull request to the milestone of the release it will ship in (`gh pr edit <n> --milestone <version>`); create the next version's milestone if it does not exist. Close the milestone once the release is published.
- Signing needs `TEAM_ID` and, for the `.dmg`, `NOTARY_PROFILE` in the environment. No certificate, key or password goes in the repository.

## Conventions

- Code, comments, commit messages: English. Commits follow Conventional Commits (`.cursor/rules/commits.mdc`). Existing French history stays as it is.
- App texts: French first, formal "vous", English translation in the catalog.
- Writes to a database are guarded: Production marker → confirmation by typing the database name; destructive operations are off by default in Settings; every write goes through the journal so it can be restored. Keep these guards on any new write path.
- SSH is by key only (ed25519 and RSA). The key passphrase is never stored.
- Studio 3T and Compass may be named only to describe compatibility (import of connections) or in code comments describing an expected behavior. Never copy their texts, icons or screenshots.

## Public repository rules

Everything committed here can be read by anyone, history included. Never commit:

- secrets: passwords, connection strings with credentials, API keys, `.p8`/`.p12` files, provisioning profiles, notarization credentials;
- real infrastructure: host names, IP addresses (use `203.0.113.x`, `198.51.100.x` or `example.com`), Atlas cluster names, `known_hosts` lines;
- personal data: home paths (`/Users/<name>` → `/Users/alice`), emails other than `support@getlucarne.app`, names of clients or of their databases, documents taken from a real database;
- internal notes: roadmap, task lists, usage analyses and competitor analyses. They live in the private repository `lucarne-internal` (roadmap codes such as `P9-01` in old commits refer to it).

Test keys in `Engine/Tests` were generated for the tests only and protect nothing. Generate new ones the same way if needed; never use a real key.
