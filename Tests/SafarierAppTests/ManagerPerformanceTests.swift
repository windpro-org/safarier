import XCTest
import Darwin
import SafarierCore
@testable import SafarierNetwork
@testable import Safarier

@MainActor
final class ManagerPerformanceTests: XCTestCase {
    func testLogTailIsBoundedAndRespectsLaunchOffset() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("log-tail-\(UUID())")
        defer { try? FileManager.default.removeItem(at: url) }
        let previous = Data("上次运行的日志\n".utf8)
        let current = "第一行\n第二行\n第三行\n"
        try (previous + Data(current.utf8)).write(to: url)
        XCTAssertEqual(ManagerModel.logTail(url, from: UInt64(previous.count), maxLines: 2), "第二行\n第三行")
        XCTAssertNil(ManagerModel.logTail(url, from: UInt64(previous.count + current.utf8.count)))
        XCTAssertNil(ManagerModel.logTail(url, from: UInt64.max))
        XCTAssertNil(ManagerModel.logTail(url, from: 0, maxLines: 0))

        let hugeLine = String(repeating: "中", count: 100_000)
        try Data((hugeLine + "\n最后错误\n").utf8).write(to: url)
        XCTAssertEqual(ManagerModel.logTail(url, from: 0), "最后错误", "截断的首行不混入诊断")
        try Data(hugeLine.utf8).write(to: url)
        let tail = try XCTUnwrap(ManagerModel.logTail(url, from: 0))
        XCTAssertLessThanOrEqual(tail.utf8.count, 64 * 1024 + 3, "没有换行的日志也受字节预算限制")
        XCTAssertTrue(tail.hasSuffix("中"), "截到 UTF-8 字符中间仍保留后续文本")
    }
}
