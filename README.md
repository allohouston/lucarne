# Lucarne

A native macOS client for MongoDB: browse and edit collections, run queries and aggregations, and work on servers behind SSH bastions. The interface is AppKit; queries run in a Swift engine (`Engine/`, built on MongoKitten and Citadel), SSH tunnels included. No Node, no Electron.

Website: [getlucarne.app](https://getlucarne.app) · Changes: [releases](https://github.com/allohouston/lucarne/releases)

## Features

- Connections in folders and colors, Production and Read-only markers, SSH tunnels by key, `mongodb+srv` and TLS, a step-by-step connection test, passwords in the Keychain.
- Import of existing connections from Studio 3T, MongoDB Compass or a list of URIs.
- Results as a table, a tree or a map; typed in-cell editing; a JSON editor in mongosh syntax.
- Filter, projection, sort and limit in shell syntax, a visual query builder, recent and saved queries, an aggregation editor, readable Explain, indexes, schema analysis.
- A JavaScript console in the style of mongosh.
- Every write is journaled locally and can be restored.
- Export to CSV, Excel, JSON, JSON Lines and BSON; import from JSON, JSON Lines, CSV and BSON; copy collections between connections.

## Requirements

- macOS 14 or later
- A recent Xcode (Swift 5.9 or later)

## Build and run

Open `App/Lucarne.xcodeproj` and run the **Lucarne** scheme.

Engine tests:

```sh
cd Engine && swift test
```

Tests that need a server are skipped unless `MONGO_TEST_URI` (and, for SSH, `SSH_TEST_HOST`, `SSH_TEST_KEY`, `SSH_TEST_MONGO_URI`) are set, for example `MONGO_TEST_URI=mongodb://127.0.0.1:27017`.

## Contributing

Issues and pull requests are welcome. Commits follow [Conventional Commits](https://www.conventionalcommits.org/), in English. See [SECURITY.md](SECURITY.md) to report a vulnerability.

## License

The source code is released under the [MIT License](LICENSE) © ALLOHOUSTON.

The name “Lucarne” and its icon are not covered by the license: a fork must use its own name and icon.

MongoDB and Compass are trademarks of MongoDB, Inc. Studio 3T is a trademark of 3T Software Labs. Lucarne is not affiliated with or endorsed by these companies.
