import Foundation
import PackagePlugin

@main
struct EmbedRunner: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        let runnerDir = context.package.directory.appending(["Sources", "Runner"])
        let objc = runnerDir.appending("WDALite.m")
        let routes = runnerDir.appending("routes.js")
        let output = context.pluginWorkDirectory.appending("EmbeddedRunner.swift")
        let script = #"""
        set -euo pipefail
        OBJC_B64=$(/usr/bin/base64 < "$1" | /usr/bin/tr -d '\n')
        ROUTES_B64=$(/usr/bin/base64 < "$2" | /usr/bin/tr -d '\n')
        [ -n "$OBJC_B64" ] && [ -n "$ROUTES_B64" ]
        cat > "$3" <<EOF
        import Foundation
        enum EmbeddedRunner {
            static let objcSource = String(decoding: Data(base64Encoded: "$OBJC_B64")!, as: UTF8.self)
            static let routesSource = String(decoding: Data(base64Encoded: "$ROUTES_B64")!, as: UTF8.self)
        }
        EOF
        """#
        return [
            .buildCommand(
                displayName: "Embed WDALite.m and routes.js",
                executable: Path("/bin/bash"),
                arguments: ["-c", script, "_", objc.string, routes.string, output.string],
                inputFiles: [objc, routes],
                outputFiles: [output]
            )
        ]
    }
}
