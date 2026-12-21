import Foundation

struct CLIError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { self.description = message }
}

func runProcess(_ executable: String, _ arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    try process.run()
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (
        process.terminationStatus,
        String(decoding: outData, as: UTF8.self),
        String(decoding: errData, as: UTF8.self)
    )
}

func runChecked(_ executable: String, _ arguments: [String]) throws -> String {
    let res = try runProcess(executable, arguments)
    if res.status != 0 {
        let detail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        throw CLIError("\(executable) \(arguments.joined(separator: " ")) failed (\(res.status)): \(detail)")
    }
    return res.stdout
}

struct Simulator {
    let udid: String
    let name: String
    let state: String
    let runtime: String

    private struct SimctlList: Decodable {
        struct Device: Decodable {
            let udid: String
            let name: String
            let state: String
            let isAvailable: Bool?
        }
        let devices: [String: [Device]]
    }

    static func listAvailable() throws -> [Simulator] {
        let json = try runChecked("/usr/bin/xcrun", ["simctl", "list", "devices", "available", "-j"])
        let decoded = try JSONDecoder().decode(SimctlList.self, from: Data(json.utf8))
        return decoded.devices
            .sorted { $0.key < $1.key }
            .flatMap { runtime, devices in
                let label = runtime.replacingOccurrences(of: "com.apple.CoreSimulator.SimRuntime.", with: "")
                return devices
                    .filter { $0.isAvailable ?? true }
                    .map { Simulator(udid: $0.udid, name: $0.name, state: $0.state, runtime: label) }
            }
    }

    static func formattedList(_ sims: [Simulator]) -> String {
        guard !sims.isEmpty else { return "  (none)" }
        return sims.map { sim in
            let suffix = sim.state == "Booted" ? runningPort(for: sim.udid).map { " -> http://localhost:\($0)" } ?? "" : ""
            return "  \(sim.name) (\(sim.udid)) [\(sim.runtime)] (\(sim.state))\(suffix)"
        }.joined(separator: "\n")
    }

    static func resolve(_ udidArg: String?) throws -> Simulator {
        let available = try listAvailable()
        if udidArg == nil || udidArg == "booted" {
            let booted = available.filter { $0.state == "Booted" }
            guard booted.count == 1 else {
                throw CLIError(
                    "Expected 1 booted simulator (found \(booted.count)). Available simulators:\n\(formattedList(available))"
                )
            }
            return booted[0]
        }
        guard let match = available.first(where: { $0.udid.caseInsensitiveCompare(udidArg!) == .orderedSame }) else {
            throw CLIError(
                "Simulator \(udidArg!) not found (real devices are not supported). Available simulators:\n\(formattedList(available))"
            )
        }
        return match
    }

    static func runningPort(for udid: String) -> Int? {
        guard let pgrep = try? runProcess("/usr/bin/pgrep", ["-f", "Devices/\(udid)/.*WDALite-Runner.app/XCTRunner"]),
              pgrep.status == 0
        else { return nil }
        for line in pgrep.stdout.split(separator: "\n") {
            let pid = String(line).trimmingCharacters(in: .whitespaces)
            guard !pid.isEmpty,
                  let lsof = try? runProcess("/usr/sbin/lsof", ["-nP", "-a", "-p", pid, "-iTCP", "-sTCP:LISTEN", "-Fn"]),
                  lsof.status == 0
            else { continue }
            for entry in lsof.stdout.split(separator: "\n") where entry.hasPrefix("n") {
                if let colon = entry.lastIndex(of: ":"),
                   let port = Int(entry[entry.index(after: colon)...]) {
                    return port
                }
            }
        }
        return nil
    }
}
