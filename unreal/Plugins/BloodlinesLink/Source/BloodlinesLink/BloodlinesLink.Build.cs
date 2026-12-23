using UnrealBuildTool;

public class BloodlinesLink : ModuleRules
{
	public BloodlinesLink(ReadOnlyTargetRules Target) : base(Target)
	{
		PCHUsage = PCHUsageMode.UseExplicitOrSharedPCHs;
		PublicDependencyModuleNames.AddRange(new string[] { "Core", "CoreUObject", "Engine" });
		PrivateDependencyModuleNames.AddRange(new string[] { "Slate", "SlateCore", "InputCore", "ApplicationCore", "RenderCore", "RHI", "ProceduralMeshComponent" });
	}
}
