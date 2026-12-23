using UnrealBuildTool;

public class BloodlinesUETarget : TargetRules
{
	public BloodlinesUETarget(TargetInfo Target) : base(Target)
	{
		Type = TargetType.Game;
		DefaultBuildSettings = BuildSettingsVersion.V7;
		IncludeOrderVersion = EngineIncludeOrderVersion.Unreal5_8;
		ExtraModuleNames.Add("BloodlinesUE");
	}
}
