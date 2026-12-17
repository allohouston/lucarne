<p align="center">
  <img src="site/img/icon-224.png" alt="Lucarne icon" width="128" height="128">
</p>

<h1 align="center">Lucarne</h1>

<p align="center">
  <strong>A native macOS client for MongoDB.</strong><br>
  Browse, query and fix your data, production included. Every write can be undone.
</p>

<p align="center">
  <a href="https://github.com/allohouston/lucarne/actions/workflows/ci.yml"><img src="https://github.com/allohouston/lucarne/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/allohouston/lucarne/releases/latest"><img src="https://img.shields.io/github/v/release/allohouston/lucarne?label=release" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT license"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-black?logo=apple" alt="macOS 14 or later">
  <img src="https://img.shields.io/badge/Swift-AppKit-F05138?logo=swift&logoColor=white" alt="Swift and AppKit">
</p>

<p align="center">
  <a href="https://getlucarne.app">Website</a> ·
  <a href="https://getlucarne.app/beta/">Join the beta (TestFlight)</a> ·
  <a href="https://getlucarne.app/mcp/">MCP server for AI agents</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

<p align="center">
  <img src="site/img/01-table.jpg" alt="Lucarne showing a MongoDB collection as a table, with the filter, projection and sort fields above it" width="800">
</p>

Lucarne is written in Swift with AppKit: no Electron, no Node. Queries run in a Swift engine (`Engine/`, built on MongoKitten and Citadel), SSH tunnels included. It is free and open source.

## Safe by design

- **Every write can be undone.** Before an update, replace or delete, Lucarne records the original documents in a local journal. Restore one document or a whole batch from the write history, writes made by AI agents included.
- **Production is guarded.** Mark a connection as Production and writes ask you to type the database name first. Destructive operations, such as dropping a collection, stay off until you turn them on in Settings.
- **Your data stays on your Mac.** No account, no analytics, no crash reports sent to third parties. Lucarne only talks to the servers you configure. Passwords go to the macOS Keychain; SSH key passphrases are never stored.
- **AI agents get a narrow door.** The MCP server is off by default. Once on, it only accepts connections from your own Mac, with a token you create. Agents see only the collections you expose, never a connection string or a password, and never write to a Production connection.
- **Tested against a real server.** The engine's tests start a temporary `mongod` and run on every pull request.
- **Published by a company you can reach.** Lucarne is made by [ALLOHOUSTON](https://getlucarne.app/legal/), a software company in Paris, and distributed through Apple's TestFlight, with a Mac App Store release planned. Questions: support@getlucarne.app.

## Features

- Connections in folders and colors, Production and Read-only markers, SSH tunnels by key (ed25519, RSA) with `~/.ssh/config` and ProxyJump, `mongodb+srv` and TLS, a step-by-step connection test.
- Import of existing connections from Studio 3T, MongoDB Compass or a list of URIs.
- Results as a table, a tree or a map; typed in-cell editing; a JSON editor in mongosh syntax.
- Filter, projection, sort and limit in shell syntax, a visual query builder, recent and saved queries, an aggregation editor, readable Explain, indexes, schema analysis.
- A JavaScript console in the style of mongosh.
- Export to CSV, Excel, JSON, JSON Lines and BSON; import from JSON, JSON Lines, CSV and BSON; copy collections between connections.
- A local [MCP server](https://getlucarne.app/mcp/) for Claude Code, Cursor, Claude Desktop or any MCP client.

<p align="center">
  <img src="site/img/06-historique.jpg" alt="The write history in Lucarne, from which a change can be restored" width="800">
</p>

## Install

Lucarne is in public beta: [join it on TestFlight](https://getlucarne.app/beta/) (macOS 14 or later, Apple silicon and Intel). Beta builds are free and update automatically.

## Build from source

Requirements: macOS 14 or later and a recent Xcode (Swift 5.9 or later).

Open `App/Lucarne.xcodeproj` and run the **Lucarne** scheme.

Engine tests:

```sh
cd Engine && swift test
```

Most server tests start a temporary `mongod` when one is installed (`brew install mongodb/brew/mongodb-community`). The others skip themselves unless `MONGO_TEST_URI` (for example `mongodb://127.0.0.1:27017`) or, for TLS and SSH, `MONGO_TEST_TLS_URI`, `SSH_TEST_HOST`, `SSH_TEST_KEY` and `SSH_TEST_MONGO_URI` are set.

## Contributing

Issues and pull requests are welcome. Commits follow [Conventional Commits](https://www.conventionalcommits.org/), in English. See [SECURITY.md](SECURITY.md) to report a vulnerability.

## License

The source code is released under the [MIT License](LICENSE) © ALLOHOUSTON.

The name “Lucarne” and its icon are not covered by the license: a fork must use its own name and icon.

MongoDB and Compass are trademarks of MongoDB, Inc. Studio 3T is a trademark of 3T Software Labs. Lucarne is not affiliated with or endorsed by these companies.
