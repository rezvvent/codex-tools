import Darwin
import Domain

enum TerminalProcess {
    static func run(_ path: String, arguments: [String], environment: [String: String]) throws -> Int32 {
        guard !arguments.contains(where: { $0.utf8.contains(0) }) else { throw Failure.invalidInput }
        let queue = kqueue()
        guard queue >= 0 else { throw Failure.transport }
        defer { close(queue) }

        let signals = [SIGHUP, SIGTERM, SIGINT]
        for number in signals {
            try watch(queue, id: UInt(number), filter: EVFILT_SIGNAL)
        }
        let interactive = isatty(STDIN_FILENO) == 1
        if interactive {
            try watch(queue, id: UInt(STDIN_FILENO), filter: EVFILT_VNODE, events: UInt32(NOTE_REVOKE))
        }
        let handlers = signals.map { signal($0, SIG_IGN) }
        defer {
            for (number, handler) in zip(signals, handlers) { signal(number, handler) }
        }

        let pid = try spawn(path, arguments: arguments, environment: environment, signals: signals)
        do {
            // A fast command can exit before the process filter is registered.
            var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD),
                                fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
            if kevent(queue, &change, 1, nil, 0, nil) == 0 {
                try waitForExit(queue, pid: pid, terminalRevoked: interactive && isatty(STDIN_FILENO) != 1)
            } else if errno != ESRCH {
                throw Failure.transport
            }
        } catch {
            kill(pid, SIGKILL)
            _ = try? reap(pid)
            throw error
        }
        return try reap(pid)
    }

    private static func spawn(_ path: String, arguments: [String], environment: [String: String],
                              signals: [Int32]) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw Failure.unavailable }
        defer { posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for number in signals { sigaddset(&defaults, number) }
        guard posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF)) == 0 else {
            throw Failure.unavailable
        }

        var argv = ([path] + arguments).map { strdup($0) } + [nil]
        var envp = environment.sorted { $0.key < $1.key }.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer {
            for case let item? in argv { free(item) }
            for case let item? in envp { free(item) }
        }
        var pid: pid_t = 0
        // Keep Codex in the foreground process group. The helper owns the close-on-exec leases.
        guard posix_spawn(&pid, path, nil, &attributes, &argv, &envp) == 0 else { throw Failure.unavailable }
        return pid
    }

    private static func watch(_ queue: Int32, id: UInt, filter: Int32, events: UInt32 = 0) throws {
        var change = kevent(ident: id, filter: Int16(filter), flags: UInt16(EV_ADD | EV_CLEAR),
                            fflags: events, data: 0, udata: nil)
        guard kevent(queue, &change, 1, nil, 0, nil) == 0 else { throw Failure.transport }
    }

    private static func waitForExit(_ queue: Int32, pid: pid_t, terminalRevoked: Bool) throws {
        let clock = ContinuousClock()
        var shutdown: ContinuousClock.Instant?
        if terminalRevoked {
            kill(pid, SIGHUP)
            shutdown = clock.now.advanced(by: .seconds(2))
        }
        while true {
            var event = kevent()
            let count: Int32
            if let shutdown {
                let remaining = clock.now.duration(to: shutdown)
                if remaining <= .zero {
                    kill(pid, SIGKILL)
                    return
                }
                let parts = remaining.components
                var timeout = timespec(tv_sec: Int(parts.seconds), tv_nsec: Int(parts.attoseconds / 1_000_000_000))
                count = kevent(queue, nil, 0, &event, 1, &timeout)
            } else {
                count = kevent(queue, nil, 0, &event, 1, nil)
            }
            if count == 0 {
                kill(pid, SIGKILL)
                return
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw Failure.transport
            }
            if event.filter == EVFILT_PROC { return }
            if shutdown == nil {
                let number = event.filter == EVFILT_SIGNAL ? Int32(event.ident) : SIGHUP
                kill(pid, number)
                if number != SIGINT { shutdown = clock.now.advanced(by: .seconds(2)) }
            }
        }
    }

    private static func reap(_ pid: pid_t) throws -> Int32 {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 {
            if errno != EINTR { throw Failure.transport }
        }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }
}
