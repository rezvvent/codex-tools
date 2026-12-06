#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Domain
import Foundation
import Gateway

enum LocalFiles {
    static func isIPAddress(_ host: String) -> Bool {
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        return inet_pton(AF_INET, host, &ipv4) == 1 || inet_pton(AF_INET6, host, &ipv6) == 1
    }

    static func secret(_ path: String) throws -> String {
        let data = try read(path, limit: 4098, privateFile: true)
        guard let value = String(data: data, encoding: .utf8) else { throw Failure.invalidInput }
        let key = value.trimmingCharacters(in: .newlines)
        guard Upstream.validCredential(key) else { throw Failure.invalidInput }
        return key
    }

    static func validateSecretFile(_ path: String) throws {
        let handle = try openFile(path, limit: 1_048_576, privateFile: true)
        try handle.close()
    }

    static func read(_ path: String, limit: Int, privateFile: Bool = false) throws -> Data {
        let handle = try openFile(path, limit: limit, privateFile: privateFile)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw Failure.invalidInput }
        return data
    }

    private static func openFile(_ path: String, limit: Int, privateFile: Bool) throws -> FileHandle {
        guard path.hasPrefix("/") else { throw Failure.invalidInput }
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw errno == ENOENT ? Failure.notFound : Failure.forbidden }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var details = stat()
        guard fstat(descriptor, &details) == 0, (details.st_mode & S_IFMT) == S_IFREG,
              details.st_size <= limit else { throw Failure.invalidInput }
        if privateFile {
            guard details.st_uid == geteuid(), details.st_mode & 0o077 == 0 else { throw Failure.forbidden }
        }
        return handle
    }

    static func stateFolder(_ path: String, create: Bool) throws -> URL {
        guard path.hasPrefix("/"), path != "/" else { throw Failure.invalidInput }
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        guard url.path != "/" else { throw Failure.invalidInput }
        if create, mkdir(url.path, 0o700) != 0, errno != EEXIST { throw Failure.forbidden }
        var details = stat()
        if lstat(url.path, &details) != 0 {
            if !create && errno == ENOENT { return url }
            throw Failure.forbidden
        }
        guard details.st_uid == geteuid(), details.st_mode & S_IFMT == S_IFDIR,
              details.st_mode & 0o077 == 0 else { throw Failure.forbidden }
        return url
    }

    static func lease(in folder: URL) throws -> FileHandle {
        let path = folder.appendingPathComponent("owner.lock").path
        let descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw Failure.forbidden }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var details = stat()
        guard fstat(descriptor, &details) == 0, details.st_uid == geteuid(), details.st_mode & S_IFMT == S_IFREG,
              details.st_mode & 0o077 == 0 else { throw Failure.forbidden }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        return handle
    }

    static func replace(_ data: Data, at destination: URL) throws {
        let folder = destination.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(".state-" + UUID().uuidString)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Failure.integrity }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { unlink(temporary.path) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, destination.path) == 0 else { throw Failure.integrity }
        let directory = open(folder.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY)
        if directory >= 0 {
            _ = fsync(directory)
            close(directory)
        }
    }
}
