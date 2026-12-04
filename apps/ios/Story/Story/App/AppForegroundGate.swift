import UIKit

// AppForegroundGate — "wait until YoTale is in the foreground again".
//
// Used by the render path after iOS interrupted an export (app left / screen locked): the export can only run
// with the GPU, which a backgrounded iPhone app does not get, so retrying before the user comes back would just
// fail again. Returns at once when the app is already active. Polls `applicationState` (cheap, main actor) so it
// needs no observer bookkeeping and cannot miss a notification posted before it started waiting.
enum AppForegroundGate {
    /// How often the state is checked while waiting.
    static let pollInterval: TimeInterval = 0.5

    static func waitUntilActive(shouldCancel: (() -> Bool)? = nil) async {
        while true {
            if shouldCancel?() == true || Task.isCancelled { return }
            let active = await MainActor.run { UIApplication.shared.applicationState == .active }
            if active { return }
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
    }
}
