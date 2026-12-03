#!/usr/bin/env swift
import Darwin
import Foundation
import IOKit.ps

// Diagnostic sampler. CPU and memory apply to the selected process. Battery
// percentage and thermal state apply to the whole computer. External media
// services, the WindowServer and power draw need separate measurement.
//
// xcrun swift scripts/sample-playback.swift 12345 1800 5 frames-h264 'clip hash, build, Mac, display, route'
// xcrun swift scripts/sample-playback.swift idle 1800 5 idle 'same Mac and display'
// One JSON object per line: first run metadata, then cumulative counters.
struct Reading: Encodable {
    let elapsedSeconds: Double
    let processUserSeconds: Double?
    let processSystemSeconds: Double?
    let processPhysicalFootprintBytes: UInt64?
    let processPackageIdleWakeups: UInt64?
    let processInterruptWakeups: UInt64?
    let batteryPercent: Int?
    let powerSource: String?
    let lowPowerMode: Bool
    let thermalState: String
}

struct Run: Encodable {
    let caseLabel: String
    let processID: pid_t?
    let startedAt: Date
    let operatingSystem: String
    let intervalSeconds: Double
    let userObservations: String
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(EXIT_FAILURE)
}

func emit(_ value: some Encodable) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    var data = try encoder.encode(value)
    data.append(0x0a)
    try FileHandle.standardOutput.write(contentsOf: data)
}

func usage(for pid: pid_t) -> rusage_info_v2? {
    var info = rusage_info_v2()
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
        }
    }
    return status == 0 ? info : nil
}

func powerSource() -> (name: String?, batteryPercent: Int?) {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
        return (nil, nil)
    }
    let sourceName = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
    for source in sources {
        guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
              description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              let current = description[kIOPSCurrentCapacityKey] as? Int,
              let maximum = description[kIOPSMaxCapacityKey] as? Int,
              maximum > 0 else { continue }
        return (sourceName, Int((100 * Double(current) / Double(maximum)).rounded()))
    }
    return (sourceName, nil)
}

func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
    switch state {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
}

let args = CommandLine.arguments
guard args.count == 6,
      let seconds = Double(args[2]), seconds.isFinite, seconds > 0,
      let interval = Double(args[3]), interval.isFinite, interval >= 1, interval <= seconds else {
    fail("Usage: xcrun swift scripts/sample-playback.swift PID|idle DURATION_SECONDS INTERVAL_SECONDS CASE_LABEL OBSERVATIONS")
}
let pid = args[1] == "idle" ? nil : pid_t(args[1])
guard args[1] == "idle" || (pid ?? 0) > 0 else { fail("Expected a positive PID or idle.") }
let initial = pid.flatMap(usage)
if pid != nil && initial == nil { fail("Could not read the selected process.") }

// libproc CPU counters use Mach absolute-time units. Apple Silicon hardware
// clocks can have a timebase other than one tick per nanosecond.
var timebase = mach_timebase_info_data_t()
guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom != 0 else {
    fail("Could not read the host clock timebase.")
}
let secondsPerTick = Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
let process = ProcessInfo.processInfo
try emit(Run(caseLabel: args[4], processID: pid, startedAt: Date(),
             operatingSystem: process.operatingSystemVersionString, intervalSeconds: interval,
             userObservations: args[5]))
let started = process.systemUptime
var nextSample = 0.0
while true {
    let snapshot = pid.flatMap(usage)
    guard initial?.ri_proc_start_abstime == snapshot?.ri_proc_start_abstime else {
        fail("Selected process exited or its PID was reused. Run is incomplete.")
    }
    let power = powerSource()
    let elapsed = process.systemUptime - started
    try emit(Reading(elapsedSeconds: elapsed, processUserSeconds: snapshot.map { Double($0.ri_user_time) * secondsPerTick },
                     processSystemSeconds: snapshot.map { Double($0.ri_system_time) * secondsPerTick },
                     processPhysicalFootprintBytes: snapshot?.ri_phys_footprint,
                     processPackageIdleWakeups: snapshot?.ri_pkg_idle_wkups,
                     processInterruptWakeups: snapshot?.ri_interrupt_wkups,
                     batteryPercent: power.batteryPercent, powerSource: power.name,
                     lowPowerMode: process.isLowPowerModeEnabled, thermalState: thermalStateName(process.thermalState)))
    if elapsed >= seconds { break }
    nextSample = min(seconds, nextSample + interval)
    Thread.sleep(forTimeInterval: max(0, nextSample - elapsed))
}
