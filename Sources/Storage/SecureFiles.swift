import CryptoKit
import Darwin
import Domain
import Foundation

package struct WorkspacePaths: Sendable {
    package let root: URL

    package init(root requested: URL? = nil) throws {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        let override = ProcessInfo.processInfo.environment["SWITCHBOARD_HOME"]
        if requested == nil, let override, !override.hasPrefix("/") { throw Failure.invalidInput }
        let root = requested ?? override.map { URL(fileURLWithPath: $0, isDirectory: true) } ??
            support.appendingPathComponent("Codex Switchboard", isDirectory: true)
        guard root.isFileURL, root.path != "/", !root.lastPathComponent.isEmpty else { throw Failure.invalidInput }
        self.root = try SecureFiles.directory(root)
    }

    package var database: URL { root.appendingPathComponent("switchboard.sqlite3") }
    package var ownerLock: URL { root.appendingPathComponent("owner.lock") }

    package func home(_ id: UUID) throws -> URL {
        let runtimes = try SecureFiles.directory(root.appendingPathComponent("Profiles", isDirectory: true))
        return try SecureFiles.directory(runtimes.appendingPathComponent(id.uuidString, isDirectory: true))
    }

    package func activityLock(_ id: UUID) throws -> URL {
        let directory = try SecureFiles.directory(root.appendingPathComponent("Activity", isDirectory: true))
        return directory.appendingPathComponent(id.uuidString + ".lock")
    }
}

package enum SecureFiles {
    package static func directory(_ url: URL) throws -> URL {
        let path = url.standardizedFileURL.path
        var info = stat()
        if lstat(path, &info) == -1, errno == ENOENT {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        guard lstat(path, &info) == 0, info.st_uid == geteuid(),
              (info.st_mode & S_IFMT) == S_IFDIR, (info.st_mode & 0o077) == 0 else {
            throw Failure.integrity
        }
        guard let actual = canonicalPath(path) else { throw Failure.integrity }
        return URL(fileURLWithPath: actual, isDirectory: true)
    }

    package static func canonicalPath(_ path: String, allowMissingLeaf: Bool = false) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        if let pointer = realpath(path, nil) {
            defer { free(pointer) }
            return String(cString: pointer)
        }
        guard allowMissingLeaf, errno == ENOENT else { return nil }
        let url = URL(fileURLWithPath: path)
        guard !url.lastPathComponent.isEmpty,
              let parent = canonicalPath(url.deletingLastPathComponent().path) else { return nil }
        return parent == "/" ? parent + url.lastPathComponent : parent + "/" + url.lastPathComponent
    }

    package static func privateDescriptor(_ url: URL, flags: Int32) throws -> Int32 {
        let descriptor = open(url.path, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.integrity }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              (info.st_mode & S_IFMT) == S_IFREG, (info.st_mode & 0o077) == 0 else {
            close(descriptor)
            throw Failure.integrity
        }
        return descriptor
    }

    package static func read(_ url: URL, maxBytes: Int = 10 * 1024 * 1024) throws -> Data {
        guard url.isFileURL, url.path.hasPrefix("/") else { throw Failure.invalidInput }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.notFound }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size <= maxBytes else { throw Failure.invalidInput }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard data.count <= maxBytes else { throw Failure.invalidInput }
        return data
    }

    package static func writeAtomically(_ data: Data, to destination: URL, replacing expected: Data? = nil,
                                       permissions: mode_t = 0o600, creatingOnly: Bool = false) throws {
        guard destination.isFileURL, destination.path.hasPrefix("/") else { throw Failure.invalidInput }
        let folder = destination.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(".switchboard-" + UUID().uuidString)
        let fd = try privateDescriptor(temporary, flags: O_CREAT | O_EXCL | O_WRONLY)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            unlink(temporary.path)
        }
        try handle.write(contentsOf: data)
        guard fchmod(fd, permissions) == 0 else { throw Failure.integrity }
        try handle.synchronize()
        if let expected, try read(destination) != expected { throw Failure.conflict }
        if creatingOnly {
            guard link(temporary.path, destination.path) == 0 else {
                throw errno == EEXIST ? Failure.conflict : Failure.integrity
            }
        } else {
            guard rename(temporary.path, destination.path) == 0 else { throw Failure.integrity }
        }
        let folderFD = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if folderFD >= 0 {
            _ = fsync(folderFD)
            close(folderFD)
        }
    }
}

package final class FileLease: Sendable {
    private let descriptor: Int32

    package init(_ url: URL, shared: Bool = false) throws {
        let fd = try SecureFiles.privateDescriptor(url, flags: O_RDWR | O_CREAT)
        guard flock(fd, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            throw code == EWOULDBLOCK ? Failure.busy : Failure.integrity
        }
        descriptor = fd
    }

    package func relinquish() { _ = flock(descriptor, LOCK_UN) }

    deinit { close(descriptor) }
}

extension WorkspacePaths {
    package func cliProjectLease(cwd: String, project: Project?) throws -> FileLease? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // A launch from the unregistered home folder doesn't claim a project.
        if project == nil, cwd == SecureFiles.canonicalPath(home) { return nil }
        return try FileLease(projectLock(project?.path ?? cwd), shared: project?.sharedAccess == true)
    }

    package func projectLock(_ path: String) throws -> URL {
        let directory = try SecureFiles.directory(root.appendingPathComponent("Activity", isDirectory: true))
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(20).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("project-" + digest + ".lock")
    }
}
