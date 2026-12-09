import PackagePlugin

@main
struct EmbedAssetsPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        let root = context.package.directory
        let versionPath = root.appending("VERSION")
        let skillPath = root.appending(["skill", "SKILL.md"])
        let remoteCLIPath = root.appending(["scripts", "autoweb-remote.py"])
        let outputPath = context.pluginWorkDirectory.appending("GeneratedAssets.swift")

        return [
            .buildCommand(
                displayName: "Embed VERSION, SKILL.md, and autoweb-remote.py",
                executable: try context.tool(named: "EmbedAssetsTool").path,
                arguments: [
                    versionPath.string,
                    skillPath.string,
                    remoteCLIPath.string,
                    outputPath.string,
                ],
                inputFiles: [versionPath, skillPath, remoteCLIPath],
                outputFiles: [outputPath]
            )
        ]
    }
}
