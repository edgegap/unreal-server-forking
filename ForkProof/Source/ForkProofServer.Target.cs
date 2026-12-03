using UnrealBuildTool;

public class ForkProofServerTarget : TargetRules
{
	public ForkProofServerTarget(TargetInfo Target) : base(Target)
	{
		Type = TargetType.Server;
		DefaultBuildSettings = BuildSettingsVersion.Latest;
		IncludeOrderVersion = EngineIncludeOrderVersion.Latest;
		ExtraModuleNames.Add("ForkProof");
	}
}
