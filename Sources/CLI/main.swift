import Darwin
import Foundation

do {
    var args = Array(CommandLine.arguments.dropFirst())
    if args.contains("-h") || args.contains("--help") || args.first == "help" {
        print("""
        sim-use — HTTP API server for driving iOS Simulators (real devices not supported)

        USAGE:
          sim-use [udid|booted] [port]   Start server (default: only booted simulator, port 8100)
          sim-use list                   List available simulators
          sim-use clean [udid|booted]    Stop server, uninstall runner, remove temp build
          sim-use --help                 Show this help
          sim-use --version              Show version

        OPTIONS:
          --routes <path>                Override embedded routes.js and live-reload on save

        API (once running on localhost:<port>):
          GET  /status, /ui, /screenshot, /clipboard, /orientation, /appearance, /hinge
          POST /launch, /app, /terminate, /open, /wait, /tap, /swipe, /scroll, /type,
               /alert, /screenshot, /clipboard, /orientation, /appearance, /hinge, /home, /quit
        """)
        exit(0)
    }

    if args.contains("-v") || args.contains("--version") {
        print("sim-use 0.1.0")
        exit(0)
    }

    var routesPath: String?
    if let idx = args.firstIndex(of: "--routes") {
        guard idx + 1 < args.count else { throw CLIError("Missing path after --routes") }
        routesPath = args[idx + 1]
        args.removeSubrange(idx...(idx + 1))
    }

    if let unknown = args.first(where: { $0.hasPrefix("-") }) {
        throw CLIError("Unknown option: \(unknown)\nRun 'sim-use --help' for usage.")
    }

    if args.first == "list" {
        print(Simulator.formattedList(try Simulator.listAvailable()))
        exit(0)
    }

    let isClean = args.first == "clean"
    if isClean { args.removeFirst() }

    let sim = try Simulator.resolve(args.first)
    let port: Int
    if args.count >= 2 {
        guard let parsed = Int(args[1]), parsed > 0 && parsed <= 65535 else {
            throw CLIError("Invalid port: \(args[1])")
        }
        port = parsed
    } else {
        port = 8100
    }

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
        print("WDALite removed from \(sim.udid)")
        exit(0)
    }

    if let runningPort,
       let (code, _) = Runner.httpRequest(method: "GET", port: runningPort, path: "/status", timeout: 2),
       code == 200 {
        print("WDALite already running on \(sim.udid) -> try: curl localhost:\(runningPort)/status")
        exit(0)
    }

    if let lsof = try? runProcess("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN"]), lsof.status == 0 {
        throw CLIError("Port \(port) is in use; pick another: sim-use \(sim.udid) <port>")
    }

    // Boot if shut down and wait until the simulator finishes booting.
    _ = try runChecked("/usr/bin/xcrun", ["simctl", "bootstatus", sim.udid, "-b"])

    let xctestrun = try Builder.build(bundleId: bundleId, port: port, outDir: outDir)
    try Runner.serve(udid: sim.udid, port: port, xctestrun: xctestrun, outDir: outDir, routesPath: routesPath)
} catch {
    fputs("\(error)\n", stderr)
    exit(1)
}
