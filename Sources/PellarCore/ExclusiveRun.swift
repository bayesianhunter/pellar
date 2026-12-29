import Darwin
import Foundation

/// Lets one command at a time dispatch or observe a run. Separate from the short append lock.
/// The kernel releases the claim when the process exits.
package enum ExclusiveRun {
    package static func claim<T>(journal url: URL, busy: @autoclosure () -> any Error, _ body: () async throws -> T) async throws -> T {
        let path = url.resolvingSymlinksInPath().appendingPathExtension("resume.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw ReleaseJournalError(issues: ["Cannot open the run dispatch lock."]) }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == geteuid() else {
            throw ReleaseJournalError(issues: ["Invalid run dispatch lock."])
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw busy() }
        // Unlock explicitly: a forked child that has not exec'd yet shares this lock past close(fd).
        defer { flock(fd, LOCK_UN) }
        return try await body()
    }
}
