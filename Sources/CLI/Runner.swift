import Darwin
import Foundation

enum Runner {
    private static var activeProcess: Process?

    static func httpRequest(method: String, port: Int, path: String, body: Data? = nil, timeout: TimeInterval = 5) -> (Int, String)? {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.httpBody = body

        let sem = DispatchSemaphore(value: 0)
        var out: (Int, String)?
        URLSession.shared.dataTask(with: req) { data, response, _ in
            if let http = response as? HTTPURLResponse, let data {
                out = (http.statusCode, String(decoding: data, as: UTF8.self))
            }
            sem.signal()
        }.resume()
        sem.wait()
        return out
    }

    static func serve(udid: String, port: Int, xctestrun: URL, outDir: URL, routesPath: String?) throws -> Never {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcodebuild")
        process.arguments = [
            "test-without-building",
            "-xctestrun", xctestrun.path,
            "-destination", "id=\(udid)",
            "-resultBundlePath", outDir.appendingPathComponent("test.xcresult").path,
        ]
        activeProcess = process

        for sig in [SIGINT, SIGTERM] {
            signal(sig) { _ in
                Runner.activeProcess?.terminate()
            }
        }

        // Push routes once the server answers; if --routes is given, watch and live-reload on save.
        DispatchQueue.global(qos: .utility).async {
            while process.isRunning {
                if let (code, _) = httpRequest(method: "GET", port: port, path: "/status", timeout: 1), code == 200 {
                    break
                }
                Thread.sleep(forTimeInterval: 1)
            }
            guard process.isRunning else { return }

            var loaded = ""
            while process.isRunning {
                let source: String
                if let routesPath {
                    guard let text = try? String(contentsOfFile: routesPath, encoding: .utf8), !text.isEmpty else {
                        Thread.sleep(forTimeInterval: 1)
                        continue
                    }
                    source = text
                } else {
                    source = EmbeddedRunner.routesSource
                }
                if source != loaded {
                    if let (_, body) = httpRequest(method: "POST", port: port, path: "/routes", body: Data(source.utf8)) {
                        print("routes -> \(body)")
                        fflush(stdout)
                        loaded = source
                    }
                }
                if routesPath == nil { break }
                Thread.sleep(forTimeInterval: 1)
            }
        }

        print("WDALite on \(udid) -> try: curl localhost:\(port)/status")
        fflush(stdout)
        try process.run()
        process.waitUntilExit()
        exit(process.terminationStatus)
    }
}
