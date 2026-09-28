# MongoExplorer

macOS app for browsing and editing MongoDB. The window is AppKit. Queries run in a Node sidecar (`Sidecar/`), including SSH tunnels and Studio 3T connection imports.

## Requirements

- macOS 14
- Xcode
- Node.js 22.6 or newer (the sidecar is started with `--experimental-strip-types`)

## Run

```sh
cd Sidecar
npm install
```

Open `App/MongoExplorer.xcodeproj` and run the MongoExplorer scheme. The scheme sets `MONGOEXPLORER_SIDECAR` to the sidecar directory. Set `MONGOEXPLORER_NODE` to the `node` binary if it is not under nvm, Homebrew, or `/usr/local`.

## License

[MIT](LICENSE) © ALLOHOUSTON
