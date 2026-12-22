import Darwin
import Foundation

do {
    let args = Array(CommandLine.arguments.dropFirst())
    if args.contains("-h") || args.contains("--help") || args.first == "help" {
        print("""
        sim-use — HTTP API server for driving iOS Simulators (real devices not supported)

        USAGE:
          sim-use [udid|booted] [port]   Start server (default: only booted simulator, port 8100)
          sim-use list                   List available simulators and running ports
          sim-use clean [udid|booted]    Stop server, uninstall runner, remove temp build
          sim-use --help                 Show this help
          sim-use --version              Show version

        OPTIONS:
          -p, --port <port>              Port to listen on (default: 8100)
          -v, --verbose                  Stream raw xcodebuild logs
          --routes <path>                Override embedded routes.js and live-reload on save

        API (once running on http://localhost:<port>):
          GET  /status, /ui, /screenshot, /screenshot.jpg, /clipboard, /orientation, /appearance, /hinge
          POST /launch, /app, /terminate, /open, /wait, /tap, /swipe, /scroll, /type,
               /alert, /screenshot, /clipboard, /orientation, /appearance, /hinge, /home, /run, /quit
        """)
        exit(0)
    }

    if args.contains("-V") || args.contains("--version") {
        print("sim-use 0.2.0")
        exit(0)
    }

    var routesPath: String?
    var verbose = false
    var explicitPort: Int?
    var positional: [String] = []
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--routes":
            guard i + 1 < args.count else { throw CLIError("Missing path after --routes") }
            routesPath = args[i + 1]
            i += 2
        case "-p", "--port":
            guard i + 1 < args.count, let p = Int(args[i + 1]), p > 0 && p <= 65535 else {
                throw CLIError("Invalid port after \(args[i])")
            }
            explicitPort = p
            i += 2
        case "-v", "--verbose":
            verbose = true
            i += 1
        default:
            if args[i].hasPrefix("-") {
                throw CLIError("Unknown option: \(args[i])\nRun 'sim-use --help' for usage.")
            }
            positional.append(args[i])
            i += 1
        }
    }

    if positional.first == "list" {
        print(Simulator.formattedList(try Simulator.listAvailable()))
        exit(0)
    }

    let isClean = positional.first == "clean"
    if isClean { positional.removeFirst() }

    // Allow `sim-use 8101` (single numeric arg = port on default booted simulator).
    let udidArg: String?
    let port: Int
    if let explicitPort {
        udidArg = positional.first
        port = explicitPort
    } else if positional.count == 1, let p = Int(positional[0]), p > 0 && p <= 65535 {
        udidArg = nil
        port = p
    } else if positional.count >= 2 {
        udidArg = positional[0]
        guard let p = Int(positional[1]), p > 0 && p <= 65535 else {
            throw CLIError("Invalid port: \(positional[1])")
        }
        port = p
    } else {
        udidArg = positional.first
        port = 8100
    }

    let sim = try Simulator.resolve(udidArg)
    let bundleId = ProcessInfo.processInfo.environment["WDA_BUNDLE_ID"] ?? "com.example.simuse"
    let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("wdalite-\(sim.udid)")
    let runningPort = Simulator.runningPort(for: sim.udid)

    if isClean {
        if let runningPort {
            _ = Runner.httpRequest(method: "POST", port: runningPort, path: "/quit", timeout: 5)
        }
        for _ in 0..<30 {
            let check = try? runProcess("/usr/bin/pgrep", ["-f", "xcodebuild test-without-building -xctestrun \(outDir.path)/"])
            if check?.status != 0 { break }
            Thread.sleep(forTimeInterval: 1)
        }
        _ = try? runProcess("/usr/bin/xcrun", ["simctl", "uninstall", sim.udid, bundleId])
        try? FileManager.default.removeItem(at: outDir)
        print("sim-use removed from \(sim.name) (\(sim.udid))")
        exit(0)
    }

    if let runningPort,
       let (code, _) = Runner.httpRequest(method: "GET", port: runningPort, path: "/status", timeout: 2),
       code == 200 {
        print("sim-use already running on \(sim.name) (\(sim.udid)) -> http://localhost:\(runningPort)/status")
        exit(0)
    }

    if let lsof = try? runProcess("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN"]), lsof.status == 0 {
        throw CLIError("Port \(port) is in use; pick another: sim-use \(sim.udid) <port>")
    }

    // Boot if shut down and wait until the simulator finishes booting.
    _ = try runChecked("/usr/bin/xcrun", ["simctl", "bootstatus", sim.udid, "-b"])

    let xctestrun = try Builder.build(bundleId: bundleId, port: port, outDir: outDir)
    try Runner.serve(sim: sim, port: port, xctestrun: xctestrun, outDir: outDir, routesPath: routesPath, verbose: verbose)
} catch {
    fputs("\(error)\n", stderr)
    exit(1)
}
