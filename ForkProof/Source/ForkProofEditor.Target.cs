using UnrealBuildTool;

public class ForkProofEditorTarget : TargetRules
{
	public ForkProofEditorTarget(TargetInfo Target) : base(Target)
	{
		Type = TargetType.Editor;
		DefaultBuildSettings = BuildSettingsVersion.Latest;
		IncludeOrderVersion = EngineIncludeOrderVersion.Latest;
		ExtraModuleNames.Add("ForkProof");
	}
}
