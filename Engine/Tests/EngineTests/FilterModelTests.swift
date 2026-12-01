import XCTest
@testable import Engine

final class FilterModelTests: XCTestCase {
    private let oid = MongoValue.objectId("507f1f77bcf86cd799439011")
    private let june = MongoValue.date(1_748_804_400_000)

    private var sampleValues: [MongoValue] {
        [
            .string("active"), .int(5), .int32(5), .int64(5), .double(5), .decimal("5.50"), .bool(true), june, oid,
            .uuid("550e8400-e29b-41d4-a716-446655440000"), .array([.int(1), .string("a")]),
            .object(MongoObject([("city", .string("Lyon")), ("zip", .int(69001))])),
        ]
    }

    private func roundTrip(_ group: FilterGroup, file: StaticString = #filePath, line: UInt = #line) {
        let filter = FilterModel.encode(group)
        XCTAssertEqual(FilterModel.decode(filter), group, MongoQueryText.format(filter, style: .shellCompact), file: file, line: line)
        // Through the text too, as the filter field holds it.
        let text = MongoQueryText.format(filter, style: .shellCompact)
        XCTAssertEqual((try? MongoQueryText.parse(text)).flatMap { FilterModel.decode($0.filter) }, group, text, file: file, line: line)
    }

    private func single(_ rule: FilterRule) -> FilterGroup {
        FilterGroup(kind: .and, items: [.rule(rule)])
    }

    func testEveryOperatorAndTypeRoundTrips() {
        for value in sampleValues {
            for op in [FilterOperator.eq, .ne, .gt, .gte, .lt, .lte] {
                roundTrip(single(FilterRule(path: "f", op: op, values: [value])))
            }
            roundTrip(single(FilterRule(path: "f", op: .between, values: [value, value])))
            roundTrip(single(FilterRule(path: "f", op: .between, values: [value, value], inclusive: false)))
            roundTrip(single(FilterRule(path: "f", op: .oneOf, values: [value, .null])))
            roundTrip(single(FilterRule(path: "f", op: .noneOf, values: [value])))
            roundTrip(single(FilterRule(path: "f", op: .all, values: [value])))
        }
        for op in [FilterOperator.contains, .startsWith, .endsWith] {
            for text in ["abc", "a.b*c (1)", "ends$", "^start", "http://x/y", "back\\slash", ""] {
                roundTrip(single(FilterRule(path: "name", op: op, values: [.string(text)])))
                roundTrip(single(FilterRule(path: "name", op: op, values: [.string(text)], caseInsensitive: true)))
            }
        }
        for op in [FilterOperator.exists, .notExists, .isNull, .isEmpty] {
            roundTrip(single(FilterRule(path: "f", op: op)))
        }
        roundTrip(single(FilterRule(path: "f", op: .type, values: [.string("date")])))
        roundTrip(single(FilterRule(path: "f", op: .type, values: [.int(9)])))
        roundTrip(single(FilterRule(path: "f", op: .eq, values: [.null])))
        roundTrip(single(FilterRule(path: "f", op: .eq, values: [.regex(pattern: "a.*b", options: "m")])))
        roundTrip(single(FilterRule(path: "f", op: .eq, values: [.object(MongoObject([("$x", .int(1))]))])))
    }

    func testNumbersKeepTheirType() {
        let filter = FilterModel.encode(single(FilterRule(path: "n", op: .gte, values: [.int(5)])))
        XCTAssertEqual(MongoQueryText.format(filter, style: .shellCompact), "{ n: { $gte: 5 } }")
        let parsed = try? MongoQueryText.parse("{ n: 5, m: 5.0 }")
        XCTAssertEqual(parsed.flatMap { FilterModel.decode($0.filter) }, FilterGroup(kind: .and, items: [
            .rule(FilterRule(path: "n", op: .eq, values: [.int(5)])), .rule(FilterRule(path: "m", op: .eq, values: [.double(5)])),
        ]))
    }

    func testRulesOfOneFieldMerge() {
        let group = FilterGroup(kind: .and, items: [
            .rule(FilterRule(path: "age", op: .gte, values: [.int(18)])),
            .rule(FilterRule(path: "status", op: .eq, values: [.string("active")])),
            .rule(FilterRule(path: "age", op: .lt, values: [.int(65)])),
        ])
        let encoded = FilterModel.encode(group, style: .shellCompact)
        XCTAssertEqual(encoded.text, "{ age: { $gte: 18, $lt: 65 }, status: \"active\" }")
        XCTAssertEqual(FilterModel.decode(encoded.filter), FilterGroup(kind: .and, items: [
            .rule(FilterRule(path: "age", op: .gte, values: [.int(18)])),
            .rule(FilterRule(path: "age", op: .lt, values: [.int(65)])),
            .rule(FilterRule(path: "status", op: .eq, values: [.string("active")])),
        ]))
        XCTAssertEqual(slice(encoded.text, encoded.ranges[[0]]), "$gte: 18")
        XCTAssertEqual(slice(encoded.text, encoded.ranges[[1]]), "status: \"active\"")
        XCTAssertEqual(slice(encoded.text, encoded.ranges[[2]]), "$lt: 65")
    }

    func testClashingRulesFallBackToAnd() {
        let group = FilterGroup(kind: .and, items: [
            .rule(FilterRule(path: "a", op: .eq, values: [.int(1)])),
            .rule(FilterRule(path: "a", op: .gt, values: [.int(0)])),
        ])
        XCTAssertEqual(MongoQueryText.format(FilterModel.encode(group), style: .shellCompact), "{ $and: [{ a: 1 }, { a: { $gt: 0 } }] }")
        roundTrip(group)
    }

    func testGroupsRoundTripWithRanges() {
        let group = FilterGroup(kind: .and, items: [
            .rule(FilterRule(path: "status", op: .eq, values: [.string("active")])),
            .rule(FilterRule(path: "createdAt", op: .gte, values: [june])),
            .group(FilterGroup(kind: .or, items: [
                .rule(FilterRule(path: "a", op: .eq, values: [.int(1)])),
                .rule(FilterRule(path: "b", op: .eq, values: [.int(2)])),
                .group(FilterGroup(kind: .and, items: [
                    .rule(FilterRule(path: "c", op: .exists)),
                    .rule(FilterRule(path: "d", op: .ne, values: [.bool(false)])),
                ])),
            ])),
            .group(FilterGroup(kind: .nor, items: [.rule(FilterRule(path: "e", op: .isNull))])),
            .group(FilterGroup(kind: .and, items: [.rule(FilterRule(path: "f", op: .lt, values: [.double(1.5)]))])),
        ])
        roundTrip(group)
        let encoded = FilterModel.encode(group, style: .shell)
        XCTAssertEqual(encoded.text, """
            {
              status: "active",
              createdAt: { $gte: ISODate("2025-06-01T19:00:00.000Z") },
              $or: [
                { a: 1 },
                { b: 2 },
                { c: { $exists: true }, d: { $ne: false } }
              ],
              $nor: [{ e: null }],
              $and: [{ f: { $lt: 1.5 } }]
            }
            """)
        XCTAssertEqual(slice(encoded.text, encoded.ranges[[2, 1]]), "b: 2")
        XCTAssertEqual(slice(encoded.text, encoded.ranges[[2, 2, 1]]), "d: { $ne: false }")
        XCTAssertEqual(slice(encoded.text, encoded.ranges[[3, 0]]), "e: null")
        XCTAssertEqual(slice(encoded.text, encoded.ranges[[4, 0]]), "f: { $lt: 1.5 }")
    }

    func testOrAtTheTop() {
        let group = FilterGroup(kind: .or, items: [
            .rule(FilterRule(path: "a", op: .eq, values: [.int(1)])),
            .group(FilterGroup(kind: .and, items: [
                .rule(FilterRule(path: "b", op: .gte, values: [.int(1)])),
                .rule(FilterRule(path: "b", op: .lt, values: [.int(9)])),
            ])),
        ])
        XCTAssertEqual(MongoQueryText.format(FilterModel.encode(group), style: .shellCompact), "{ $or: [{ a: 1 }, { b: { $gte: 1, $lt: 9 } }] }")
        roundTrip(group)
        let nestedAnd = FilterGroup(kind: .and, items: [.group(FilterGroup(kind: .and, items: [
            .rule(FilterRule(path: "a", op: .eq, values: [.int(1)])), .rule(FilterRule(path: "b", op: .eq, values: [.int(2)])),
        ]))])
        roundTrip(nestedAnd)
    }

    func testDisabledAndIncompleteRulesAreLeftOut() {
        let group = FilterGroup(kind: .and, items: [
            .rule(FilterRule(path: "a", op: .eq, values: [.int(1)], enabled: false)),
            .rule(FilterRule(path: "", op: .eq, values: [.int(1)])),
            .rule(FilterRule(path: "b", op: .between, values: [.int(1)])),
            .group(FilterGroup(kind: .or, items: [.rule(FilterRule(path: "c", op: .eq, values: [.int(1)], enabled: false))])),
            .rule(FilterRule(path: "d", op: .eq, values: [.int(4)])),
        ])
        let encoded = FilterModel.encode(group, style: .shellCompact)
        XCTAssertEqual(encoded.text, "{ d: 4 }")
        XCTAssertEqual(Set(encoded.ranges.keys), [[4]])
        XCTAssertEqual(FilterModel.encode(FilterGroup(kind: .or, items: [])), MongoObject())
    }

    func testWhatTheBuilderCannotShowIsNil() throws {
        for text in [
            "{ $expr: { $gt: ['$a', '$b'] } }",
            "{ $where: 'this.a > 1' }",
            "{ tags: { $elemMatch: { a: 1 } } }",
            "{ a: { $not: { $gt: 1 } } }",
            "{ a: { $mod: [2, 0] } }",
            "{ a: { $size: 3 } }",
            "{ a: { $exists: 1 } }",
            "{ a: { $gt: 1, b: 2 } }",
            "{ $or: [] }",
            "{ $text: { $search: 'x' } }",
            "{ status: 'a', $comment: 'x' }",
            "{ $or: [{ a: 1 }, { $expr: { $eq: [1, 1] } }] }",
            "{ $or: [{}, { a: 1 }] }",
            "{ a: { $eq: /x/ } }",
            "{ a: { $binary: { base64: 'AA==', subType: '00' } } }",
        ] {
            XCTAssertNil(FilterModel.decode(try MongoQueryText.parse(text).filter), text)
        }
    }

    func testTextOperatorsReadRegexes() throws {
        let filter = try MongoQueryText.parse("{ a: /^Ab\\.c/i, b: /x$/, c: /a.c/, d: { $regex: 'q', $options: 'i' } }").filter
        XCTAssertEqual(FilterModel.decode(filter), FilterGroup(kind: .and, items: [
            .rule(FilterRule(path: "a", op: .startsWith, values: [.string("Ab.c")], caseInsensitive: true)),
            .rule(FilterRule(path: "b", op: .endsWith, values: [.string("x")])),
            .rule(FilterRule(path: "c", op: .eq, values: [.regex(pattern: "a.c", options: "")])),
            .rule(FilterRule(path: "d", op: .contains, values: [.string("q")], caseInsensitive: true)),
        ]))
    }

    func testFragment() {
        let rule = FilterRule(path: "status", op: .eq, values: [.string("active")])
        XCTAssertEqual(FilterModel.fragment(rule).map { MongoQueryText.format($0, style: .shellCompact) }, "{ status: \"active\" }")
    }

    private func slice(_ text: String, _ range: Range<Int>?) -> String? {
        guard let range else { return nil }
        let utf16 = Array(text.utf16)
        return String(decoding: utf16[range], as: UTF16.self)
    }
}
