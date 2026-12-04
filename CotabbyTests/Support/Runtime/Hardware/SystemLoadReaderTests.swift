import Darwin
import Foundation
import XCTest
@testable import Cotabby

/// Pins the kernel-to-sample mapping (pages to bytes, speculative pages taken out of free) and that
/// the live read works on the Mac running the tests.
final class SystemLoadReaderTests: XCTestCase {
    func test_theLiveReaderReadsThisMac() throws {
        let sample = try XCTUnwrap(SystemLoadReader.read())
        XCTAssertEqual(sample.physicalMemoryBytes, ProcessInfo.processInfo.physicalMemory)
        XCTAssertGreaterThan(sample.pageSizeBytes, 0)
        XCTAssertGreaterThan(sample.cumulativeCompressions + sample.compressorOccupiedBytes + sample.freeBytes, 0)
        XCTAssertLessThanOrEqual(sample.freeBytes + sample.speculativeBytes, sample.physicalMemoryBytes)
        XCTAssertNotNil(sample.cpuTicks)
    }

    func test_theReaderMapsKernelCountersToBytes() {
        var vm = vm_statistics64()
        vm.free_count = 1_000
        vm.speculative_count = 200
        vm.purgeable_count = 50
        vm.external_page_count = 400
        vm.compressor_page_count = 3_000
        vm.compressions = 123_456
        vm.swapouts = 789
        var swap = xsw_usage()
        swap.xsu_used = 5
        swap.xsu_total = 10
        let sample = SystemLoadReader.sample(
            vm: vm, swap: swap, pageSize: 16_384, physicalMemory: 1 << 30, timestamp: Date(timeIntervalSince1970: 0)
        )
        XCTAssertEqual(sample.freeBytes, 800 * 16_384, "free excludes the speculative pages")
        XCTAssertEqual(sample.speculativeBytes, 200 * 16_384)
        XCTAssertEqual(sample.purgeableBytes, 50 * 16_384)
        XCTAssertEqual(sample.fileBackedBytes, 400 * 16_384)
        XCTAssertEqual(sample.compressorOccupiedBytes, 3_000 * 16_384)
        XCTAssertEqual(sample.cumulativeCompressions, 123_456)
        XCTAssertEqual(sample.cumulativeSwapouts, 789)
        XCTAssertEqual(sample.swapUsedBytes, 5)
        XCTAssertEqual(sample.swapTotalBytes, 10)
    }
}
