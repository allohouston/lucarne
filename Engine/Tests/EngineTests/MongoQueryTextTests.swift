import XCTest
@testable import Engine

final class MongoQueryTextTests: XCTestCase {
    private let oid = "507f1f77bcf86cd799439011"
    private let june = MongoValue.date(1_748_804_400_000)  // 2025-06-01T19:00:00.000Z

    private var everyType: MongoObject {
        MongoObject([
            ("name", .string("Ann \"quoted\" \\ é\n")),
            ("age", .int(42)),
            ("ratio", .double(5.0)),
            ("tiny", .double(-0.25)),
            ("small", .int32(7)),
            ("big", .int64(9_007_199_254_740_993)),
            ("long", .int64(12)),
            ("price", .decimal("19.90")),
            ("active", .bool(true)),
            ("gone", .null),
            ("createdAt", june),
            ("old", .date(-2_208_988_800_000)),
            ("_id", .objectId(oid)),
            ("re", .regex(pattern: "^ab\\/c", options: "i")),
            ("slash", .regex(pattern: "a/b", options: "")),
            ("uuid", .uuid("550e8400-e29b-41d4-a716-446655440000")),
            ("tags", .array([.string("a"), .int(1), .double(1.5)])),
            ("address.city", .string("Lyon")),
            ("nested", .object(MongoObject([("z", .int(1)), ("a", .object(MongoObject([("$gte", .int(18)), ("$lt", .int(65))])))]))),
            ("$or", .array([.object(MongoObject([("a", .int(1))])), .object(MongoObject([("b", .int(2))]))])),
        ])
    }

    private let styles: [MongoQueryText.Style] = [.shell, .shellCompact, .mongosh(collection: "users"), .extendedJSON]

    func testEveryTypeRoundTripsInEveryStyle() throws {
        for style in styles {
            let query = MongoQuery(filter: everyType)
            let text = MongoQueryText.format(query, style: style)
            XCTAssertEqual(try MongoQueryText.parse(text), query, "\(style): \(text)")
        }
    }

    func testFullQueryRoundTripsInEveryStyle() throws {
        let query = MongoQuery(
            filter: MongoObject([("status", .string("active")), ("createdAt", .object(MongoObject([("$gte", june)])))]),
            projection: MongoObject([("name", .int(1)), ("_id", .int(0))]),
            sort: MongoObject([("createdAt", .int(-1)), ("name", .int(1))]),
            limit: 20
        )
        for style in styles {
            let text = MongoQueryText.format(query, style: style)
            XCTAssertEqual(try MongoQueryText.parse(text), query, "\(style): \(text)")
        }
    }

    func testIntegerNeverBecomesDouble() throws {
        let filter = try MongoQueryText.parse("{ a: 5, b: 5.0, c: 5.5 }").filter
        XCTAssertEqual(filter, MongoObject([("a", .int(5)), ("b", .double(5)), ("c", .double(5.5))]))
        XCTAssertEqual(MongoQueryText.format(filter, style: .shellCompact), "{ a: 5, b: 5.0, c: 5.5 }")
    }

    func testShellLayout() {
        let filter = MongoObject([("status", .string("active")), ("age", .object(MongoObject([("$gte", .int(18))]))), ("_id", .objectId(oid))])
        XCTAssertEqual(
            MongoQueryText.format(filter, style: .shell),
            "{\n  status: \"active\",\n  age: { $gte: 18 },\n  _id: ObjectId(\"\(oid)\")\n}"
        )
        XCTAssertEqual(MongoQueryText.format(filter, style: .shellCompact), "{ status: \"active\", age: { $gte: 18 }, _id: ObjectId(\"\(oid)\") }")
        XCTAssertEqual(
            MongoQueryText.format(filter, style: .extendedJSON),
            "{\n  \"status\": \"active\",\n  \"age\": { \"$gte\": 18 },\n  \"_id\": { \"$oid\": \"\(oid)\" }\n}"
        )
        XCTAssertEqual(MongoQueryText.format(MongoObject(), style: .shell), "{}")
    }

    func testMongoshCommand() {
        let query = MongoQuery(filter: MongoObject([("a", .int(1))]), sort: MongoObject([("b", .int(-1))]), limit: 5)
        XCTAssertEqual(MongoQueryText.format(query, style: .mongosh(collection: "users")), "db.users.find({ a: 1 }).sort({ b: -1 }).limit(5)")
        XCTAssertEqual(
            MongoQueryText.format(MongoQuery(), style: .mongosh(collection: "my-coll")),
            "db.getCollection(\"my-coll\").find({})"
        )
        XCTAssertEqual(MongoQueryText.format(query, style: .shellCompact), "find({ a: 1 }).sort({ b: -1 }).limit(5)")
    }

    func testDatesKeepTheirMilliseconds() throws {
        for milliseconds: Int64 in [0, 1, 999, 1_748_804_400_123, -1, -86_400_001, 253_402_300_799_999] {
            let filter = MongoObject([("d", .date(milliseconds))])
            for style in styles {
                XCTAssertEqual(try MongoQueryText.parse(MongoQueryText.format(filter, style: style)).filter, filter, "\(milliseconds) \(style)")
            }
        }
        XCTAssertEqual(MongoQueryText.format(.date(1_748_804_400_000), style: .shell), "ISODate(\"2025-06-01T19:00:00.000Z\")")
    }

    func testReadsWhatMongoshPrints() throws {
        let query = try MongoQueryText.parse("""
            db.users.find({ _id: ObjectId('\(oid)'), n: Long('123'), i: Int32(4), d: Decimal128('1.5'), x: Double(5), \
            at: ISODate('2025-06-01T19:00:00.000Z') }, { name: 1 }).sort({ at: -1 }).limit(20);
            """)
        XCTAssertEqual(query.filter, MongoObject([
            ("_id", .objectId(oid)), ("n", .int64(123)), ("i", .int32(4)), ("d", .decimal("1.5")), ("x", .double(5)), ("at", june),
        ]))
        XCTAssertEqual(query.projection, MongoObject([("name", .int(1))]))
        XCTAssertEqual(query.sort, MongoObject([("at", .int(-1))]))
        XCTAssertEqual(query.limit, 20)
    }

    func testReadsWhatCompassCopies() throws {
        let query = try MongoQueryText.parse("db.getCollection('orders.2025').find({status: 'paid', note: /a,b)/i}).projection({total: 1}).limit(10)")
        XCTAssertEqual(query.filter, MongoObject([("status", .string("paid")), ("note", .regex(pattern: "a,b)", options: "i"))]))
        XCTAssertEqual(query.projection, MongoObject([("total", .int(1))]))
        XCTAssertEqual(query.limit, 10)
        XCTAssertEqual(try MongoQueryText.parse("find()").filter, MongoObject())
    }

    func testReadsExtendedJSON() throws {
        let filter = try MongoQueryText.parse("""
            {"_id": {"$oid": "\(oid)"}, "n": {"$numberLong": "5"}, "i": {"$numberInt": "3"}, "at": {"$date": "2025-06-01T19:00:00Z"}, \
            "old": {"$date": {"$numberLong": "-1"}}, "re": {"$regularExpression": {"pattern": "x", "options": "i"}}, "plain": {"$gt": 1}}
            """).filter
        XCTAssertEqual(filter, MongoObject([
            ("_id", .objectId(oid)), ("n", .int64(5)), ("i", .int32(3)), ("at", june), ("old", .date(-1)),
            ("re", .regex(pattern: "x", options: "i")), ("plain", .object(MongoObject([("$gt", .int(1))]))),
        ]))
    }

    func testBareObjectIdIsAnIdFilter() throws {
        XCTAssertEqual(try MongoQueryText.parse("ObjectId(\"\(oid)\")").filter, MongoObject([("_id", .objectId(oid))]))
    }

    func testRejectsWhatIsNotAQuery() {
        XCTAssertThrowsError(try MongoQueryText.parse("db.users.find({}).count()"))
        XCTAssertThrowsError(try MongoQueryText.parse("{ a: }"))
        XCTAssertThrowsError(try MongoQueryText.parse("db.users.find({ a: 1 }"))
    }

    func testValuesFromTheEngineKeepTheirTypes() {
        let relaxed: [String: Any] = ["_id": ["$oid": oid], "n": 3, "x": 2.5, "at": ["$date": "2025-06-01T19:00:00Z"], "big": ["$numberLong": "9007199254740993"]]
        XCTAssertEqual(MongoValue(any: relaxed), .object(MongoObject([
            ("_id", .objectId(oid)), ("at", june), ("big", .int64(9_007_199_254_740_993)), ("n", .int(3)), ("x", .double(2.5)),
        ])))
        XCTAssertEqual(MongoValue(any: NSNumber(value: true)), .bool(true))
        XCTAssertEqual(MongoValue(any: NSNumber(value: 4)), .int(4))
        XCTAssertEqual(MongoValue(any: NSNumber(value: 4.0)), .double(4))
    }
}
