import Foundation
import PackagePlugin

@main
struct EmbedRunner: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        let runnerDir = context.package.directory.appending(["Sources", "Runner"])
        let objc = runnerDir.appending("WDALite.m")
        let routes = runnerDir.appending("routes.js")
        let output = context.pluginWorkDirectory.appending("EmbeddedRunner.swift")
        let script = """
        printf 'import Foundation\\nenum EmbeddedRunner {\\n  static let objcSource = String(decoding: Data(base64Encoded: "%s")!, as: UTF8.self)\\n  static let routesSource = String(decoding: Data(base64Encoded: "%s")!, as: UTF8.self)\\n}\\n' \
        "$(/usr/bin/base64 < "$1" | /usr/bin/tr -d '\\n')" \
        "$(/usr/bin/base64 < "$2" | /usr/bin/tr -d '\\n')" > "$3"
        """
        return [
            .buildCommand(
                displayName: "Embed WDALite.m and routes.js",
                executable: Path("/bin/sh"),
                arguments: ["-c", script, "_", objc.string, routes.string, output.string],
                inputFiles: [objc, routes],
                outputFiles: [output]
            )
        ]
    }
}
