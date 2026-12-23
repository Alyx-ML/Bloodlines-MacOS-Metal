#include "HAL/IConsoleManager.h"
#include "Modules/ModuleManager.h"

// The project's 3D views never render at the Retina screen's full resolution: in the editor
// (its viewports and Play) at one pixel a point, by r.Editor.Viewport.HighDPI 0 set here for
// this project only; in the game itself by bAllowHighDPIInGameMode=False (Config/DefaultEngine.ini).
class FBloodlinesLinkModule : public IModuleInterface
{
public:
	virtual void StartupModule() override
	{
#if WITH_EDITOR
		if (IConsoleVariable* HighDPI = IConsoleManager::Get().FindConsoleVariable(TEXT("r.Editor.Viewport.HighDPI")))
			HighDPI->Set(0, ECVF_SetByCode);
#endif
	}
};

IMPLEMENT_MODULE(FBloodlinesLinkModule, BloodlinesLink);
