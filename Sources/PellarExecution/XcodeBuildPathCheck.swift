import Darwin
import Foundation
import PellarCore

public struct XcodeBuildProcess: Sendable {
    public let pid: Int32
    public let arguments: [String]
    public let workingDirectory: String?

    public init(pid: Int32, arguments: [String], workingDirectory: String?) {
        self.pid = pid
        self.arguments = arguments
        self.workingDirectory = workingDirectory
    }
}

public struct XcodeBuildProcessSnapshot: Sendable {
    public let processes: [XcodeBuildProcess]
    public let unreadablePIDs: [Int32]
    public let unclassifiedPIDs: [Int32]
    public let enumerationSucceeded: Bool

    public init(processes: [XcodeBuildProcess], unreadablePIDs: [Int32] = [],
                unclassifiedPIDs: [Int32] = [], enumerationSucceeded: Bool = true) {
        self.processes = processes
        self.unreadablePIDs = unreadablePIDs
        self.unclassifiedPIDs = unclassifiedPIDs
        self.enumerationSucceeded = enumerationSucceeded
    }

    public static func running() -> Self {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return .init(processes: [], enumerationSucceeded: false) }
        var pids = [Int32](repeating: 0, count: Int(count) + 1024)
        let capacity = Int32(pids.count * MemoryLayout<Int32>.stride)
        let listed = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, capacity) }
        guard listed > 0 else { return .init(processes: [], enumerationSucceeded: false) }
        var processes: [XcodeBuildProcess] = []
        var unreadable: [Int32] = []
        var unclassified: [Int32] = []
        for pid in pids.prefix(Int(listed)) where pid > 0 && pid != getpid() {
            var info = proc_bsdinfo()
            errno = 0
            let metadataBytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info)))
            let metadataError = errno
            guard Int(metadataBytes) == MemoryLayout<proc_bsdinfo>.size else {
                if metadataFailureNeedsCoverageGap(bytesRead: metadataBytes, errorCode: metadataError),
                   !isConfirmedOutOfScope(pid) {
                    unclassified.append(pid)
                }
                continue
            }
            guard info.pbi_uid == getuid() else { continue }
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else {
                let name = withUnsafeBytes(of: info.pbi_name) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
                if name == "xcodebuild" { unreadable.append(pid) }
                continue
            }
            let executable = path.withUnsafeBytes { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            guard executable.hasSuffix("/xcodebuild") else { continue }
            var mib = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= 4 * 1024 * 1024 else {
                unreadable.append(pid)
                continue
            }
            var bytes = [UInt8](repeating: 0, count: size)
            guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0,
                  let arguments = decodeArguments(Array(bytes.prefix(size))) else {
                unreadable.append(pid)
                continue
            }
            var vnode = proc_vnodepathinfo()
            let read = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnode, Int32(MemoryLayout.size(ofValue: vnode)))
            let cwd: String? = read > 0 ? withUnsafeBytes(of: vnode.pvi_cdir.vip_path) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            } : nil
            processes.append(.init(pid: pid, arguments: arguments, workingDirectory: cwd))
        }
        return .init(processes: processes, unreadablePIDs: unreadable, unclassifiedPIDs: unclassified,
                     enumerationSucceeded: Int(listed) < pids.count)
    }

    static func metadataFailureNeedsCoverageGap(bytesRead: Int32, errorCode: Int32) -> Bool {
        // A vanished process cannot conflict; denial or a short read cannot
        // establish that the process belongs to another user or executable.
        !(bytesRead <= 0 && (errorCode == ESRCH || errorCode == ENOENT))
    }

    private static func isConfirmedOutOfScope(_ pid: Int32) -> Bool {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size else { return false }
        return canExcludeProcess(owner: info.kp_eproc.e_ucred.cr_uid, state: info.kp_proc.p_stat, currentUser: getuid())
    }

    static func canExcludeProcess(owner: uid_t, state: Int8, currentUser: uid_t) -> Bool {
        owner != currentUser || state == Int8(SZOMB)
    }

    static func decodeArguments(_ bytes: [UInt8]) -> [String]? {
        guard bytes.count > MemoryLayout<Int32>.size else { return nil }
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard count > 0, count <= 65536 else { return nil }
        var cursor = MemoryLayout<Int32>.size
        while cursor < bytes.count && bytes[cursor] != 0 { cursor += 1 }
        while cursor < bytes.count && bytes[cursor] == 0 { cursor += 1 }
        var arguments: [String] = []
        for _ in 0..<count {
            let start = cursor
            while cursor < bytes.count && bytes[cursor] != 0 { cursor += 1 }
            guard cursor < bytes.count, let value = String(bytes: bytes[start..<cursor], encoding: .utf8) else { return nil }
            arguments.append(value)
            cursor += 1
        }
        return arguments
    }
}

public struct XcodeBuildPathCheck: Sendable {
    public struct Conflict: Sendable {
        public let path: String
        public let otherPath: String
        public let pid: Int32?

        var json: JSONValue {
            .object(["path": .string(path), "otherPath": .string(otherPath),
                     "pid": pid.map { .int(Int($0)) } ?? .null])
        }
    }

    public let conflicts: [Conflict]
    public let coverageGaps: [String]
    public let workingPaths: [String]
    public let packageCachePath: String?
    public var status: String { !conflicts.isEmpty ? "blocked" : coverageGaps.isEmpty ? "pass" : "unknown" }
    public var json: [String: JSONValue] {
        ["status": .string(status), "conflicts": .array(conflicts.map(\.json)),
         "coverageGaps": .array(coverageGaps.map(JSONValue.string)),
         "workingPaths": .array(workingPaths.map(JSONValue.string)),
         "packageCachePath": packageCachePath.map(JSONValue.string) ?? .null,
         "scope": .string("Current-user Xcode process snapshot and local path layout; not a scheduling lock or script analysis."),
         "startsXcode": .bool(false), "remoteWrites": .bool(false)]
    }

    public func requireNoConflict() throws {
        guard conflicts.isEmpty else {
            throw OpsError(code: .configurationError,
                message: "Xcode working paths conflict. Use separate DerivedData and cloned source-package directories; share only the native package cache.",
                details: json)
        }
    }

    public static func inspect(
        arguments: [String], workingDirectory: String,
        snapshot: XcodeBuildProcessSnapshot = .running()
    ) -> Self {
        let own = Layout(arguments, cwd: workingDirectory)
        var gaps = own.gaps
        var conflicts: [Conflict] = []
        if !snapshot.enumerationSucceeded { gaps.append("Process enumeration unavailable.") }
        if !snapshot.unreadablePIDs.isEmpty {
            gaps.append("Unreadable Xcode PIDs: " + snapshot.unreadablePIDs.map(String.init).joined(separator: ", "))
        }
        if !snapshot.unclassifiedPIDs.isEmpty {
            gaps.append("Owner/executable metadata unavailable for \(snapshot.unclassifiedPIDs.count) enumerated processes; retry with process inspection access.")
        }
        if let cache = own.cache {
            for path in own.working where overlaps(path, cache) {
                conflicts.append(.init(path: path.path, otherPath: cache.path, pid: nil))
            }
        }
        if let derived = own.derived, let packages = own.packages,
           derived.comparisonKey == packages.comparisonKey || derived.comparisonKey.hasPrefix(packages.comparisonKey + "/") {
            conflicts.append(.init(path: derived.path, otherPath: packages.path, pid: nil))
        }
        for process in snapshot.processes {
            guard !process.arguments.contains(where: {
                ["-exportArchive", "-exportNotarizedApp", "-create-xcframework", "-version", "-help"].contains($0)
            }) else { continue }
            let other = Layout(process.arguments, cwd: process.workingDirectory)
            if !other.gaps.isEmpty { gaps.append("PID \(process.pid): " + other.gaps.joined(separator: " ")) }
            for path in own.working {
                for peer in other.working + [other.cache].compactMap({ $0 }) where overlaps(path, peer) {
                    conflicts.append(.init(path: path.path, otherPath: peer.path, pid: process.pid))
                }
            }
            if let cache = own.cache {
                for peer in other.working where overlaps(cache, peer) {
                    conflicts.append(.init(path: cache.path, otherPath: peer.path, pid: process.pid))
                }
            }
            if own.derived == nil, other.derived == nil,
               let container = own.container, container.comparisonKey == other.container?.comparisonKey {
                conflicts.append(.init(path: container.path, otherPath: container.path, pid: process.pid))
            }
        }
        return .init(conflicts: conflicts, coverageGaps: gaps, workingPaths: own.working.map(\.path), packageCachePath: own.cache?.path)
    }

    private struct CanonicalPath {
        let path: String
        let comparisonKey: String
        let caseSensitivityKnown: Bool
    }

    private static func overlaps(_ a: CanonicalPath, _ b: CanonicalPath) -> Bool {
        a.comparisonKey == b.comparisonKey || a.comparisonKey.hasPrefix(b.comparisonKey + "/")
            || b.comparisonKey.hasPrefix(a.comparisonKey + "/")
    }

    private static func canonicalPath(_ url: URL) -> CanonicalPath {
        var ancestor = url.standardizedFileURL
        var missing: [String] = []
        // Resolve an existing ancestor so creating a cache directory cannot
        // change the identity of a path through /tmp or another symlink.
        while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            missing.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        let resolvedAncestor = ancestor.resolvingSymlinksInPath()
        var result = resolvedAncestor
        for component in missing.reversed() { result.appendPathComponent(component) }
        let caseSensitive = try? resolvedAncestor.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        let key = caseSensitive == false
            ? result.path.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            : result.path
        return .init(path: result.path, comparisonKey: key.precomposedStringWithCanonicalMapping,
                     caseSensitivityKnown: caseSensitive != nil)
    }

    private struct Layout {
        let derived: CanonicalPath?
        let packages: CanonicalPath?
        let cache: CanonicalPath?
        let container: CanonicalPath?
        var gaps: [String] = []
        var working: [CanonicalPath] { [derived, packages].compactMap { $0 } }

        init(_ arguments: [String], cwd: String?) {
            var issues: [String] = []
            func path(_ flag: String) -> CanonicalPath? {
                let indexes = arguments.indices.filter { arguments[$0] == flag }
                guard let index = indexes.first else { return nil }
                guard indexes.count == 1, index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-") else {
                    issues.append("Ambiguous \(flag).")
                    return nil
                }
                let value = arguments[index + 1]
                guard value.hasPrefix("/") || cwd?.hasPrefix("/") == true else {
                    issues.append("Cannot resolve relative \(flag) without process working directory.")
                    return nil
                }
                let resolved = XcodeBuildPathCheck.canonicalPath(URL(fileURLWithPath: value,
                    relativeTo: cwd.map { URL(fileURLWithPath: $0, isDirectory: true) }))
                if !resolved.caseSensitivityKnown { issues.append("Cannot determine volume case sensitivity for \(flag).") }
                return resolved
            }
            derived = path("-derivedDataPath")
            packages = path("-clonedSourcePackagesDirPath") ?? derived.map {
                XcodeBuildPathCheck.canonicalPath(URL(fileURLWithPath: $0.path).appendingPathComponent("SourcePackages"))
            }
            cache = path("-packageCachePath")
            container = path("-workspace") ?? path("-project")
            if derived == nil { issues.append("Default DerivedData location is not resolved; only same-container default conflicts can be identified.") }
            gaps = issues
        }
    }
}
