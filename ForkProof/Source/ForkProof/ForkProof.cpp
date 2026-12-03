// Minimal game module that turns on Unreal's built-in server forking.
//
// Stock UE 5.8 parses -WaitAndFork but never calls FPlatformProcess::WaitAndFork()
// itself, so the game has to. We call it right after the engine is initialized
// and before GEngine->Start() loads the map and opens the listen socket:
//   - the parent has paid for engine init (modules, config, class default objects),
//     and every child shares those pages copy-on-write;
//   - no socket exists yet, so each child opens its own port.

#include "Modules/ModuleManager.h"
#include "Misc/CoreDelegates.h"
#include "Misc/CommandLine.h"
#include "Misc/Parse.h"
#include "Misc/Fork.h"
#include "HAL/PlatformProcess.h"
#include "HAL/PlatformMisc.h"
#include "Engine/EngineBaseTypes.h"
#include "HttpModule.h"
#include "HttpManager.h"

DEFINE_LOG_CATEGORY_STATIC(LogForkProof, Log, All);

class FForkProofModule : public FDefaultGameModuleImpl
{
public:
	virtual void StartupModule() override
	{
#if UE_SERVER && PLATFORM_UNIX
		if (FParse::Param(FCommandLine::Get(), TEXT("WaitAndFork")))
		{
			FCoreDelegates::GetOnPostEngineInit().AddStatic(&FForkProofModule::ForkHere);
		}
#endif
	}

private:
	static void ForkHere()
	{
#if UE_SERVER && PLATFORM_UNIX
		UE_LOG(LogForkProof, Display, TEXT("ForkProof: parent pid %u initialized, entering WaitAndFork"), FPlatformProcess::GetCurrentProcessId());

		// The engine does not call the HTTP manager's fork hooks either. Without them the
		// HTTP event loop keeps the parent's thread id and every child asserts
		// (bIsManagerThread, EventLoopTimer.h) on its first tick.
		FHttpModule::Get().GetHttpManager().OnBeforeFork();

		switch (FPlatformProcess::WaitAndFork())
		{
		case FPlatformProcess::EWaitAndForkResult::Child:
			FHttpModule::Get().GetHttpManager().OnAfterFork();
			// The engine cached -port= in FURL::UrlConfig during UEngine::Init, from the
			// parent's command line. WaitAndFork has just replaced the command line with
			// this child's file (-WaitAndForkCmdLinePath), so read it again.
			FURL::StaticInit();
			UE_LOG(LogForkProof, Display, TEXT("ForkProof: child %u pid %u will listen on port %d"),
				FForkProcessHelper::GetForkedChildProcessIndex(), FPlatformProcess::GetCurrentProcessId(), FURL::UrlConfig.DefaultPort);
			break;

		case FPlatformProcess::EWaitAndForkResult::Parent:
			// Only returns once an exit was requested (SIGTERM / SIGINT). Never load a map in the parent.
			UE_LOG(LogForkProof, Display, TEXT("ForkProof: parent leaving WaitAndFork, exiting"));
			FPlatformMisc::RequestExitWithStatus(true, 0);
			break;

		default:
			UE_LOG(LogForkProof, Fatal, TEXT("ForkProof: WaitAndFork failed. It needs -nothreading on the command line."));
			break;
		}
#endif
	}
};

IMPLEMENT_PRIMARY_GAME_MODULE(FForkProofModule, ForkProof, "ForkProof");
