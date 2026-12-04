import PackagePlugin

@main
struct GenerateBrandLogoPaths: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        let tool = try context.tool(named: "GenerateBrandLogoPathsTool")
        let directory = context.package.directory.appending("Resources/BrandLogos")
        let names = ["openai", "claude", "anthropic", "googlegemini", "antigravity"]
        let inputs = names.map { directory.appending($0 + ".svg") }
        let output = context.pluginWorkDirectory.appending("BrandLogoPaths.swift")
        return [.buildCommand(displayName: "Embedding brand logo SVG paths", executable: tool.path,
                              arguments: [output.string] + inputs.map(\.string), inputFiles: inputs, outputFiles: [output])]
    }
}
