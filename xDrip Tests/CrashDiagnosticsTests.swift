//
//  CrashDiagnosticsTests.swift
//  xdripTests
//
//  Created by Paul Plant on 15/11/2026.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Foundation
import XCTest
@testable import xdrip

final class CrashDiagnosticsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testMissingAndCorruptCacheYieldNoCrashes() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertTrue(try CrashDiagnosticReport.load(from: file).crashes.isEmpty)
        try Data("incomplete JSON".utf8).write(to: file)
        XCTAssertTrue(try CrashDiagnosticReport.load(from: file).crashes.isEmpty)
    }

    func testStandaloneMetricKitStackPreservesSymbolicationFields() throws {
        let tree = try XCTUnwrap(CrashDiagnosticReport.StackTree(data: Data("""
        {
          "callStackPerThread": true,
          "callStacks": [{"threadAttributed": true, "callStackRootFrames": [{
            "binaryName": "xdrip", "binaryUUID": "70B89F27-1634-3580-A695-57CDB41D7743",
            "address": 4294967424, "offsetIntoBinaryTextSegment": 128
          }]}]
        }
        """.utf8)))
        let crash = try makeCrash(build: "4238", tree: tree)
        let frame = try XCTUnwrap(crash.summary.appFrames.first)
        XCTAssertEqual(frame.binaryUUID, "70B89F27-1634-3580-A695-57CDB41D7743")
        XCTAssertEqual(frame.address, 4294967424)
        XCTAssertEqual(frame.offsetIntoBinaryTextSegment, 128)
        XCTAssertEqual(crash.technicalDetails.callStackTree?.callStacks.first?.threadAttributed, true)
    }

    func testRoundTripPreservesCrashBuildAndSymbolicationFields() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let tree = try XCTUnwrap(CrashDiagnosticReport.StackTree(data: Data("""
        {
          "callStackTree": {
            "callStackPerThread": true,
            "callStacks": [
              {"threadAttributed": false, "callStackRootFrames": [{"binaryName":"xdrip", "address":112}]},
              {"threadAttributed": true, "callStackRootFrames": [{"binaryName":"libswiftCore.dylib", "subFrames":[
                {"binaryName":"xdrip", "binaryUUID":"70B89F27-1634-3580-A695-57CDB41D7743", "address":4294967424,
                 "offsetIntoBinaryTextSegment":128, "exceptionMessage":"must not be exported"}
              ]}]}
            ]
          }
        }
        """.utf8)))
        var report = CrashDiagnosticReport()
        let crash = try makeCrash(build: "4236", tree: tree)
        let snapshot = try XCTUnwrap(report.merge([crash], now: now, appExecutable: "xdrip").first)
        let text = String(decoding: snapshot.data, as: UTF8.self)
        XCTAssertFalse(text.contains("must not be exported"))
        XCTAssertLessThan(try XCTUnwrap(text.range(of: "\"summary\"")).lowerBound,
                          try XCTUnwrap(text.range(of: "\"technicalDetails\"")).lowerBound)
        try snapshot.data.write(to: file, options: .atomic)

        var restored = try CrashDiagnosticReport.load(from: file)
        let nextBuildCrash = try makeCrash(build: "4237", ended: now.addingTimeInterval(10))
        _ = restored.merge([nextBuildCrash], now: now.addingTimeInterval(10), appExecutable: "xdrip")
        XCTAssertEqual(restored.crashes.map(\.summary.appBuild), ["4237", "4236"])
        let previous = try XCTUnwrap(restored.crashes.last)
        XCTAssertEqual(previous.summary.appFrames.map(\.address), [4294967424])
        XCTAssertEqual(previous.summary.appFrames.first?.binaryUUID, "70B89F27-1634-3580-A695-57CDB41D7743")
        XCTAssertEqual(previous.summary.appFrames.first?.offsetIntoBinaryTextSegment, 128)
        XCTAssertEqual(previous.summary.architecture, "arm64")
        XCTAssertEqual(previous.summary.reportingWindowEnd, now)
        XCTAssertEqual(previous.summary.receivedAt, now.addingTimeInterval(60))
        XCTAssertEqual(previous.technicalDetails.callStackTree?.callStacks.count, 2)
    }

    func testDuplicateDeliveryAndRetentionPublishOnlyRecentDistinctCrashes() throws {
        let newest = try makeCrash(build: "5")
        let replay = try makeCrash(build: "5", received: now.addingTimeInterval(120))
        let older = try (1...4).map { age in
            try makeCrash(build: String(5 - age), ended: now.addingTimeInterval(-Double(age) * 60))
        }
        let expired = try makeCrash(build: "0", ended: now.addingTimeInterval(-CrashDiagnosticReport.retention))
        var report = CrashDiagnosticReport()
        let snapshots = report.merge([expired, newest, replay] + older, now: now, appExecutable: "xdrip")
        XCTAssertEqual(report.crashes.map(\.summary.appBuild), ["5", "4", "3"])
        XCTAssertEqual(report.crashes.first?.summary.receivedAt, newest.summary.receivedAt)
        let oldestExpiry = now.addingTimeInterval(CrashDiagnosticReport.retention - 120)
        XCTAssertEqual(snapshots.first?.expiresAt, oldestExpiry)
        let remaining = try XCTUnwrap(snapshots.first { $0.expiresAt > oldestExpiry })
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(CrashDiagnosticReport.self, from: remaining.data).crashes.map(\.summary.appBuild), ["5", "4"])
        XCTAssertTrue(report.merge([], now: now.addingTimeInterval(CrashDiagnosticReport.retention), appExecutable: "xdrip").isEmpty)
    }

    func testOversizedNewestCrashKeepsSummaryAndMarkedFrames() throws {
        let frame = CrashDiagnosticReport.Frame(binaryName: "xdrip", binaryUUID: UUID().uuidString,
                                                address: 4294967424, offsetIntoBinaryTextSegment: 128)
        let tree = try XCTUnwrap(CrashDiagnosticReport.StackTree(data: Data("{\"callStackTree\":{\"callStacks\":[]}}".utf8)))
        var oversized = tree
        oversized.callStacks = [.init(threadAttributed: true, callStackRootFrames: Array(repeating: frame, count: 4_000))]
        let crash = try makeCrash(build: "4236", tree: oversized)
        var report = CrashDiagnosticReport()
        let snapshot = try XCTUnwrap(report.merge([crash], now: now, appExecutable: "xdrip").first)
        XCTAssertLessThanOrEqual(snapshot.data.count, CrashDiagnosticReport.maximumBytes)
        XCTAssertEqual(report.crashes.first?.summary.stackTruncated, true)
        XCTAssertEqual(report.crashes.first?.summary.appFrames.count, 5)
        XCTAssertEqual(report.crashes.first?.technicalDetails.markedCrashFrames?.first?.binaryUUID, frame.binaryUUID)
        XCTAssertNil(report.crashes.first?.technicalDetails.callStackTree)
        _ = report.merge([crash], now: now, appExecutable: "xdrip")
        XCTAssertEqual(report.crashes.count, 1)
    }

    private func makeCrash(build: String, ended: Date? = nil, received: Date? = nil,
                           tree: CrashDiagnosticReport.StackTree? = nil) throws -> CrashDiagnosticReport.Crash {
        let end = ended ?? now
        let summary = CrashDiagnosticReport.Summary(
            appVersion: "7.3.0", appBuild: build, iOSVersion: "iOS 16.7", deviceModel: "iPhone10,1", architecture: "arm64",
            reportingWindowStart: end.addingTimeInterval(-60), reportingWindowEnd: end,
            receivedAt: received ?? end.addingTimeInterval(60), exceptionType: 6, exceptionCode: 1, signal: 5,
            terminationReason: "SIGNAL 5"
        )
        return try CrashDiagnosticReport.Crash(summary: summary, tree: tree, appExecutable: "xdrip")
    }
}
