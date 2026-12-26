import Foundation
import Darwin
import SafarierCore

/// The helper owns the temporary instance. Pipe EOF also covers crashes and SIGKILL.
public final class ContainerNetwork {
    public let proxy: ProxySettings
    private let helper = Process()
    private let lifetime = Pipe()
    private var inherited: (fd: Int32, pid: pid_t)?
    private var stopped = false

    // A language change re-execs this process. Keep the same lease and egress across execv.
    public func prepareForRelaunch() throws {
        let fd = lifetime.fileHandleForWriting.fileDescriptor
        guard fcntl(fd, F_SETFD, 0) == 0 else { throw ProxyConnectionError.connection }
        setenv("SAFARIER_CONTAINER_LEASE", "\(fd):\(helper.processIdentifier):\(proxy.port)", 1)
    }

    public static func available() -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/local/bin/container")
        process.arguments = ["network", "list", "--format", "json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
            return rows.compactMap { $0["id"] as? String }.filter { $0 != "default" }.sorted()
        } catch { return [] }
    }

    public init(_ network: String) throws {
        let env = ProcessInfo.processInfo.environment
        if let lease = env["SAFARIER_CONTAINER_LEASE"] {
            unsetenv("SAFARIER_CONTAINER_LEASE")
            let parts = lease.split(separator: ":")
            guard parts.count == 3, let fd = Int32(parts[0]), fd > 2, let pid = pid_t(parts[1]), pid > 0,
                  let port = Int(parts[2]), (1...65535).contains(port), fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  waitpid(pid, nil, WNOHANG) == 0 else { throw ProxyConnectionError.connection }
            inherited = (fd, pid)
            proxy = ProxySettings(name: network, kind: .socks5, host: "127.0.0.1", port: port)
            return
        }
        let root = env["MCP_SERVER_ROOT"] ?? NSHomeDirectory() + "/github/windpro-org/multi-env-mcp-controller"
        let python = env["MCP_SERVER_PYTHON"] ?? NSHomeDirectory() + "/miniforge3/envs/soft3.13/bin/python"
        helper.executableURL = URL(fileURLWithPath: python)
        helper.arguments = ["-IB", root + "/browser/scripts/safarier_network.py", network]
        helper.standardInput = lifetime
        let ready = Pipe()
        helper.standardOutput = ready
        helper.standardError = FileHandle.standardError
        try helper.run()
        let data = ready.fileHandleForReading.availableData
        guard let port = Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(port), helper.isRunning else {
            try? lifetime.fileHandleForWriting.close()
            helper.waitUntilExit()
            throw ProxyConnectionError.connection
        }
        proxy = ProxySettings(name: network, kind: .socks5, host: "127.0.0.1", port: port)
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        if let inherited {
            close(inherited.fd)
            while waitpid(inherited.pid, nil, 0) == -1 && errno == EINTR {}
            return
        }
        try? lifetime.fileHandleForWriting.close()
        helper.waitUntilExit()
    }

    deinit { stop() }
}
