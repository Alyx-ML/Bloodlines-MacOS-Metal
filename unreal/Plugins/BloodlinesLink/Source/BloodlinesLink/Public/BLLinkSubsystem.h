#pragma once

#include "CoreMinimal.h"
#include "HAL/PlatformProcess.h"
#include "Subsystems/WorldSubsystem.h"
#include "BLLinkSubsystem.generated.h"

class ACameraActor;
class ALight;
class APlayerController;
class ULightComponent;
class FBLInputForward;
class UCanvas;
class UTexture2D;
class UProceduralMeshComponent;
class UPoseableMeshComponent;

// Playing the recompiled game in Unreal's window (unreal/README.md). When play starts the game
// is started headless with BL_UE_PLAY=1 (unreal/play_game.sh); from then on, each frame:
//   - its camera (UDP 47802) moves a camera actor that the player's view follows;
//   - what it draws over the world (HUD, menus, loading screens; shared memory /bl_ue_hud)
//     is laid over Unreal's picture, with its cursor when it shows one;
//   - keys and mouse given to Unreal's viewport go to the game (UDP 47801);
//   - every model it drew (shared memory /bl_ue_scene, runtime/d3d9/ue_scene.h) is shown,
//     posed with the game's bones, and every other is hidden: the models are the game's own
//     (tools/ue_models.py, at /Game/Models), the props it moves (tagged bl_dynamic by
//     unreal/build_level.py) are hidden for the game's to show instead, the lights with a
//     light style (tagged bl_style_<n>) are as bright as the style is, the brush entities
//     (doors, lifts; tagged bl_brush_<model>) are where the game has them, and the game's
//     dynamic lights (muzzle flashes, fire) are point lights;
//   - the parts of a model the game shapes itself (faces, by their flexes) are drawn as the
//     game drew them, each material's in its own section of a procedural mesh on the
//     model's actor, that material's section of the model hidden while they are.
UCLASS()
class BLOODLINESLINK_API UBLLinkSubsystem : public UTickableWorldSubsystem
{
	GENERATED_BODY()

public:
	virtual bool DoesSupportWorldType(const EWorldType::Type WorldType) const override;
	virtual void OnWorldBeginPlay(UWorld& InWorld) override;
	virtual void Deinitialize() override;
	virtual void Tick(float DeltaTime) override;
	virtual TStatId GetStatId() const override;

	// One input packet: kind 1 key (Mac key code, down, character, repeat), 2 mouse motion
	// (dx, dy), 3 mouse button (index, down), 4 wheel (120 a notch).
	void Send(uint32 Kind, int32 A, int32 B = 0, uint32 Ch = 0, uint32 Repeat = 0);
	// Whether Unreal's viewport has the keyboard, and the mouse.
	bool HasKeyboard() const;
	bool HasMouse() const;

private:
	void Launch();
	void ReadCamera();
	void ReadHud();
	void DrawHud(UCanvas* Canvas, APlayerController* PC);
	void ReadScene();
	UObject* ModelAsset(uint32 Id);
	void ShowLights(const struct FSceneHeader& Head);
	void ShowFaces(const uint8* At, const uint8* End, uint32 Count, const TArray<int32>& RecordSlot);
	int32 FaceSlot(const UObject* Asset, const FString& Material);

	UPROPERTY(Transient)
	TObjectPtr<ACameraActor> Camera;
	UPROPERTY(Transient)
	TObjectPtr<UTexture2D> Hud;
	// The models by their number in build/ue_scene/models.txt (null: not made for Unreal), the
	// actors showing them (one model each, SceneActorModel), the dynamic lights' actors.
	UPROPERTY(Transient)
	TArray<TObjectPtr<UObject>> ModelAssets;
	UPROPERTY(Transient)
	TArray<TObjectPtr<AActor>> SceneActors;
	UPROPERTY(Transient)
	TArray<TObjectPtr<ALight>> DynamicLights;

	TSharedPtr<FBLInputForward> Input;
	FDelegateHandle DrawHandle;
	FProcHandle Game;
	bool bStarted = false;
	int32 Ticks = 0;
	int CameraSocket = -1;
	int InputSocket = -1;
	const uint8* Shared = nullptr;
	size_t SharedSize = 0;
	double SharedCheck = 0;  // when the shared memory was last (re)opened or seen to change
	uint32 HudSeq = 0, HudFrame = 0;
	uint32 HudWidth = 0, HudHeight = 0;
	bool bCursorShown = false;
	FIntPoint Cursor = FIntPoint::ZeroValue;

	FString RepoDir;  // the port's folder, from Config/BloodlinesLink.ini
	TArray<FString> ModelNames;
	TArray<bool> ModelTried;
	TArray<int32> SceneActorModel;
	// Per actor of SceneActors: its faces' procedural mesh, and a section per material.
	struct FFaceSection
	{
		int32 Section = 0, Slot = INDEX_NONE, NVerts = -1;
		uint32 Topology = 0;
		bool bShown = false;
	};
	struct FActorFaces
	{
		TWeakObjectPtr<UProceduralMeshComponent> Mesh;
		TMap<FString, FFaceSection> Sections;
	};
	TArray<FActorFaces> SceneFaces;
	TMap<FString, int32> FaceSlots;  // "<asset path>|<material>": the model's material slot, or INDEX_NONE
	TMap<const UObject*, TArray<TPair<FName, int32>>> BoneMaps;  // per skeletal mesh: its bones, and the game's numbers
	struct FStyledLight
	{
		TWeakObjectPtr<ULightComponent> Light;
		int32 Style;
		float Base;
	};
	TArray<FStyledLight> StyledLights;
	TMap<int32, TWeakObjectPtr<AActor>> Brushes;  // the map's brush entities by model number (tagged bl_brush_<model>)
	const uint8* Scene = nullptr;
	size_t SceneSize = 0;
	double SceneCheck = 0;
	uint32 SceneSeq = 0, SceneFrame = 0;
	TArray<uint8> SceneCopy;
};
