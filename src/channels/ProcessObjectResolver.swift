// equmaczer — Copyright (C) 2026 obtentio. Licensed under the GNU GPL v3 (see LICENSE).
import AppKit
import CoreAudio
import Darwin
import Foundation

/// D2: resolves bundle IDs to live Core Audio process object
/// IDs — the currency `CATapDescription` exclusions and per-app
/// mixer slots are paid in. Same permission-free process-object
/// enumeration as ChannelController, without the running filter:
/// the tap excludes the process itself, playing or not. Apps that
/// are not running resolve to nothing (there is nothing to exclude
/// until they exist).
enum ProcessObjectResolver {
    struct ProcessEntry: Equatable {
        let objectID: AudioObjectID
        let bundleID: String
        let responsibleBundleID: String?
    }

    // shortcut: private libsystem call (stable since 10.14, used by audio routers); nil if it ever disappears.
    nonisolated private static let responsiblePIDLookup: (@convention(c) (pid_t) -> pid_t)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
    }()

    /// Returns the responsible owner PID when `pid` is a helper (e.g. WebKit.GPU),
    /// or `nil` when `pid` is its own owner or the lookup is unavailable.
    nonisolated static func responsiblePID(for pid: pid_t) -> pid_t? {
        guard let lookup = responsiblePIDLookup else { return nil }
        let owner = lookup(pid)
        return (owner > 0 && owner != pid) ? owner : nil
    }

    /// Pure matching helper: a process matches if its own bundle ID is wanted
    /// OR its responsible owner app's bundle ID is wanted. That way targeting
    /// `com.apple.Safari` selects Safari's `com.apple.WebKit.GPU` helper without
    /// touching Mail's or Messages' helpers.
    nonisolated static func matchingObjectIDs(
        forBundleIDs wanted: Set<String>,
        in entries: [ProcessEntry]
    ) -> [AudioObjectID] {
        guard !wanted.isEmpty else { return [] }
        return entries.compactMap { entry in
            if wanted.contains(entry.bundleID) { return entry.objectID }
            if let owner = entry.responsibleBundleID, wanted.contains(owner) { return entry.objectID }
            return nil
        }
    }

    nonisolated static func objectIDs(forBundleIDs wanted: Set<String>) -> [AudioObjectID] {
        guard !wanted.isEmpty else { return [] }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else { return [] }
        var objects = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }

        var entries: [ProcessEntry] = []
        entries.reserveCapacity(objects.count)
        for object in objects {
            var bundleAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var bundleID: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(object, &bundleAddress, 0, nil, &bundleSize, &bundleID) == noErr,
                  let cfBundleID = bundleID?.takeRetainedValue()
            else { continue }

            var responsibleBundle: String?
            var pidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            if AudioObjectGetPropertyData(object, &pidAddress, 0, nil, &pidSize, &pid) == noErr,
               let ownerPID = responsiblePID(for: pid),
               let ownerApp = NSRunningApplication(processIdentifier: ownerPID) {
                responsibleBundle = ownerApp.bundleIdentifier
            }

            entries.append(ProcessEntry(
                objectID: object,
                bundleID: cfBundleID as String,
                responsibleBundleID: responsibleBundle
            ))
        }
        return matchingObjectIDs(forBundleIDs: wanted, in: entries)
    }
}
