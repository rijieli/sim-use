import Foundation
import PackagePlugin

@main
struct EmbedRunner: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        let runnerDir = context.package.directory.appending(["Sources", "Runner"])
        let objc = runnerDir.appending("WDALite.m")
        let routes = runnerDir.appending("routes.js")
        let script = context.package.directory.appending(["Plugins", "EmbedRunner", "embed.sh"])
        let output = context.pluginWorkDirectory.appending("EmbeddedRunner.swift")
        return [
            .buildCommand(
                displayName: "Embed WDALite.m and routes.js",
                executable: Path("/bin/sh"),
                arguments: [script.string, objc.string, routes.string, output.string],
                inputFiles: [script, objc, routes],
                outputFiles: [output]
            )
        ]
    }
}
