import Foundation

#if canImport(Darwin)
import Darwin
#endif

/// A supervised process group, remembered so a later process of the harness can stop what outlived this one.
struct LeftoverProcessGroup: Codable, Sendable, Equatable {
    var groupID: Int32
    /// When the group's leader started, in microseconds since 1970. With the id it names one process for good.
    var leaderStartedAt: Int64
    /// When this was written down, on the same clock.
    var recordedAt: Int64

    /// `nil` where the platform can't say when a process started.
    init?(leader pid: Int32) {
        guard let started = Self.startTime(of: pid) else { return nil }
        groupID = pid
        leaderStartedAt = started
        recordedAt = Int64(Date().timeIntervalSince1970 * 1_000_000)
    }

    /// Kills what is left of the group, unless its id may have passed to somebody else's processes since.
    /// - Returns: Whether anything was killed.
    @discardableResult
    func kill() -> Bool {
        #if os(macOS)
        guard groupID > 1, isOurs else { return false }
        return Darwin.kill(-groupID, SIGKILL) == 0
        #else
        return false
        #endif
    }

    /// The id is still ours while the leader we started lives. Without its leader, the group is ours if a member
    /// started before the group was written down: the id can't have been free in between.
    private var isOurs: Bool {
        if let started = Self.startTime(of: groupID) { return started == leaderStartedAt }
        return Self.members(of: groupID).contains { member in
            Self.startTime(of: member).map { $0 >= leaderStartedAt && $0 <= recordedAt } ?? false
        }
    }

    private static func startTime(of pid: Int32) -> Int64? {
        #if os(macOS)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int64(info.pbi_start_tvsec) * 1_000_000 + Int64(info.pbi_start_tvusec)
        #else
        return nil
        #endif
    }

    private static func members(of groupID: Int32) -> [Int32] {
        #if os(macOS)
        var pids = [Int32](repeating: 0, count: 1024)
        let bytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(groupID), &pids, Int32(pids.count * MemoryLayout<Int32>.size))
        return bytes > 0 ? pids.prefix(Int(bytes) / MemoryLayout<Int32>.size).filter { $0 > 0 } : []
        #else
        return []
        #endif
    }
}
