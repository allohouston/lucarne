import AppKit
import MapKit

/// One geometry read from a document: points, lines and rings of (latitude, longitude).
struct GeoShape {
    enum Kind { case point, line, polygon }
    var kind: Kind
    /// A point has one part of one coordinate; a line one part; a polygon its rings; the Multi… kinds several parts.
    var parts: [[CLLocationCoordinate2D]]
}

/// Reads GeoJSON (`{ type: "Point", coordinates: [lng, lat] }` and the other types, `Feature` and
/// `FeatureCollection` too), WKT (`POINT(lng lat)`, `LINESTRING(…)`, `POLYGON((…))`, `MULTI…`, on one line or
/// several), coordinate pairs (`{ X, Y }`, `{ lng, lat }`, `{ lon, lat }`, even beside a `type` that is not
/// GeoJSON's, such as `{ type: "magasin", lat, lng }`) and legacy pairs `[lng, lat]`. Numbers may be stored as
/// text (`"45.68"`). A geometry with a coordinate out of range or unreadable is not drawn in part: it is left out
/// whole and counted as invalid.
enum GeoReader {
    /// The geometries of a value, and how many were left out for invalid coordinates.
    struct Reading {
        var shapes: [GeoShape] = []
        var invalid = 0

        /// One geometry: all of it, or none of it and one invalid more.
        mutating func add(_ make: () throws -> [GeoShape]) {
            do { shapes += try make() } catch { invalid += 1 }
        }

        mutating func merge(_ other: Reading) {
            shapes += other.shapes
            invalid += other.invalid
        }
    }

    private struct InvalidGeometry: Error {}

    static let geoJSONTypes: Set<String> = [
        "Point", "MultiPoint", "LineString", "MultiLineString", "Polygon", "MultiPolygon", "GeometryCollection", "Feature", "FeatureCollection",
    ]

    static func shapes(_ value: Any?) -> [GeoShape] { read(value).shapes }

    static func read(_ value: Any?) -> Reading {
        var reading = Reading()
        if let object = value as? [String: Any] {
            if let type = object["type"] as? String, geoJSONTypes.contains(type) {
                return geoJSON(type: type, object: object)
            }
            if hasPair(object) { reading.add { [GeoShape(kind: .point, parts: [[try pair(object)]])] } }
            return reading
        }
        if let array = value as? [Any], isLegacyPair(array) {
            reading.add { [GeoShape(kind: .point, parts: [[try position(array)]])] }
            return reading
        }
        if let text = value as? String { return wkt(text) }
        return reading
    }

    /// A number, from a number, Extended JSON or a text holding one.
    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.doubleValue }
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, let number = Double(trimmed), number.isFinite else { return nil }
            return number
        }
        if let object = value as? [String: Any] {
            for key in ["$numberDouble", "$numberDecimal", "$numberInt", "$numberLong"] {
                if let text = object[key] as? String { return Double(text) }
            }
        }
        return nil
    }

    private static func coordinate(longitude: Double, latitude: Double) throws -> CLLocationCoordinate2D {
        guard (-180...180).contains(longitude), (-90...90).contains(latitude) else { throw InvalidGeometry() }
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    private static let pairKeys = [("X", "Y"), ("x", "y"), ("lng", "lat"), ("lon", "lat"), ("longitude", "latitude")]

    private static func hasPair(_ object: [String: Any]) -> Bool {
        pairKeys.contains { object[$0.0] != nil && object[$0.1] != nil }
    }

    private static func pair(_ object: [String: Any]) throws -> CLLocationCoordinate2D {
        for (x, y) in pairKeys where object[x] != nil && object[y] != nil {
            guard let longitude = number(object[x]), let latitude = number(object[y]) else { throw InvalidGeometry() }
            return try coordinate(longitude: longitude, latitude: latitude)
        }
        throw InvalidGeometry()
    }

    /// `[lng, lat]` of a 2d index: two numbers, one at least with decimals (`[3, 4]` is more likely a pair of counts).
    private static func isLegacyPair(_ array: [Any]) -> Bool {
        guard array.count == 2, array.allSatisfy({ $0 is NSNumber || $0 is [String: Any] }),
              let longitude = number(array[0]), let latitude = number(array[1]) else { return false }
        return longitude.rounded() != longitude || latitude.rounded() != latitude
    }

    private static func position(_ value: Any?) throws -> CLLocationCoordinate2D {
        guard let array = value as? [Any], array.count >= 2, let longitude = number(array[0]), let latitude = number(array[1]) else {
            throw InvalidGeometry()
        }
        return try coordinate(longitude: longitude, latitude: latitude)
    }

    private static func line(_ value: Any?) throws -> [CLLocationCoordinate2D] {
        guard let array = value as? [Any] else { throw InvalidGeometry() }
        return try array.map(position)
    }

    private static func list(_ value: Any?) throws -> [Any] {
        guard let array = value as? [Any] else { throw InvalidGeometry() }
        return array
    }

    /// The rings of a polygon, each of three points at least.
    private static func rings(_ value: Any?) throws -> [[CLLocationCoordinate2D]] {
        let rings = try list(value).map(line)
        guard !rings.isEmpty, rings.allSatisfy({ $0.count > 2 }) else { throw InvalidGeometry() }
        return rings
    }

    private static func geoJSON(type: String, object: [String: Any]) -> Reading {
        var reading = Reading()
        let coordinates = object["coordinates"]
        switch type {
        case "Point":
            reading.add { [GeoShape(kind: .point, parts: [[try position(coordinates)]])] }
        case "MultiPoint":
            reading.add { try line(coordinates).map { GeoShape(kind: .point, parts: [[$0]]) } }
        case "LineString":
            reading.add {
                let points = try line(coordinates)
                guard points.count > 1 else { throw InvalidGeometry() }
                return [GeoShape(kind: .line, parts: [points])]
            }
        case "MultiLineString":
            reading.add {
                try list(coordinates).map { part in
                    let points = try line(part)
                    guard points.count > 1 else { throw InvalidGeometry() }
                    return GeoShape(kind: .line, parts: [points])
                }
            }
        case "Polygon":
            reading.add { [GeoShape(kind: .polygon, parts: try rings(coordinates))] }
        case "MultiPolygon":
            reading.add { try list(coordinates).map { GeoShape(kind: .polygon, parts: try rings($0)) } }
        case "GeometryCollection":
            for geometry in (object["geometries"] as? [Any]) ?? [] { reading.merge(read(geometry)) }
        case "Feature":
            reading.merge(read(object["geometry"]))
        case "FeatureCollection":
            for feature in (object["features"] as? [Any]) ?? [] { reading.merge(read(feature)) }
        default:
            break
        }
        return reading
    }

    private static let wktTypes: Set<String> = ["POINT", "MULTIPOINT", "LINESTRING", "MULTILINESTRING", "POLYGON", "MULTIPOLYGON"]

    /// `POINT(0.17 45.68)`, `LINESTRING(…)`, `POLYGON((…), (…))` and their MULTI forms, with an optional SRID prefix,
    /// on one line or several.
    private static func wkt(_ raw: String) -> Reading {
        var reading = Reading()
        // Line ends and runs of spaces count as one space.
        var text = raw.uppercased().split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        if text.hasPrefix("SRID="), let semicolon = text.firstIndex(of: ";") {
            text = String(text[text.index(after: semicolon)...]).trimmingCharacters(in: .whitespaces)
        }
        guard let open = text.firstIndex(of: "("), text.hasSuffix(")") else { return reading }
        var type = text[..<open].trimmingCharacters(in: .whitespaces)
        for suffix in [" ZM", " Z", " M"] where type.hasSuffix(suffix) { type = String(type.dropLast(suffix.count)) }
        guard wktTypes.contains(type) else { return reading }
        let body = String(text[open...])
        func points(_ list: String) throws -> [CLLocationCoordinate2D] {
            try list.trimmingCharacters(in: CharacterSet(charactersIn: "() ")).split(separator: ",").map { pair in
                let words = pair.split(separator: " ")
                let numbers = words.compactMap { Double($0) }
                guard words.count >= 2, numbers.count == words.count else { throw InvalidGeometry() }
                return try coordinate(longitude: numbers[0], latitude: numbers[1])
            }
        }
        /// The groups one level inside the parentheses: `((a), (b))` gives `(a)` and `(b)`.
        func groups(_ text: String) -> [String] {
            var result: [String] = []
            var depth = 0
            var current = ""
            for character in text.dropFirst().dropLast() {
                if character == "(" { depth += 1 }
                if depth > 0 { current.append(character) }
                if character == ")" {
                    depth -= 1
                    if depth == 0 {
                        result.append(current)
                        current = ""
                    }
                }
            }
            return result
        }
        func rings(_ text: String) throws -> [[CLLocationCoordinate2D]] {
            let rings = try groups(text).map(points)
            guard !rings.isEmpty, rings.allSatisfy({ $0.count > 2 }) else { throw InvalidGeometry() }
            return rings
        }
        switch type {
        case "POINT":
            reading.add {
                let found = try points(body)
                guard found.count == 1 else { throw InvalidGeometry() }
                return [GeoShape(kind: .point, parts: [found])]
            }
        case "MULTIPOINT":
            reading.add {
                try points(body.replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "")).map { GeoShape(kind: .point, parts: [[$0]]) }
            }
        case "LINESTRING":
            reading.add {
                let line = try points(body)
                guard line.count > 1 else { throw InvalidGeometry() }
                return [GeoShape(kind: .line, parts: [line])]
            }
        case "MULTILINESTRING":
            reading.add {
                try groups(body).map { group in
                    let line = try points(group)
                    guard line.count > 1 else { throw InvalidGeometry() }
                    return GeoShape(kind: .line, parts: [line])
                }
            }
        case "POLYGON":
            reading.add { [GeoShape(kind: .polygon, parts: try rings(body))] }
        case "MULTIPOLYGON":
            reading.add { try groups(body).map { GeoShape(kind: .polygon, parts: try rings($0)) } }
        default:
            break
        }
        return reading
    }

    /// The paths of fields holding geometries in these documents, the most frequent first; one level of sub-document.
    static func fields(in documents: [[String: Any]]) -> [String] {
        var counts: [String: Int] = [:]
        var order: [String] = []
        func visit(_ object: [String: Any], prefix: String, depth: Int) {
            for key in object.keys.sorted() {
                let path = prefix.isEmpty ? key : prefix + "." + key
                let value = object[key]
                // A field with a readable geometry somewhere (`{ x, y }` all out of range is more likely a position
                // on a screen); its invalid geometries are counted on the map.
                if !read(value).shapes.isEmpty {
                    if counts[path] == nil { order.append(path) }
                    counts[path, default: 0] += 1
                } else if depth < 1, let child = value as? [String: Any], !child.keys.contains(where: { $0.hasPrefix("$") }) {
                    visit(child, prefix: path, depth: depth + 1)
                }
            }
        }
        for document in documents.prefix(200) { visit(document, prefix: "", depth: 0) }
        // GeoJSON first (it is what 2dsphere indexes use), then by how many documents have it.
        func rank(_ path: String) -> Int {
            let sample = documents.lazy.compactMap { value(at: path, in: $0) }.first
            return ((sample as? [String: Any])?["type"] as? String).map(geoJSONTypes.contains) == true ? 0 : 1
        }
        return order.sorted { a, b in
            let (ra, rb) = (rank(a), rank(b))
            if ra != rb { return ra < rb }
            return counts[a, default: 0] > counts[b, default: 0]
        }
    }

    static func value(at path: String, in document: [String: Any]) -> Any? {
        var current: Any? = document
        for key in path.split(separator: ".") {
            current = (current as? [String: Any])?[String(key)]
        }
        return current
    }
}

/// The documents on a map: the chosen geometry field of each, as markers, lines and polygons.
final class GeoMapView: NSView, MKMapViewDelegate {
    /// A marker or shape was clicked: the index of its document in those shown.
    var onSelectDocument: ((Int) -> Void)?

    private let map = ZoomingMapView()
    private let details = NSVisualEffectView()
    private let detailsTitle = NSTextField(labelWithString: "")
    private let detailsText = NSTextView()
    private let fieldPopup = NSPopUpButton()
    private let summary = NSTextField(labelWithString: "")
    private let empty = NSTextField(wrappingLabelWithString: "")
    private var documents: [[String: Any]] = []
    private var chosenField: String?

    private final class DocumentPoint: MKPointAnnotation {
        var index = 0
    }

    private final class DocumentLine: MKPolyline {
        var index = 0
    }

    private final class DocumentPolygon: MKPolygon {
        var index = 0
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        map.delegate = self
        map.showsZoomControls = true
        map.showsCompass = true
        map.showsScale = true
        map.translatesAutoresizingMaskIntoConstraints = false
        map.isScrollEnabled = true
        map.isZoomEnabled = true
        addSubview(map)

        fieldPopup.controlSize = .small
        fieldPopup.font = .systemFont(ofSize: 12)
        fieldPopup.target = self
        fieldPopup.action = #selector(fieldChosen(_:))
        fieldPopup.setAccessibilityLabel(String(localized: "Champ géométrique affiché"))
        summary.font = .systemFont(ofSize: 12, weight: .medium)
        summary.textColor = .secondaryLabelColor
        let fieldLabel = NSTextField(labelWithString: String(localized: "Champ :"))
        fieldLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        let bar = NSStackView(views: [fieldLabel, fieldPopup, summary])
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 12)
        let pill = NSVisualEffectView()
        pill.material = .hudWindow
        pill.blendingMode = .withinWindow
        pill.state = .active
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 10
        pill.translatesAutoresizingMaskIntoConstraints = false
        bar.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(bar)
        addSubview(pill)

        buildDetails()
        let click = NSClickGestureRecognizer(target: self, action: #selector(mapClicked(_:)))
        click.delaysPrimaryMouseButtonEvents = false
        map.addGestureRecognizer(click)

        empty.alignment = .center
        empty.font = .systemFont(ofSize: 14, weight: .medium)
        empty.textColor = .secondaryLabelColor
        empty.translatesAutoresizingMaskIntoConstraints = false
        empty.stringValue = String(localized: "Aucune géométrie dans ces documents.\nLa carte lit le GeoJSON (Point, LineString, Polygon, Feature…), le WKT (POINT(…)…), les paires { X, Y } ou { lng, lat } et [lng, lat].")
        addSubview(empty)

        NSLayoutConstraint.activate([
            map.topAnchor.constraint(equalTo: topAnchor),
            map.bottomAnchor.constraint(equalTo: bottomAnchor),
            map.leadingAnchor.constraint(equalTo: leadingAnchor),
            map.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.topAnchor.constraint(equalTo: pill.topAnchor),
            bar.bottomAnchor.constraint(equalTo: pill.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: pill.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: pill.trailingAnchor),
            pill.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            pill.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            empty.centerXAnchor.constraint(equalTo: centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Shows these documents; the field chosen before stays while the new documents have it.
    func show(documents: [[String: Any]]) {
        self.documents = documents
        let fields = GeoReader.fields(in: documents)
        fieldPopup.removeAllItems()
        fieldPopup.addItems(withTitles: fields)
        if let chosenField, fields.contains(chosenField) {
            fieldPopup.selectItem(withTitle: chosenField)
        } else {
            chosenField = fields.first
        }
        fieldPopup.superview?.superview?.isHidden = fields.isEmpty
        empty.isHidden = !fields.isEmpty
        draw(fit: true)
    }

    @objc private func fieldChosen(_ sender: NSPopUpButton) {
        chosenField = sender.titleOfSelectedItem
        draw(fit: true)
    }

    private func label(of document: [String: Any]) -> String {
        for key in ["name", "title", "label", "address"] {
            if let text = document[key] as? String, !text.isEmpty { return text }
        }
        return cellText(document["_id"], truncate: true)
    }

    private func draw(fit: Bool) {
        map.removeAnnotations(map.annotations)
        map.removeOverlays(map.overlays)
        guard let field = chosenField else {
            summary.stringValue = ""
            return
        }
        var placed = 0
        var invalid = 0
        var rect = MKMapRect.null
        func include(_ coordinates: [CLLocationCoordinate2D]) {
            for coordinate in coordinates {
                let point = MKMapPoint(coordinate)
                rect = rect.union(MKMapRect(x: point.x, y: point.y, width: 0, height: 0))
            }
        }
        for (index, document) in documents.enumerated() {
            let reading = GeoReader.read(GeoReader.value(at: field, in: document))
            let shapes = reading.shapes
            invalid += reading.invalid
            if !shapes.isEmpty { placed += 1 }
            for shape in shapes {
                switch shape.kind {
                case .point:
                    guard let coordinate = shape.parts.first?.first else { continue }
                    let point = DocumentPoint()
                    point.coordinate = coordinate
                    point.title = label(of: document)
                    point.subtitle = cellText(document["_id"], truncate: true)
                    point.index = index
                    map.addAnnotation(point)
                    include([coordinate])
                case .line:
                    for part in shape.parts {
                        let line = DocumentLine(coordinates: part, count: part.count)
                        line.index = index
                        map.addOverlay(line)
                        include(part)
                    }
                case .polygon:
                    guard let outer = shape.parts.first else { continue }
                    let holes = shape.parts.dropFirst().map { MKPolygon(coordinates: $0, count: $0.count) }
                    let polygon = DocumentPolygon(coordinates: outer, count: outer.count, interiorPolygons: holes)
                    polygon.index = index
                    map.addOverlay(polygon)
                    include(outer)
                }
            }
        }
        summary.stringValue = invalid == 0
            ? String(localized: "\(placed) / \(documents.count) documents placés")
            : String(localized: "\(placed) / \(documents.count) documents placés · \(invalid) coordonnées invalides")
        summary.toolTip = invalid == 0 ? nil
            : String(localized: "Géométries laissées de côté : une coordonnée hors des bornes (longitude −180…180, latitude −90…90) ou illisible.")
        guard fit, !rect.isNull else { return }
        // A lone point gets a street-level view rather than an infinite zoom.
        let padded = rect.size.width < 2000 && rect.size.height < 2000
            ? rect.insetBy(dx: -3000, dy: -3000) : rect
        map.setVisibleMapRect(padded, edgePadding: NSEdgeInsets(top: 60, left: 40, bottom: 40, right: 40), animated: false)
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        if let polygon = overlay as? MKPolygon {
            let renderer = MKPolygonRenderer(polygon: polygon)
            renderer.fillColor = NSColor.systemBlue.withAlphaComponent(0.18)
            renderer.strokeColor = NSColor.systemBlue
            renderer.lineWidth = 2
            return renderer
        }
        if let line = overlay as? MKPolyline {
            let renderer = MKPolylineRenderer(polyline: line)
            renderer.strokeColor = NSColor.systemBlue
            renderer.lineWidth = 3
            return renderer
        }
        return MKOverlayRenderer(overlay: overlay)
    }

    func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        guard annotation is DocumentPoint else { return nil }
        let id = "document"
        let view = mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView
            ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
        view.annotation = annotation
        view.canShowCallout = true
        view.markerTintColor = .systemBlue
        view.clusteringIdentifier = "documents"
        return view
    }

    func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
        if let point = view.annotation as? DocumentPoint {
            showDetails(point.index)
        } else if let cluster = view.annotation as? MKClusterAnnotation {
            // A cluster: zoom in on its documents.
            var rect = MKMapRect.null
            for member in cluster.memberAnnotations {
                let point = MKMapPoint(member.coordinate)
                rect = rect.union(MKMapRect(x: point.x, y: point.y, width: 0, height: 0))
            }
            map.setVisibleMapRect(rect.insetBy(dx: -500, dy: -500), edgePadding: NSEdgeInsets(top: 60, left: 40, bottom: 40, right: 40), animated: true)
            map.deselectAnnotation(cluster, animated: false)
        }
    }

    // MARK: - Details

    private func buildDetails() {
        details.material = .sidebar
        details.blendingMode = .withinWindow
        details.state = .active
        details.wantsLayer = true
        details.layer?.cornerRadius = 12
        details.translatesAutoresizingMaskIntoConstraints = false
        details.isHidden = true
        detailsTitle.font = .systemFont(ofSize: 15, weight: .bold)
        detailsTitle.lineBreakMode = .byTruncatingTail
        detailsTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let close = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: String(localized: "Fermer")) ?? NSImage(),
                             target: self, action: #selector(closeDetails(_:)))
        close.isBordered = false
        close.contentTintColor = .secondaryLabelColor
        close.keyEquivalent = "\u{1b}"
        let header = NSStackView(views: [detailsTitle, close])
        header.spacing = 8
        header.translatesAutoresizingMaskIntoConstraints = false
        detailsText.isEditable = false
        detailsText.isSelectable = true
        detailsText.drawsBackground = false
        detailsText.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        detailsText.textContainerInset = NSSize(width: 4, height: 6)
        detailsText.isVerticallyResizable = true
        detailsText.autoresizingMask = [.width]
        detailsText.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.documentView = detailsText
        scroll.translatesAutoresizingMaskIntoConstraints = false
        details.addSubview(header)
        details.addSubview(scroll)
        addSubview(details)
        NSLayoutConstraint.activate([
            details.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            details.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            details.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            details.widthAnchor.constraint(equalToConstant: 360),
            header.topAnchor.constraint(equalTo: details.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: details.leadingAnchor, constant: 14),
            header.trailingAnchor.constraint(equalTo: details.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: details.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: details.trailingAnchor, constant: -4),
            scroll.bottomAnchor.constraint(equalTo: details.bottomAnchor, constant: -8),
        ])
    }

    /// The selected document, whole, beside the map.
    private func showDetails(_ index: Int) {
        guard documents.indices.contains(index) else { return }
        let document = documents[index]
        detailsTitle.stringValue = label(of: document)
        detailsText.string = prettyJSON(document)
        highlightJSON(detailsText)
        detailsText.scrollToBeginningOfDocument(nil)
        details.isHidden = false
        onSelectDocument?(index)
    }

    @objc private func closeDetails(_ sender: Any?) {
        details.isHidden = true
        map.selectedAnnotations.forEach { map.deselectAnnotation($0, animated: false) }
    }

    /// A click on a line or a polygon shows its document (markers answer through their selection).
    @objc private func mapClicked(_ gesture: NSClickGestureRecognizer) {
        let point = gesture.location(in: map)
        let mapPoint = MKMapPoint(map.convert(point, toCoordinateFrom: map))
        for overlay in map.overlays.reversed() {
            guard let renderer = map.renderer(for: overlay) as? MKOverlayPathRenderer, let path = renderer.path else { continue }
            let local = renderer.point(for: mapPoint)
            let hit: Bool
            if overlay is MKPolygon {
                hit = path.contains(local)
            } else {
                // A few points either side of the line, whatever the zoom.
                let pointsPerMapPoint = map.bounds.width / max(map.visibleMapRect.size.width, 1)
                let tolerance = 8 / max(pointsPerMapPoint, 1e-9)
                hit = path.copy(strokingWithWidth: tolerance * 2, lineCap: .round, lineJoin: .round, miterLimit: 1).contains(local)
            }
            if hit {
                if let line = overlay as? DocumentLine { return showDetails(line.index) }
                if let polygon = overlay as? DocumentPolygon { return showDetails(polygon.index) }
            }
        }
    }
}

/// A map that zooms with two-finger scrolling or the mouse wheel, around the pointer, and pans by dragging.
final class ZoomingMapView: MKMapView {
    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        guard delta != 0 else { return }
        // Trackpads give fine deltas; a mouse wheel gives notches.
        let factor = event.hasPreciseScrollingDeltas ? exp(-delta * 0.012) : (delta > 0 ? 0.8 : 1.25)
        let point = convert(event.locationInWindow, from: nil)
        let anchor = convert(point, toCoordinateFrom: self)
        var span = region.span
        span.latitudeDelta = min(170, max(0.0002, span.latitudeDelta * factor))
        span.longitudeDelta = min(350, max(0.0002, span.longitudeDelta * factor))
        let ratio = span.latitudeDelta / max(region.span.latitudeDelta, 1e-9)
        // The coordinate under the pointer stays under it.
        let center = CLLocationCoordinate2D(
            latitude: anchor.latitude + (region.center.latitude - anchor.latitude) * ratio,
            longitude: anchor.longitude + (region.center.longitude - anchor.longitude) * ratio
        )
        guard CLLocationCoordinate2DIsValid(center) else { return }
        setRegion(MKCoordinateRegion(center: center, span: span), animated: false)
    }
}
