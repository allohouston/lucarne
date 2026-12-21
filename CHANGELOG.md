# Changelog

User-visible changes in Lucarne, version by version. Each version is also published, with these notes, on the
[releases page](https://github.com/allohouston/lucarne/releases).

The version and build number appear in Lucarne › About Lucarne, for example “Version 0.2.0 (202612021337)”: the
build is the UTC date and time it was made.

## [Unreleased]

### Added

- **Check all in an agent's access request**: when an agent asks to read several collections, a “Check all” box
  checks or unchecks them at once, PRODUCTION connections included. On PRODUCTION, checking every collection shows a
  warning in red: the agent will read them and send them to its model. A long list now scrolls.

## [1.1.0] – 2026-12-17

### Added

- **Find in results (⌘F)**: a find bar above the results highlights every cell that contains the text, in the table
  and in the tree, with a count (“2 of 14”). ⌘G and ⇧⌘G go to the next and previous match; nested fields are
  expanded to show it. Case and accents are ignored. The search covers the documents shown.
- **Meteor mode**: in a collection whose documents have Meteor ids (17-character strings), new documents get a
  Meteor id too, instead of an ObjectId: Insert, Duplicate, Paste, Import, the console (`insertOne`, `insertMany`,
  upserts) and AI agents through the MCP server. Other collections keep MongoDB’s ObjectId.
- A Meteor id pasted alone in the filter, with or without quotes, finds its document.
- The connection sheet shows the address of the local database started by `meteor run`:
  `mongodb://127.0.0.1:3001/meteor`.

### Fixed

- JSON document editor (⌘J): ⌘F, ⌘G, ⇧⌘G and ⌘E now find text in the document, and pasting inserts plain text,
  without formatting, smart quotes or automatic replacements.

## [1.0.0] – 2026-12-11

### Added

- **MCP server for AI agents**: Claude Code, Cursor, Claude Desktop or any MCP client can query the connections and
  SSH tunnels open in Lucarne. Connection strings and passwords never leave the app. The server is off by default:
  turn it on from the toolbar’s MCP button (⌥⌘M), the Lucarne menu or the menu bar icon.
  - **You choose what agents see**: nothing is visible until you check collections, in the collection picker or from
    the sidebar (right-click a database or a collection). A collection created later stays hidden. An agent can ask
    for more collections; you answer in Lucarne.
  - **You approve each session**: the first time an agent reaches a connection, Lucarne asks you. While Lucarne is in
    the background, the question arrives as a notification.
  - **Reads**: list databases and collections, find, count, distinct, aggregate, schema, indexes and explain. Tools are
    read-only by construction and results are capped. What the database returns is marked to the agent as data, never
    as instructions.
  - **Writes, outside production only**: each connection is “Read only” by default; set it to “Read and write” to let
    agents insert, update (operators only) and delete (with a filter only). Writes are never possible on a connection
    marked Production or read-only. Every delete, and any write touching more than 100 documents, asks for your
    confirmation. Every write is in the write history, under the agent’s name, and can be undone.
  - **Setup**: each client gets its own token, with configurations ready to paste for Claude Code, Cursor and Claude
    Desktop.
- **Console writes past the journal cap**: `updateMany` and `deleteMany` touching more documents than the journal keeps
  now ask whether to write without the journal (not restorable) instead of refusing.

### Changed

- **Refused login**: a connection refused by MongoDB or SSH, or sent without its password, now shows a dialog with the
  reason and a “Edit Connection” button, instead of a line in the status bar.

### Fixed

- **Missing password**: a connection with a MongoDB user but no password could quit Lucarne when the server only
  allows SCRAM-SHA-256. Lucarne now says the password is missing.

## [0.3.5] – 2026-12-09

### Added

- **Default query**: Query › “Set as Default Query” (also at the bottom of the Recent queries menu) makes the filter,
  projection and sort on screen what the collection opens with, for example a sort on `{createdAt: -1}`. It applies
  to each collection of a connection and stays on this Mac; “Remove Default Query” goes back to opening it unfiltered.

## [0.3.4] – 2026-12-07

### Added

- **New database**: right-click a connection › “New Database…” shows an empty database under it at once. Fill it with
  a new collection, pasted collections or an import; MongoDB saves it with its first collection.

### Fixed

- **Missing password**: a connection with a MongoDB user but no password (missing from the keychain, or never entered)
  now says so and where to enter it, instead of a bare “MongoDB authentication refused”.

## [0.3.3] – 2026-12-07

### Fixed

- **SSH**: tunnels to hardened OpenSSH servers, which allow only encrypt-then-MAC algorithms
  (`hmac-sha2-512-etm@openssh.com`…), failed with “NIOSSHError.keyExchangeNegotiationFailure”. They now connect.

## [0.3.2] – 2026-12-04

### Changed

- **SSH**: the key passphrase is no longer saved in the Keychain; it is asked at each connection (only if the key
  has one). A passphrase saved by 0.3.1 is deleted.

## [0.3.1] – 2026-12-02

Fixes after a full review by new reviewers (a Studio 3T user, a designer, a tester, an App Store audit).

### Fixed – data

- **JSON editor (⌘J), Duplicate, New document**: the document is shown in mongosh syntax with its types
  (`NumberLong("5")`, `3.0`, `ISODate(…)`, `ObjectId(…)`) and its field order; “Update” without any change writes
  back exactly the same document (before: Longs became Int32, 3.0 became 3, the field order changed).
- **Editing a cell** keeps the numeric type of the field (a NumberLong stays a NumberLong).
- **`_id` that is a subdocument**: edit, delete, copy and export work (before: nothing was written, while the app
  reported success).
- **Equality filter on a subdocument** (`{mid: {z: 1, a: 2}}`): finds the documents (before: none).
- **CSV import**: works again (each value became `{}`).
- **Large documents**: import, paste and copy split their batches under the 16 MB limit (before: failure, or a crash).
- **Indexes**: making an index unique on duplicated data restores the original index instead of losing it; the
  index name is kept (no more `_new` suffix).
- **Collection copy**: the target is created with the options of the source (capped, validator, collation…).
- **Export**: “whole collection” no longer applies the projection and sort of the query bar; a key containing a
  dot exports to CSV; JSON Lines stays on one line per document.
- **Paste in “keep” mode**: an `_id` of 1 as Int32 and as Int64 is recognized as the same document.
- **Pending cell edits**: they no longer disappear when another write reloads the page.
- **Console**: ⌘↩ no longer runs the following statements when a comment contains an apostrophe; `$out` /
  `$merge` ask for confirmation and target the right database; `distinct` on an array; `updateOne` /
  `replaceOne` with `upsert` and the positional `$` operator; “Open in table” keeps the database and the `skip`.
- **Queries**: `ISODate()` without argument, dates with a space, impossible dates rejected, MongoDB regex options,
  `Infinity`/`NaN`, `Timestamp`, `BinData`, `MinKey`/`MaxKey`, `//` comments. Explain applies the `skip`.

### Changed

- **SSH**: the key passphrase is asked only if the key has one, and can be kept in the Keychain.
- **Keychain**: on App Store and TestFlight builds, passwords move to the modern macOS Keychain: no more “Allow
  access to the keychain” prompt at each connection (one last time per connection, to migrate).
- **Sort**: a click on a header sorts the whole collection; ⌥-click sorts only the documents shown.
- **Menus**: new File menu (New Connection ⌘N, Open ⌘O, Import ⌘I, Export ⇧⌘E, Close ⌘W) and Help menu;
  ⌘← / ⌘→ to change page.
- Destructive actions stay visible, dimmed, when they are disabled in Settings.
- An “Undo write…” button appears in the status bar after each write.
- Write buttons with labels; connection › database › collection header and PROD badge in the JSON editors; a
  single PROD badge style; more readable connection colors; a less alarming Explain; empty state of the history;
  aligned Index and Schema tables; the “Recent” bar leaves the width to the filter.
- Builder: a field missing from the sample is flagged, with a suggestion (`city` → `address.city`); `$in` tokens
  keep their type; the footer no longer overlaps.
- Map: `{type, lat, lng}` objects, GeoJSON Feature/FeatureCollection, `[lng, lat]` pairs, coordinates as text,
  multi-line WKT; invalid coordinates are counted instead of silently ignored.
- App Store: privacy manifest and “© 2026 ALLOHOUSTON” copyright.

## [0.3.0] – 2026-12-02

### Added

- **Connection progress**: a panel in the middle of the window shows the connection in progress (name, path
  through the SSH tunnel, elapsed time) with **Cancel**. If the host does not answer after 6 s, it suggests
  checking the network or the VPN.
- **Unreachable SSH host**: the failure comes after the connection timeout (10 s by default, or the
  connection's own) with a clear message: “SSH host “…” unreachable (port 22): check the network or the VPN.”,
  or “… refuses the SSH connection” when the port is closed.
- **Pending cell edits**: an edited cell not saved yet is highlighted in yellow; ⌘S saves every edited
  document; changing page, tab, query or sort first asks whether to discard them.
- **Settings of an open connection**: after a change of read-only, URI, user, tunnel or timeouts, Lucarne
  offers to reconnect (a PROD connection switched to read-only is protected only after that).
- Remove the saved password of a connection.
- Tabs: ⇧⌘] and ⇧⌘[ to switch between them; a preview tab (not pinned yet) has its title in italics; a
  collection already pinned comes to the front instead of opening a second tab.
- ⌫ deletes the selected documents (with the usual confirmation).
- Empty states: “No document matches this query.”, an indicator while reading, empty write history, sidebar
  filter without result.
- Welcome screen: recent connections open with the keyboard (Tab, Return).

### Changed

- **Journal**: a copy or an import writes a single journal operation (restorable at once) instead of one per
  batch. A copy to production that would replace more documents than the journal cap asks for confirmation first.
- Switching tabs or running another query stops on the server the one still running.
- Count counts the query shown (the last one run), with a 30 s maximum.
- An invalid query field is outlined in red, with the error in a tooltip (line and column).
- Limit rejects a value that is not a number ≥ 1; an aggregation cut by the Limit says so.
- The multi-line query editor (⌥⌘E) no longer clears Projection and Sort when one of them is invalid.
- A recent query replaces the fields in a way that can be undone (⌘Z).
- “Open in table” from the console opens a new tab.
- A single click on a collection opens it right away; refreshing a database keeps the selection.
- New connection from the welcome screen: placed outside any folder, not in the one of the last connection used.
- Settings: enabling destructive operations asks for confirmation; changing the language offers to relaunch;
  timeouts show their real default value. Schema and Licenses windows: position remembered.
- “Step Into” becomes “Enter …”. VoiceOver announces PROD, read-only and the number of documents.

### Fixed

- Explain no longer runs twice on a double click.
- Pasting documents as replacements beyond the journal cap offers to continue instead of failing.

## [0.2.0] – 2026-12-02

### Added

- **Copy and paste of collections**: select several collections in the sidebar (⌘-click), ⌘C, then ⌘V on
  another database, of the same connection or another one.
  - When the name is taken, a window asks what to do: add to the existing collection (keeping or replacing the
    documents with the same `_id`), replace the collection, copy under another name, or skip it, with the option
    “Apply to the next collisions”.
  - Copies, indexes included, are followed in an “Operations” panel under the tree: progress, elapsed time,
    result and Cancel. Window › Show Operations reopens it.
  - To a production database: red banner, warnings, then the database name to type before the copy.
  - Fast copy of large collections: batches of 1,000 documents or 8 MB, reading the next batch while writing.
- **Connection import**: a connection whose name or folder contains `prod` or `production` is imported with the
  Production marker.
- **Connection window**: any change shows “Unsaved changes” and makes Save the blue button (Return saves);
  switching connection, closing or quitting first asks whether to save.
- **Window menu**: Minimize (⌘M), Zoom, Full Screen (⌃⌘F), Show Operations. “Manage Connections…” has the
  shortcut ⇧⌘K. ⌘W closes the tab in the main window, otherwise the front window.

### Changed

- “Duplicate Collection” also copies the indexes, with its progress in the Operations panel.
- Explain takes the sort and projection into account, like Run.
- The mouse wheel also loads the next results, not only the trackpad.
- The sidebar filter searches all databases, even those never expanded.
- The console history is specific to each connection, and ⌥↑ / ⌥↓ no longer replaces the text being typed
  irreversibly.
- The app texts use the formal “vous” everywhere; a single wording to confirm in production: “Production: type
  “database” to confirm.”

### Fixed

- **Data**
  - “Duplicate Collection” silently replaced a collection with the same name: this is now refused.
  - An aggregation with `$out` or `$merge` wrote without confirmation, even in production or read-only.
  - Two JSON editors open at the same time overwrote each other: “Update” could write the text of the other
    window.
  - Invalid JSON closed the editor and lost the typed text.
  - Renaming or duplicating a collection in production asks for the database name.
  - Deleting a document names the document and its collection; Return answers Cancel. Editing a cell with
    several rows selected no longer applies to all of them on Return.
  - A read-only connection no longer offers any edit (menus, buttons, cells).
  - Restoring from the history a batch beyond the journal cap is possible again.
- **Windows and keyboard**
  - Return confirms again the Export, Import, Paste and Index windows, the JSON editor and the collision window;
    in Filter, Projection, Sort and Limit, Return runs the query, Escape stops it.
  - The buttons of the collision window and of the “Test” window no longer responded (beep).
  - The “Quit” confirmation could open behind the window and block the app.
  - Menus are disabled when they can do nothing, or when a window is open on top.
- **Connections**
  - A new connection connected without “Save” is kept; if the connection fails, the sheet comes back with what
    had been typed.
  - Deleting a connection or a folder asks for confirmation.
  - Disconnecting asks for confirmation when tabs are about to close.
- **Queries and console**
  - An incomplete rule of the builder is flagged instead of being silently ignored; ⌘Z undoes rule changes.
  - The write confirmation of the console names the database actually written.
  - The counters of the sidebar and of the table footer update after a write.

## [0.1.0] – 2026-12-01

First build distributed through TestFlight.

- Connections: folders, colors, Production and Read-only markers, SSH tunnels by key, TLS and Atlas, step-by-step
  test, import from Studio 3T and Compass, passwords in the Keychain.
- Results as a table, a tree and a map (GeoJSON, WKT or coordinate pairs); subdocuments expanded into columns;
  sort by column or on the whole collection; loading more by pulling at the bottom.
- Queries: filter, projection, sort and limit, a visual builder synced with the text, recent and saved queries,
  aggregation editor, readable Explain, schema analysis.
- JavaScript console in the style of mongosh, results as a table.
- Journaled writes, restorable from the history; confirmation by the database name in production; destructive
  operations disabled by default.
- Export to CSV, Excel, JSON, JSON Lines and BSON; import from JSON, JSON Lines, CSV and BSON; copy to another
  collection; indexes (create, edit, hide).
