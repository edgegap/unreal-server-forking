using UnrealBuildTool;

public class ForkProofTarget : TargetRules
{
	public ForkProofTarget(TargetInfo Target) : base(Target)
	{
		Type = TargetType.Game;
		DefaultBuildSettings = BuildSettingsVersion.Latest;
		IncludeOrderVersion = EngineIncludeOrderVersion.Latest;
		ExtraModuleNames.Add("ForkProof");
	}
}
