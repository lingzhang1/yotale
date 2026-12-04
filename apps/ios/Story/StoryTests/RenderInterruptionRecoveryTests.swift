import XCTest
import AVFoundation
@testable import Story

/// Prod 2026-12-03: "Rendering failed: exportFailed("Operation Interrupted")" after the phone locked mid-render.
/// The export is now retried after an interruption, and the run asks iOS 26 to keep going in the background.
final class RenderInterruptionRecoveryTests: XCTestCase {

    func testOperationInterruptedIsAnInterruption() {
        let e = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.operationInterrupted.rawValue)
        XCTAssertTrue(MediaEngineV1.isInterruption(e))
    }

    func testMediaServicesResetIsAnInterruption() {
        let e = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.mediaServicesWereReset.rawValue)
        XCTAssertTrue(MediaEngineV1.isInterruption(e))
    }

    func testWrappedInterruptionIsFound() {
        let inner = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.operationInterrupted.rawValue)
        let outer = NSError(domain: "Wrapper", code: 1, userInfo: [NSUnderlyingErrorKey: inner])
        XCTAssertTrue(MediaEngineV1.isInterruption(outer))
    }

    func testRealExportFailuresAreNotRetried() {
        XCTAssertFalse(MediaEngineV1.isInterruption(nil))
        // Other AV failures (e.g. operation not allowed) are not interruptions: retrying would fail again.
        XCTAssertFalse(MediaEngineV1.isInterruption(
            NSError(domain: AVFoundationErrorDomain, code: AVError.Code.operationNotAllowed.rawValue)))
        XCTAssertFalse(MediaEngineV1.isInterruption(NSError(domain: NSCocoaErrorDomain, code: 4)))
    }

    func testRetryBudgetIsBounded() {
        XCTAssertGreaterThan(MediaEngineV1.maxExportInterruptions, 0)
        XCTAssertLessThanOrEqual(MediaEngineV1.maxExportInterruptions, 5)
    }

    // MARK: - continued-processing progress

    func testPreRenderProgressMovesButStaysBelowRendering() {
        let early = CreationContinuedProcessing.fraction(for: .planning, elapsed: 5)
        let later = CreationContinuedProcessing.fraction(for: .planning, elapsed: 120)
        let veryLate = CreationContinuedProcessing.fraction(for: .preparing, elapsed: 3600)
        XCTAssertGreaterThan(early, 0)
        XCTAssertGreaterThan(later, early, "progress must keep moving or the system expires the task")
        XCTAssertLessThan(veryLate, 0.4, "an estimate never claims render progress")
    }

    func testRenderingProgressIsReal() {
        XCTAssertEqual(CreationContinuedProcessing.fraction(for: .rendering(progress: 0), elapsed: 999), 0.4, accuracy: 1e-9)
        XCTAssertEqual(CreationContinuedProcessing.fraction(for: .rendering(progress: 0.5), elapsed: 0), 0.7, accuracy: 1e-9)
        XCTAssertEqual(CreationContinuedProcessing.fraction(for: .rendering(progress: 1), elapsed: 0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(CreationContinuedProcessing.fraction(for: .rendering(progress: 7), elapsed: 0), 1.0, accuracy: 1e-9)
    }

    func testTerminalStates() {
        XCTAssertEqual(CreationContinuedProcessing.fraction(for: .idle, elapsed: 10), 0)
        XCTAssertEqual(CreationContinuedProcessing.fraction(for: .failed(message: "x"), elapsed: 10), 0)
        XCTAssertEqual(CreationContinuedProcessing.fraction(for: .cancelled, elapsed: 10), 0)
    }
}
