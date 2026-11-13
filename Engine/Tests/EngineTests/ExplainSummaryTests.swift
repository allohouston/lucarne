import XCTest
@testable import Engine

final class ExplainSummaryTests: XCTestCase {
    func testIndexScanWithFetchAndLimit() {
        let summary = ExplainSummary(explain: [
            "queryPlanner": [
                "winningPlan": [
                    "stage": "LIMIT",
                    "inputStage": ["stage": "FETCH", "inputStage": ["stage": "IXSCAN", "indexName": "email_1"]],
                ],
                "rejectedPlans": [["stage": "COLLSCAN"]],
            ],
            "executionStats": ["nReturned": 3, "totalDocsExamined": 3, "totalKeysExamined": 3, "executionTimeMillis": 1],
        ])
        XCTAssertEqual(summary.stages, ["LIMIT", "FETCH", "IXSCAN"])
        XCTAssertEqual(summary.indexes, ["email_1"])
        XCTAssertFalse(summary.collectionScan)
        XCTAssertEqual(summary.rejectedPlans, 1)
        XCTAssertEqual(summary.returned, 3)
        XCTAssertEqual(summary.examinedPerReturned, 1)
    }

    func testCollectionScanUnderTheSlotBasedEngine() {
        let summary = ExplainSummary(explain: [
            "queryPlanner": ["winningPlan": ["queryPlan": ["stage": "COLLSCAN"], "slotBasedPlan": ["stages": "…"]]],
            "executionStats": ["nReturned": 2, "totalDocsExamined": ["$numberLong": "10000"], "executionTimeMillis": 42],
        ])
        XCTAssertEqual(summary.stages, ["COLLSCAN"])
        XCTAssertTrue(summary.collectionScan)
        XCTAssertEqual(summary.docsExamined, 10000)
        XCTAssertEqual(summary.examinedPerReturned, 5000)
        XCTAssertNil(summary.keysExamined)
    }

    func testShardsAndOrBranches() {
        let summary = ExplainSummary(explain: [
            "queryPlanner": [
                "winningPlan": [
                    "stage": "SHARD_MERGE",
                    "shards": [
                        ["shardName": "a", "winningPlan": ["stage": "OR", "inputStages": [
                            ["stage": "IXSCAN", "indexName": "x_1"], ["stage": "IXSCAN", "indexName": "y_1"],
                        ]]],
                        ["shardName": "b", "winningPlan": ["queryPlan": ["stage": "COLLSCAN"]]],
                    ],
                ],
            ],
        ])
        XCTAssertEqual(summary.stages, ["SHARD_MERGE", "OR", "IXSCAN", "IXSCAN", "COLLSCAN"])
        XCTAssertEqual(summary.indexes, ["x_1", "y_1"])
        XCTAssertTrue(summary.collectionScan)
        XCTAssertNil(summary.returned)
    }
}
