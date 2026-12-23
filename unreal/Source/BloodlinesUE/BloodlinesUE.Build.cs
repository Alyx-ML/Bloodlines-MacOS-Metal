using UnrealBuildTool;

// The project's own module: empty. The link to the running game is the BloodlinesLink plugin.
public class BloodlinesUE : ModuleRules
{
	public BloodlinesUE(ReadOnlyTargetRules Target) : base(Target)
	{
		PCHUsage = PCHUsageMode.UseExplicitOrSharedPCHs;
		PublicDependencyModuleNames.AddRange(new string[] { "Core", "CoreUObject", "Engine" });
	}
}
