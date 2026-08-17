#if os(iOS)
import Foundation
import BackgroundTasks

/// Guards `BGTask.setTaskCompleted` against being called twice — once from the normal completion path and
/// once from `expirationHandler` — which BGTaskScheduler treats as a programmer error.
///
/// Plain lock rather than actor isolation: the expiration handler can be invoked by the system on a queue
/// other than the one running the registration closure. Extracted from `ScheduledDebugExport.register()` so
/// every iOS background-task handler (the scheduled debug drop and the headless background catch-up sync)
/// shares the same double-completion protection.
final class TaskCompletionGuard {
    private let task: BGTask
    private let lock = NSLock()
    private var finished = false

    init(task: BGTask) { self.task = task }

    func finish(success: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        finished = true
        task.setTaskCompleted(success: success)
        // Break the retain cycle set up in `register()` (task -> expirationHandler closure -> self ->
        // task). The handler is useless once the task is completed, so drop it here; without this the
        // guard + task + closure leak until the system happens to release the task. Harmless to nil
        // after completion.
        task.expirationHandler = nil
    }
}
#endif