import Foundation
import MacMoveCore

// tunaos-mac-move: the command-line face of MacMoveCore, for CI and for
// support logs. It prints JSON only. It changes nothing on the disk.
//
//   tunaos-mac-move profile [--drive-mode]      this Mac: profile + eligibility
//   tunaos-mac-move classify FILE [--drive-mode] a saved profile: eligibility
//   tunaos-mac-move raw DIR                     raw probe output, for fixtures

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("tunaos-mac-move: \(message)\n".utf8))
    exit(2)
}

func printJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(value) else { fail("cannot encode the result") }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

struct ProfileReport: Encodable {
    var profile: MacProfile
    var eligibility: MoveEligibility
}

var arguments = Array(CommandLine.arguments.dropFirst())
let driveMode = arguments.contains("--drive-mode")
arguments.removeAll { $0 == "--drive-mode" }

switch arguments.first {
case "profile":
    let profile = MacProfileCollector.live().collect()
    printJSON(ProfileReport(profile: profile, eligibility: MoveEligibility.evaluate(profile, driveMode: driveMode)))
case "classify":
    guard arguments.count == 2 else { fail("usage: classify FILE [--drive-mode]") }
    guard let data = FileManager.default.contents(atPath: arguments[1]) else { fail("cannot read \(arguments[1])") }
    do {
        let profile = try MacProfile.decode(data)
        printJSON(ProfileReport(profile: profile, eligibility: MoveEligibility.evaluate(profile, driveMode: driveMode)))
    } catch {
        fail("not a Mac profile: \(error)")
    }
case "raw":
    guard arguments.count == 2 else { fail("usage: raw DIR") }
    let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let runner = ProcessRunner()
    var commands = MacProfileCollector.probeCommands()
    if let info = try? ProbeParsers.diskInfo(plist: runner.run(commands["diskInfo"]!).output),
       let container = info.containerReference {
        commands["resizeLimits"] = MacProfileCollector.resizeLimitsCommand(container: container)
    }
    var statuses: [String: Int32] = [:]
    for (name, command) in commands.sorted(by: { $0.key < $1.key }) {
        let result = runner.run(command)
        statuses[name] = result.status
        try? result.output.write(to: directory.appendingPathComponent(name))
    }
    let sysctl = LiveSysctl()
    var values: [String: String] = [:]
    for name in ["hw.optional.arm64", "kern.hv_vmm_present", "sysctl.proc_translated"] {
        values[name] = sysctl.int(name).map(String.init) ?? "unreadable"
    }
    for name in ["hw.model", "machdep.cpu.brand_string"] {
        values[name] = sysctl.string(name) ?? "unreadable"
    }
    struct Raw: Encodable { var statuses: [String: Int32]; var sysctl: [String: String] }
    printJSON(Raw(statuses: statuses, sysctl: values))
default:
    fail("usage: tunaos-mac-move profile|classify FILE|raw DIR [--drive-mode]")
}
