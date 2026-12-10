import Cocoa
import Foundation

public final class SingleInstanceManager {
    public static let shared = SingleInstanceManager()

    static let defaultNotificationName = Notification.Name("org.futo.voiceboy.reopen")
    static let defaultLockFilePath = (NSTemporaryDirectory() as NSString).appendingPathComponent("org.futo.voiceboy.instance.lock")

    /// Outcome of trying to take the kernel-level flock on the lock file.
    enum LockAttempt: Equatable {
        /// The lock file could not be opened (the app then runs anyway).
        case unavailable
        /// Lock acquired; the descriptor must stay open for the process lifetime.
        case acquired(fd: Int32)
        /// Another process holds the lock; its PID if the lock file contained one.
        case heldBy(pid: pid_t?)
    }

    private let notificationName: Notification.Name
    private var lockFd: Int32 = -1

    init(notificationName: Notification.Name = SingleInstanceManager.defaultNotificationName) {
        self.notificationName = notificationName
    }

    public func acquireSingleInstanceLock() -> Bool {
        return acquireSingleInstanceLock(
            lockFilePath: Self.defaultLockFilePath,
            bundleID: Bundle.main.bundleIdentifier ?? "org.futo.voiceboy"
        )
    }

    func acquireSingleInstanceLock(lockFilePath: String, bundleID: String) -> Bool {
        let currentPID = getpid()

        // 1. Check LaunchServices for another running instance of VoiceBoy
        if let existing = Self.otherRunningInstance(bundleID: bundleID, currentPID: currentPID) {
            notifyAndActivateExisting(app: existing)
            return false
        }

        // 2. Kernel-level flock lock file (protects direct binary launches and command-line GUI invocations)
        return handleLockAttempt(Self.attemptLock(at: lockFilePath, currentPID: currentPID))
    }

    static func otherRunningInstance(bundleID: String, currentPID: pid_t) -> NSRunningApplication? {
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.processIdentifier != currentPID }
    }

    /// Opens (creating if needed) the lock file and tries a non-blocking exclusive flock.
    /// On success the file's contents are replaced with `currentPID`.
    static func attemptLock(at lockFilePath: String, currentPID: pid_t) -> LockAttempt {
        let fd = open(lockFilePath, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return .unavailable }

        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            // Another instance holds the lock
            let holder = readHolderPID(fd: fd)
            close(fd)
            return .heldBy(pid: holder)
        }

        writePID(currentPID, to: fd)
        return .acquired(fd: fd)
    }

    static func readHolderPID(fd: Int32) -> pid_t? {
        var pidBuffer = [CChar](repeating: 0, count: 32)
        let bytesRead = read(fd, &pidBuffer, pidBuffer.count - 1)
        guard bytesRead > 0 else { return nil }
        return parsePID(String(cString: pidBuffer))
    }

    static func parsePID(_ text: String) -> pid_t? {
        return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func writePID(_ pid: pid_t, to fd: Int32) {
        ftruncate(fd, 0)
        lseek(fd, 0, SEEK_SET)
        let pidString = "\(pid)\n"
        pidString.withCString { ptr in
            _ = write(fd, ptr, strlen(ptr))
        }
    }

    private func handleLockAttempt(_ attempt: LockAttempt) -> Bool {
        switch attempt {
        case .unavailable:
            return true
        case .acquired(let fd):
            // Successfully acquired lock — persist file descriptor across process lifetime
            self.lockFd = fd
            registerReopenObserver()
            return true
        case .heldBy(let pid):
            handleExistingLockHolder(pid: pid)
            return false
        }
    }

    private func handleExistingLockHolder(pid: pid_t?) {
        if let existingApp = Self.runningApplication(pid: pid) {
            notifyAndActivateExisting(app: existingApp)
            return
        }
        // Broadcast reopen request across processes
        postReopenNotification()
    }

    static func runningApplication(pid: pid_t?) -> NSRunningApplication? {
        guard let pid = pid else { return nil }
        return NSRunningApplication(processIdentifier: pid)
    }

    /// Listen for reopen requests from duplicate launch attempts
    private func registerReopenObserver() {
        DistributedNotificationCenter.default().addObserver(
            forName: notificationName,
            object: nil,
            queue: .main
        ) { _ in
            DispatchQueue.main.async {
                AppDelegate.shared?.showMainWindow()
            }
        }
    }

    private func postReopenNotification() {
        DistributedNotificationCenter.default().postNotificationName(
            notificationName,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private func notifyAndActivateExisting(app: NSRunningApplication) {
        app.activate(options: [.activateIgnoringOtherApps])
        postReopenNotification()
    }
}
