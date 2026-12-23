#include "BLLinkSubsystem.h"

#include "Camera/CameraActor.h"
#include "Camera/CameraComponent.h"
#include "Components/LightComponent.h"
#include "Components/PointLightComponent.h"
#include "Components/PoseableMeshComponent.h"
#include "Components/StaticMeshComponent.h"
#include "Engine/Light.h"
#include "Engine/PointLight.h"
#include "Engine/SkeletalMesh.h"
#include "Engine/StaticMesh.h"
#include "Engine/StaticMeshActor.h"
#include "EngineUtils.h"
#include "CanvasItem.h"
#include "Debug/DebugDrawService.h"
#include "Engine/Canvas.h"
#include "Engine/GameViewportClient.h"
#include "Engine/Texture2D.h"
#include "Engine/World.h"
#include "Framework/Application/IInputProcessor.h"
#include "Framework/Application/SlateApplication.h"
#include "GameFramework/PlayerController.h"
#include "GlobalRenderResources.h"
#include "InputCoreTypes.h"
#include "Misc/ConfigCacheIni.h"
#include "Misc/FileHelper.h"
#include "Misc/SecureHash.h"
#include "Misc/Paths.h"
#include "ProceduralMeshComponent.h"
#include "RenderingThread.h"
#include "TextureResource.h"
#include "UnrealClient.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

DEFINE_LOG_CATEGORY_STATIC(LogBloodlines, Log, All);

namespace
{
constexpr float Scale = 2.54f;  // the game's units are inches, Unreal's centimetres
constexpr uint16 CameraPort = 47802, InputPort = 47801;

// runtime/d3d9/metal_render.m: ue_link_send and struct ue_hud.
struct FCameraPacket
{
	char Magic[4];
	uint32 Frame;
	float Position[3], Rows[3][3], P00, P11;  // rows: right, up, forward
};
static_assert(sizeof(FCameraPacket) == 64, "the game's camera packet");

struct FHudHeader
{
	char Magic[4];
	uint32 Seq;  // odd while the game writes
	uint32 Width, Height, Frame, CursorShown, MouseHeld;
	int32 CursorX, CursorY;
	uint32 Pad[7];
};
static_assert(sizeof(FHudHeader) == 64, "the game's HUD header");

// runtime/d3d9/ue_scene.h: struct ue_scene, ue_scene_light and ue_scene_model.
struct FSceneLight
{
	float Origin[3], Radius;
	float Color[3];
	int32 Flags;  // 1 not on the world, 2 not on models, 4 an entity light (models only)
};

struct FSceneModel
{
	uint32 Id, Bones;
	uint32 Set[8];
};

struct FSceneBrush
{
	uint32 Model;
	float M[12];
};

// ue_scene_face: then its vertices (8 floats: world position, normal, texture coordinates),
// then its triangles (3 uint16 each, padded to 4 bytes).
struct FSceneFace
{
	uint32 Model, NVerts, NTris;
	char Material[52];
};
static_assert(sizeof(FSceneFace) == 64, "the game's face header");

size_t FaceBytes(const FSceneFace& F)
{
	return sizeof(FSceneFace) + size_t(F.NVerts) * 32 + ((size_t(F.NTris) * 6 + 3) & ~size_t(3));
}

// A material's section of a model shown or hidden, at every level of detail.
void ShowModelSection(UPoseableMeshComponent* C, int32 Slot, bool bShow)
{
	const USkeletalMesh* SK = Cast<USkeletalMesh>(C->GetSkinnedAsset());
	if (Slot == INDEX_NONE || !SK) return;
	for (int32 L = 0; L < SK->GetLODNum(); L++) C->ShowMaterialSection(Slot, 0, bShow, L);
}
}  // namespace

struct FSceneHeader
{
	char Magic[4];
	uint32 Seq;  // odd while the game writes
	uint32 Frame, Models, Bytes, Lights, Brushes;
	uint32 Faces;  // after the models
	uint32 Pad[8];
	float Style[64];
	FSceneLight Light[96];
	FSceneBrush Brush[256];
};
static_assert(sizeof(FSceneHeader) == 16704, "the game's scene header");

namespace
{
// runtime/bl_cocoa.m: ue_input.
struct FInputPacket
{
	char Magic[4];
	uint32 Kind;
	int32 A, B;
	uint32 Ch, Repeat;
};

// Unreal gives the Mac key code for every key but the modifiers, which come as its own codes
// (EMacModifierKeys, MacPlatformMisc.h); the game takes Mac key codes (Carbon's kVK_*).
int32 MacKeyCode(uint32 Code)
{
	switch (Code)
	{
	case 0xF754: return 0x36;  // right Command
	case 0xF755: return 0x37;  // left Command
	case 0xF756: return 0x38;  // left Shift
	case 0xF757: return 0x39;  // Caps Lock
	case 0xF758: return 0x3A;  // left Option
	case 0xF759: return 0x3B;  // left Control
	case 0xF760: return 0x3C;  // right Shift
	case 0xF761: return 0x3D;  // right Option
	case 0xF762: return 0x3E;  // right Control
	default: return Code <= 0x7F ? int32(Code) : -1;
	}
}

// The character a key types. Unreal's ignores Shift; the US layout's shifted characters are
// put back here, as the game's own window would get them.
uint32 TypedCharacter(const FKeyEvent& Event)
{
	uint32 Ch = Event.GetCharacter();
	if (Ch >= 0xF700) return 0;  // arrows and function keys type nothing
	if (!Event.GetModifierKeys().IsShiftDown()) return Ch;
	if (Ch >= 'a' && Ch <= 'z') return Ch - 'a' + 'A';
	static const char Plain[] = "1234567890-=[]\\;',./`", Shifted[] = "!@#$%^&*()_+{}|:\"<>?~";
	for (int32 i = 0; Plain[i]; i++)
		if (Ch == uint32(Plain[i])) return uint32(Shifted[i]);
	return Ch;
}
}  // namespace

// Keys and mouse given to Unreal's viewport, sent on to the game. Keys are kept from Unreal
// (Esc would otherwise end play) except Shift+F1, which frees the mouse in the editor.
class FBLInputForward : public IInputProcessor
{
public:
	explicit FBLInputForward(UBLLinkSubsystem* InLink) : Link(InLink) {}

	virtual void Tick(const float, FSlateApplication&, TSharedRef<ICursor>) override
	{
		// Let go of whatever is held once the viewport loses the mouse or the keyboard.
		UBLLinkSubsystem* L = Link.Get();
		if (!L) return;
		if (HeldKeys.Num() && !(L->HasKeyboard() && L->HasMouse()))
		{
			for (int32 Key : HeldKeys) L->Send(1, Key, 0);
			HeldKeys.Empty();
		}
		if (HeldButtons && !L->HasMouse())
		{
			for (int32 i = 0; i < 5; i++)
				if (HeldButtons & (1 << i)) L->Send(3, i, 0);
			HeldButtons = 0;
		}
	}

	virtual bool HandleKeyDownEvent(FSlateApplication&, const FKeyEvent& Event) override { return Key(Event, true); }
	virtual bool HandleKeyUpEvent(FSlateApplication&, const FKeyEvent& Event) override { return Key(Event, false); }

	virtual bool HandleMouseMoveEvent(FSlateApplication&, const FPointerEvent& Event) override
	{
		UBLLinkSubsystem* L = Link.Get();
		if (!L || !L->HasMouse()) return false;
		Rest += Event.GetCursorDelta();
		const int32 Dx = FMath::TruncToInt32(Rest.X), Dy = FMath::TruncToInt32(Rest.Y);
		Rest -= FVector2D(Dx, Dy);
		if (Dx || Dy) L->Send(2, Dx, Dy);
		return false;
	}

	virtual bool HandleMouseButtonDownEvent(FSlateApplication&, const FPointerEvent& Event) override { return Button(Event, true); }
	virtual bool HandleMouseButtonUpEvent(FSlateApplication&, const FPointerEvent& Event) override { return Button(Event, false); }
	virtual bool HandleMouseButtonDoubleClickEvent(FSlateApplication&, const FPointerEvent& Event) override { return Button(Event, true); }

	virtual bool HandleMouseWheelOrGestureEvent(FSlateApplication&, const FPointerEvent& Event, const FPointerEvent*) override
	{
		UBLLinkSubsystem* L = Link.Get();
		if (!L || !L->HasMouse()) return false;
		WheelRest += Event.GetWheelDelta() * 120;
		const int32 Dz = FMath::TruncToInt32(WheelRest);
		WheelRest -= Dz;
		if (Dz) L->Send(4, Dz);
		return true;
	}

	virtual const TCHAR* GetDebugName() const override { return TEXT("BloodlinesLink"); }

private:
	bool Key(const FKeyEvent& Event, bool bDown)
	{
		UBLLinkSubsystem* L = Link.Get();
		if (!L || !L->HasKeyboard() || !L->HasMouse()) return false;
		if (Event.GetKey() == EKeys::F1 && Event.GetModifierKeys().IsShiftDown()) return false;
		const int32 Code = MacKeyCode(Event.GetKeyCode());
		if (Code < 0) return false;
		if (bDown)
			HeldKeys.Add(Code);
		else if (!HeldKeys.Remove(Code))
			return true;  // pressed before the game had the keyboard
		L->Send(1, Code, bDown, bDown ? TypedCharacter(Event) : 0, Event.IsRepeat());
		return true;
	}

	bool Button(const FPointerEvent& Event, bool bDown)
	{
		UBLLinkSubsystem* L = Link.Get();
		if (!L) return false;
		const FKey B = Event.GetEffectingButton();
		const int32 Index = B == EKeys::LeftMouseButton ? 0 : B == EKeys::RightMouseButton ? 1 : B == EKeys::MiddleMouseButton ? 2
			: B == EKeys::ThumbMouseButton ? 3 : B == EKeys::ThumbMouseButton2 ? 4 : -1;
		if (Index < 0) return false;
		if (bDown)
		{
			if (!L->HasMouse()) return false;  // the click that gives Unreal's viewport the mouse
			HeldButtons |= 1 << Index;
		}
		else if (!(HeldButtons & (1 << Index)))
			return false;
		else
			HeldButtons &= ~(1 << Index);
		L->Send(3, Index, bDown);
		return false;  // the viewport still sees clicks, to keep the mouse
	}

	TWeakObjectPtr<UBLLinkSubsystem> Link;
	TSet<int32> HeldKeys;
	uint32 HeldButtons = 0;
	FVector2D Rest = FVector2D::ZeroVector;
	float WheelRest = 0;
};

bool UBLLinkSubsystem::DoesSupportWorldType(const EWorldType::Type WorldType) const
{
	return WorldType == EWorldType::Game || WorldType == EWorldType::PIE;
}

TStatId UBLLinkSubsystem::GetStatId() const
{
	RETURN_QUICK_DECLARE_CYCLE_STAT(UBLLinkSubsystem, STATGROUP_Tickables);
}

void UBLLinkSubsystem::OnWorldBeginPlay(UWorld& InWorld)
{
	Super::OnWorldBeginPlay(InWorld);
	bStarted = true;

	CameraSocket = ::socket(AF_INET, SOCK_DGRAM, 0);
	sockaddr_in At = {};
	At.sin_family = AF_INET, At.sin_port = htons(CameraPort), At.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	if (CameraSocket < 0 || ::bind(CameraSocket, (sockaddr*)&At, sizeof At) != 0)
	{
		UE_LOG(LogBloodlines, Error, TEXT("Port %d is taken: is another Unreal window playing the game?"), CameraPort);
		if (CameraSocket >= 0) ::close(CameraSocket);
		CameraSocket = -1;
		return;
	}
	::fcntl(CameraSocket, F_SETFL, O_NONBLOCK);
	InputSocket = ::socket(AF_INET, SOCK_DGRAM, 0);

	Camera = InWorld.SpawnActor<ACameraActor>();
	Camera->GetCameraComponent()->SetConstraintAspectRatio(false);
	if (FSlateApplication::IsInitialized())
	{
		Input = MakeShared<FBLInputForward>(this);
		FSlateApplication::Get().RegisterInputPreProcessor(Input);
	}
	DrawHandle = UDebugDrawService::Register(TEXT("Game"), FDebugDrawDelegate::CreateUObject(this, &UBLLinkSubsystem::DrawHud));

	// The game's models (build/ue_scene/models.txt), the props it shows itself, the lights it changes.
	FConfigFile Ini;
	Ini.Read(FPaths::ProjectConfigDir() / TEXT("BloodlinesLink.ini"));
	FString Script;
	if (Ini.GetString(TEXT("Game"), TEXT("Launch"), Script)) RepoDir = FPaths::GetPath(FPaths::GetPath(Script));
	FString Models;
	if (!RepoDir.IsEmpty() && FFileHelper::LoadFileToString(Models, *(RepoDir / TEXT("build/ue_scene/models.txt"))))
		Models.ParseIntoArrayLines(ModelNames);
	ModelAssets.SetNum(ModelNames.Num());
	ModelTried.Init(false, ModelNames.Num());
	int32 Hidden = 0;
	for (TActorIterator<AActor> It(&InWorld); It; ++It)
	{
		if (It->ActorHasTag(TEXT("bl_dynamic")))
		{
			It->SetActorHiddenInGame(true);
			It->SetActorEnableCollision(false);
			Hidden++;
		}
		for (const FName& Tag : It->Tags)
		{
			FString T = Tag.ToString();
			ALight* L = Cast<ALight>(*It);
			if (L && L->GetLightComponent() && T.RemoveFromStart(TEXT("bl_style_")))
				StyledLights.Add({L->GetLightComponent(), FCString::Atoi(*T), L->GetLightComponent()->Intensity});
			if (T.RemoveFromStart(TEXT("bl_brush_"))) Brushes.Add(FCString::Atoi(*T), *It);
		}
	}
	UE_LOG(LogBloodlines, Log, TEXT("%d of the game's models known, %d props left to the game, %d brush entities, %d lights with a light style"),
		ModelNames.Num(), Hidden, Brushes.Num(), StyledLights.Num());
	Launch();
}

void UBLLinkSubsystem::Launch()
{
	if (FPlatformMisc::GetEnvironmentVariable(TEXT("BL_UE_NO_LAUNCH")) == TEXT("1"))
	{
		UE_LOG(LogBloodlines, Log, TEXT("BL_UE_NO_LAUNCH=1: waiting for a game started by hand with BL_UE_PLAY=1"));
		return;
	}
	FConfigFile Ini;
	Ini.Read(FPaths::ProjectConfigDir() / TEXT("BloodlinesLink.ini"));
	FString Script;
	if (!Ini.GetString(TEXT("Game"), TEXT("Launch"), Script) || !FPaths::FileExists(Script))
	{
		UE_LOG(LogBloodlines, Error, TEXT("No game to start: run unreal/setup.sh from the port's folder (it writes Config/BloodlinesLink.ini)"));
		return;
	}
	Game = FPlatformProcess::CreateProc(TEXT("/bin/sh"), *FString::Printf(TEXT("\"%s\""), *Script), false, true, true, nullptr, 0, nullptr, nullptr);
	UE_LOG(LogBloodlines, Log, TEXT("Started the game: %s"), Game.IsValid() ? *Script : TEXT("failed"));
}

void UBLLinkSubsystem::Deinitialize()
{
	if (Input.IsValid() && FSlateApplication::IsInitialized()) FSlateApplication::Get().UnregisterInputPreProcessor(Input);
	Input.Reset();
	if (DrawHandle.IsValid()) UDebugDrawService::Unregister(DrawHandle);
	DrawHandle.Reset();
	// The HUD's last draws, queued for the render thread, still read its texture: they are
	// finished before the texture can go (Play stopping crashed drawing a freed one).
	FlushRenderingCommands();
	if (Game.IsValid())
	{
		if (FPlatformProcess::IsProcRunning(Game)) FPlatformProcess::TerminateProc(Game);
		FPlatformProcess::CloseProc(Game);
	}
	if (CameraSocket >= 0) ::close(CameraSocket);
	if (InputSocket >= 0) ::close(InputSocket);
	CameraSocket = InputSocket = -1;
	if (Shared) ::munmap((void*)Shared, SharedSize);
	Shared = nullptr;
	if (Scene) ::munmap((void*)Scene, SceneSize);
	Scene = nullptr;
	Super::Deinitialize();
}

void UBLLinkSubsystem::Send(uint32 Kind, int32 A, int32 B, uint32 Ch, uint32 Repeat)
{
	if (InputSocket < 0) return;
	FInputPacket P = {{'B', 'L', 'I', 'N'}, Kind, A, B, Ch, Repeat};
	sockaddr_in To = {};
	To.sin_family = AF_INET, To.sin_port = htons(InputPort), To.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	::sendto(InputSocket, &P, sizeof P, MSG_DONTWAIT, (sockaddr*)&To, sizeof To);
}

bool UBLLinkSubsystem::HasKeyboard() const
{
	const UGameViewportClient* V = GetWorld() ? GetWorld()->GetGameViewport() : nullptr;
	return V && V->Viewport && V->Viewport->HasFocus();
}

bool UBLLinkSubsystem::HasMouse() const
{
	const UGameViewportClient* V = GetWorld() ? GetWorld()->GetGameViewport() : nullptr;
	return V && V->Viewport && V->Viewport->HasMouseCapture();
}

void UBLLinkSubsystem::Tick(float DeltaTime)
{
	if (!bStarted || CameraSocket < 0) return;
	if (Game.IsValid() && !FPlatformProcess::IsProcRunning(Game))
	{
		// The game was quit from its own menu: so is play.
		int32 Code = 0;
		FPlatformProcess::GetProcReturnCode(Game, &Code);
		FPlatformProcess::CloseProc(Game);
		UE_LOG(LogBloodlines, Log, TEXT("The game ended (%d); stopping play"), Code);
		if (APlayerController* PC = GetWorld()->GetFirstPlayerController()) PC->ConsoleCommand(TEXT("quit"));
		return;
	}
	ReadCamera();
	ReadHud();
	ReadScene();
	APlayerController* PC = GetWorld()->GetFirstPlayerController();
	if (PC && Camera && PC->GetViewTarget() != Camera)
	{
		PC->bAutoManageActiveCameraTarget = false;
		PC->SetViewTarget(Camera);
	}
	// BL_UE_SHOT=n, for checking: a screenshot at play's nth tick (Saved/Screenshots/.../bl_play.png),
	// then Unreal quits.
	static const int32 ShotAt = FCString::Atoi(*FPlatformMisc::GetEnvironmentVariable(TEXT("BL_UE_SHOT")));
	if (ShotAt > 0 && ++Ticks == ShotAt) FScreenshotRequest::RequestScreenshot(FPaths::ScreenShotDir() / TEXT("bl_play.png"), true, false);
	if (ShotAt > 0 && Ticks == ShotAt + 30) FPlatformMisc::RequestExit(false, TEXT("BL_UE_SHOT"));
}

void UBLLinkSubsystem::ReadCamera()
{
	FCameraPacket P, Last;
	bool bAny = false;
	while (::recv(CameraSocket, &P, sizeof P, 0) == ssize_t(sizeof P))
		if (!FMemory::Memcmp(P.Magic, "BLUE", 4)) Last = P, bAny = true;
	if (!bAny || !Camera) return;
	auto ToUnreal = [](const float* V) { return FVector(V[0], -V[1], V[2]); };
	const FVector Position = ToUnreal(Last.Position) * Scale;
	const FRotator Rotation = FRotationMatrix::MakeFromXZ(ToUnreal(Last.Rows[2]), ToUnreal(Last.Rows[1])).Rotator();
	Camera->SetActorLocationAndRotation(Position, Rotation);
	if (Last.P00 > 0) Camera->GetCameraComponent()->SetFieldOfView(FMath::RadiansToDegrees(2 * FMath::Atan(1 / Last.P00)));
}

void UBLLinkSubsystem::ReadHud()
{
	const double Now = FPlatformTime::Seconds();
	if (Shared && Now - SharedCheck > 2)
	{
		// Nothing new for a while: the game may have started again with new shared memory.
		::munmap((void*)Shared, SharedSize);
		Shared = nullptr;
	}
	if (!Shared)
	{
		if (Now - SharedCheck < 0.5) return;
		SharedCheck = Now;
		const int Fd = ::shm_open("/bl_ue_hud", O_RDONLY);
		if (Fd < 0) return;
		struct stat St;
		if (::fstat(Fd, &St) == 0 && St.st_size > off_t(sizeof(FHudHeader)))
		{
			void* P = ::mmap(nullptr, size_t(St.st_size), PROT_READ, MAP_SHARED, Fd, 0);
			if (P != MAP_FAILED) Shared = (const uint8*)P, SharedSize = size_t(St.st_size);
		}
		::close(Fd);
		if (!Shared) return;
	}
	const FHudHeader* H = (const FHudHeader*)Shared;
	const uint32 Seq = __atomic_load_n(&H->Seq, __ATOMIC_ACQUIRE);
	if ((Seq & 1) || Seq == HudSeq || FMemory::Memcmp(H->Magic, "BLHD", 4)) return;
	const FHudHeader Head = *H;
	const size_t Bytes = size_t(Head.Width) * Head.Height * 4;
	uint8* Pixels = nullptr;
	if (Head.Frame != HudFrame && Head.Width && Head.Height && Bytes <= SharedSize - sizeof(FHudHeader))
	{
		Pixels = new uint8[Bytes];
		FMemory::Memcpy(Pixels, Shared + sizeof(FHudHeader), Bytes);
	}
	__atomic_thread_fence(__ATOMIC_ACQUIRE);
	if (__atomic_load_n(&H->Seq, __ATOMIC_RELAXED) != Seq)
	{
		delete[] Pixels;  // written meanwhile: next tick
		return;
	}
	HudSeq = Seq;
	SharedCheck = Now;
	bCursorShown = Head.CursorShown != 0;
	Cursor = FIntPoint(Head.CursorX, Head.CursorY);
	if (!Pixels) return;
	HudFrame = Head.Frame;
	if (!Hud || HudWidth != Head.Width || HudHeight != Head.Height)
	{
		if (Hud) FlushRenderingCommands();  // the old one's draws finished first (as in Deinitialize)
		Hud = UTexture2D::CreateTransient(Head.Width, Head.Height, PF_B8G8R8A8, TEXT("BloodlinesHud"));
		Hud->SRGB = true;
		Hud->Filter = TF_Bilinear;
		Hud->UpdateResource();
		HudWidth = Head.Width, HudHeight = Head.Height;
	}
	FUpdateTextureRegion2D* Region = new FUpdateTextureRegion2D(0, 0, 0, 0, Head.Width, Head.Height);
	Hud->UpdateTextureRegions(0, 1, Region, Head.Width * 4, 4, Pixels,
		[](uint8* Data, const FUpdateTextureRegion2D* R) { delete[] Data; delete R; });
}

void UBLLinkSubsystem::DrawHud(UCanvas* Canvas, APlayerController*)
{
	if (!Canvas || !Hud || !Hud->GetResource() || !HudWidth || !HudHeight) return;
	// The canvas counts in pixels but draws scaled by the screen's (Retina's) scale: the whole
	// viewport is its size in pixels over that scale.
	const float Dpi = Canvas->Canvas ? Canvas->Canvas->GetDPIScale() : 1.f;
	const FVector2D Size = FVector2D(Canvas->SizeX, Canvas->SizeY) / FMath::Max(Dpi, 0.01f);
	// The game's colours are already multiplied by their alpha (they were blended over black).
	FCanvasTileItem Tile(FVector2D::ZeroVector, Hud->GetResource(), Size, FLinearColor::White);
	Tile.BlendMode = SE_BLEND_AlphaComposite;
	Canvas->DrawItem(Tile);
	if (!bCursorShown) return;
	// The game's cursor, where the game has it: an arrow, white with a black edge.
	const FVector2D Tip(Cursor.X * Size.X / HudWidth, Cursor.Y * Size.Y / HudHeight);
	const float S = FMath::Max(1.f, Size.Y / 1080.f);
	auto Arrow = [&](float Grow, const FLinearColor& Color)
	{
		FCanvasTriangleItem Tri(Tip + FVector2D(-0.7f, -1.5f) * Grow * S, Tip + FVector2D(-0.7f, 17.f + 2.f * Grow) * S,
			Tip + FVector2D(12.f + 1.6f * Grow, 12.f + 0.8f * Grow) * S, GWhiteTexture);
		Tri.SetColor(Color);
		Canvas->DrawItem(Tri);
	};
	Arrow(1.f, FLinearColor::Black);
	Arrow(0.f, FLinearColor::White);
}

// The model's mesh, loaded the first time it is drawn: /Game/Models/<stem>/SkeletalMeshes/<stem>
// or StaticMeshes/<stem>, the stem as tools/ue_models.py model_stem makes it from the model's
// name: m_<file name>_<the first 6 hex digits of the MD5 of the name>.
UObject* UBLLinkSubsystem::ModelAsset(uint32 Id)
{
	if (Id >= uint32(ModelNames.Num())) return nullptr;
	if (ModelTried[Id]) return ModelAssets[Id];
	ModelTried[Id] = true;
	const FString Name = ModelNames[Id].ToLower();
	FString Base = FPaths::GetBaseFilename(Name), Stem = TEXT("m_");
	bool bRun = false;
	for (TCHAR C : Base)
	{
		const bool bKeep = (C >= 'a' && C <= 'z') || (C >= '0' && C <= '9') || C == '_';
		if (bKeep) Stem.AppendChar(C);
		else if (!bRun) Stem.AppendChar('_');
		bRun = !bKeep;
	}
	Stem += TEXT("_") + FMD5::HashAnsiString(*Name).Left(6);
	for (const TCHAR* Kind : {TEXT("SkeletalMeshes"), TEXT("StaticMeshes")})
	{
		const FString Path = FString::Printf(TEXT("/Game/Models/%s/%s/%s.%s"), *Stem, Kind, *Stem, *Stem);
		if (UObject* A = LoadObject<UObject>(nullptr, *Path, nullptr, LOAD_NoWarn | LOAD_Quiet))
		{
			ModelAssets[Id] = A;
			if (USkeletalMesh* SK = Cast<USkeletalMesh>(A))
			{
				// Bones named b<number>_<name>: the game's bone number.
				TArray<TPair<FName, int32>>& Map = BoneMaps.Add(A);
				const FReferenceSkeleton& Ref = SK->GetRefSkeleton();
				for (int32 B = 0; B < Ref.GetNum(); B++)
				{
					const FString N = Ref.GetBoneName(B).ToString();
					if (N.StartsWith(TEXT("b")) && N.Len() > 4 && FChar::IsDigit(N[1]))
						Map.Add({Ref.GetBoneName(B), FCString::Atoi(*N.Mid(1, 3))});
				}
			}
			return A;
		}
	}
	UE_LOG(LogBloodlines, Warning, TEXT("The game drew %s, which is not in /Game/Models (run unreal/setup.sh again to make it)"), *ModelNames[Id]);
	return nullptr;
}

void UBLLinkSubsystem::ReadScene()
{
	const double Now = FPlatformTime::Seconds();
	if (Scene && Now - SceneCheck > 2)
	{
		::munmap((void*)Scene, SceneSize);  // nothing new for a while: the game may have started again
		Scene = nullptr;
	}
	if (!Scene)
	{
		if (Now - SceneCheck < 0.5) return;
		SceneCheck = Now;
		const int Fd = ::shm_open("/bl_ue_scene", O_RDONLY);
		if (Fd < 0) return;
		struct stat St;
		if (::fstat(Fd, &St) == 0 && St.st_size > off_t(sizeof(FSceneHeader)))
		{
			void* P = ::mmap(nullptr, size_t(St.st_size), PROT_READ, MAP_SHARED, Fd, 0);
			if (P != MAP_FAILED) Scene = (const uint8*)P, SceneSize = size_t(St.st_size);
		}
		::close(Fd);
		if (!Scene) return;
	}
	const FSceneHeader* H = (const FSceneHeader*)Scene;
	const uint32 Seq = __atomic_load_n(&H->Seq, __ATOMIC_ACQUIRE);
	if ((Seq & 1) || Seq == SceneSeq || FMemory::Memcmp(H->Magic, "BLSC", 4)) return;
	const size_t Bytes = FMath::Min<size_t>(H->Bytes, SceneSize - sizeof(FSceneHeader));
	SceneCopy.SetNumUninitialized(int32(sizeof(FSceneHeader) + Bytes));
	FMemory::Memcpy(SceneCopy.GetData(), Scene, SceneCopy.Num());
	__atomic_thread_fence(__ATOMIC_ACQUIRE);
	if (__atomic_load_n(&H->Seq, __ATOMIC_RELAXED) != Seq) return;  // written meanwhile: next tick
	SceneSeq = Seq, SceneCheck = Now;
	const FSceneHeader& Head = *(const FSceneHeader*)SceneCopy.GetData();
	if (Head.Frame == SceneFrame) return;
	SceneFrame = Head.Frame;
	UWorld* World = GetWorld();

	// The game's matrix (3 rows of 4, from the model's pose to the world, game units and axes)
	// as Unreal's: its axes have y the other way, and are in centimetres.
	auto ToUnreal = [](const float* G)
	{
		FMatrix M = FMatrix::Identity;
		const float S[3] = {1, -1, 1};
		for (int32 R = 0; R < 3; R++)
		{
			for (int32 C = 0; C < 3; C++) M.M[C][R] = S[R] * G[4 * R + C] * S[C];
			M.M[3][R] = S[R] * G[4 * R + 3] * Scale;
		}
		return FTransform(M);
	};
	TArray<bool> Used;
	Used.Init(false, SceneActors.Num());
	TArray<int32> RecordSlot;  // each model's actor, for its faces
	const uint8* At = SceneCopy.GetData() + sizeof(FSceneHeader);
	const uint8* End = SceneCopy.GetData() + SceneCopy.Num();
	for (uint32 K = 0; K < Head.Models && At + sizeof(FSceneModel) <= End; K++)
	{
		const FSceneModel* Md = (const FSceneModel*)At;
		const float* Bones = (const float*)(At + sizeof(FSceneModel));
		At += sizeof(FSceneModel) + size_t(Md->Bones) * 48;
		if (At > End || !Md->Bones) break;
		RecordSlot.Add(INDEX_NONE);
		UObject* Asset = ModelAsset(Md->Id);
		if (!Asset) continue;
		// The first actor of this model not shown yet this frame, else a new one.
		int32 Slot = INDEX_NONE;
		for (int32 I = 0; I < SceneActors.Num() && Slot == INDEX_NONE; I++)
			if (!Used[I] && SceneActorModel[I] == int32(Md->Id) && SceneActors[I]) Slot = I;
		if (Slot == INDEX_NONE)
		{
			AActor* A = nullptr;
			if (USkeletalMesh* SK = Cast<USkeletalMesh>(Asset))
			{
				A = World->SpawnActor<AActor>();
				UPoseableMeshComponent* C = NewObject<UPoseableMeshComponent>(A, TEXT("Model"));
				C->SetMobility(EComponentMobility::Movable);
				C->SetSkinnedAssetAndUpdate(SK);
				C->bComponentUseFixedSkelBounds = true;  // its bounds round where it is placed (below)
				C->SetBoundsScale(2.f);
				A->SetRootComponent(C);
				C->RegisterComponent();
			}
			else if (UStaticMesh* SM = Cast<UStaticMesh>(Asset))
			{
				AStaticMeshActor* S = World->SpawnActor<AStaticMeshActor>();
				S->GetStaticMeshComponent()->SetMobility(EComponentMobility::Movable);
				S->GetStaticMeshComponent()->SetStaticMesh(SM);
				A = S;
			}
			if (!A) continue;
			A->SetActorEnableCollision(false);
			Slot = SceneActors.Add(A);
			SceneActorModel.Add(int32(Md->Id));
			SceneFaces.AddDefaulted();
			Used.Add(false);
		}
		Used[Slot] = true;
		RecordSlot.Last() = Slot;
		AActor* A = SceneActors[Slot];
		A->SetActorHiddenInGame(false);
		if (UPoseableMeshComponent* C = Cast<UPoseableMeshComponent>(A->GetRootComponent()))
		{
			// Placed at its first bone, every bone then relative to that (the skeleton's root
			// stays at the component's origin, every bone under it).
			int32 First = 0;
			while (First < int32(Md->Bones) && !(Md->Set[First / 32] >> (First % 32) & 1)) First++;
			const FTransform Origin(ToUnreal(Bones + 12 * FMath::Min(First, int32(Md->Bones) - 1)).GetLocation());
			C->SetWorldTransform(Origin);
			if (const TArray<TPair<FName, int32>>* Map = BoneMaps.Find(Asset))
				for (const TPair<FName, int32>& B : *Map)
					if (B.Value < int32(Md->Bones))
						C->SetBoneTransformByName(B.Key, ToUnreal(Bones + 12 * B.Value).GetRelativeTransform(Origin), EBoneSpaces::ComponentSpace);
		}
		else
			A->SetActorTransform(ToUnreal(Bones));
	}
	for (int32 I = 0; I < SceneActors.Num(); I++)
		if (!Used[I] && SceneActors[I]) SceneActors[I]->SetActorHiddenInGame(true);
	if (RecordSlot.Num() == int32(Head.Models)) ShowFaces(At, End, Head.Faces, RecordSlot);
	// The brush entities where the game drew them; those it did not draw, hidden.
	TSet<int32> Drawn;
	for (uint32 I = 0; I < FMath::Min<uint32>(Head.Brushes, 256); I++)
		if (TWeakObjectPtr<AActor>* B = Brushes.Find(int32(Head.Brush[I].Model)))
			if (AActor* A = B->Get())
			{
				A->SetActorTransform(ToUnreal(Head.Brush[I].M));
				A->SetActorHiddenInGame(false);
				Drawn.Add(int32(Head.Brush[I].Model));
			}
	for (const TPair<int32, TWeakObjectPtr<AActor>>& B : Brushes)
		if (AActor* A = B.Value.Get(); A && !Drawn.Contains(B.Key)) A->SetActorHiddenInGame(true);
	ShowLights(Head);
}

// The model's material slot for a face's material (the index's name for it, its texture's file
// name): tools/ue_models.py names a model's slots p_<the material's path, each run of other
// characters than a-z, 0-9 and _ as one _>, so the slot ends in _<the name made the same way>.
int32 UBLLinkSubsystem::FaceSlot(const UObject* Asset, const FString& Material)
{
	const FString Key = Asset->GetPathName() + TEXT("|") + Material;
	if (const int32* Known = FaceSlots.Find(Key)) return *Known;
	FString Tail = TEXT("_");
	bool bRun = false;
	for (TCHAR C : Material.ToLower())
	{
		const bool bKeep = (C >= 'a' && C <= 'z') || (C >= '0' && C <= '9') || C == '_';
		if (bKeep) Tail.AppendChar(C);
		else if (!bRun) Tail.AppendChar('_');
		bRun = !bKeep;
	}
	int32 Slot = INDEX_NONE;
	if (const USkeletalMesh* SK = Cast<USkeletalMesh>(Asset))
	{
		const TArray<FSkeletalMaterial>& Mats = SK->GetMaterials();
		for (int32 I = 0; I < Mats.Num() && Slot == INDEX_NONE; I++)
			if (Mats[I].MaterialSlotName.ToString().ToLower().EndsWith(Tail) || Mats[I].ImportedMaterialSlotName.ToString().ToLower().EndsWith(Tail))
				Slot = I;
	}
	if (Slot == INDEX_NONE)
		UE_LOG(LogBloodlines, Warning, TEXT("%s has no material slot for the face material %s: Unreal draws its own"), *Asset->GetName(), *Material);
	return FaceSlots.Add(Key, Slot);
}

// The faces as the game drew them (ue_scene_face): per actor, each material's faces (the
// strips drawn of it, put together) in a section of a procedural mesh in the world, with
// the model's material for it, and the model's own section of it hidden; a material given
// no faces this frame, the other way round. A section's triangles are kept while they are
// the same, its vertices updated.
void UBLLinkSubsystem::ShowFaces(const uint8* At, const uint8* End, uint32 Count, const TArray<int32>& RecordSlot)
{
	TMap<int32, TMap<FString, TArray<const FSceneFace*>>> ByActor;
	for (uint32 K = 0; K < Count && At + sizeof(FSceneFace) <= End; K++)
	{
		const FSceneFace* F = (const FSceneFace*)At;
		if (At + FaceBytes(*F) > End) break;
		At += FaceBytes(*F);
		if (F->Model >= uint32(RecordSlot.Num()) || RecordSlot[F->Model] == INDEX_NONE || !F->NVerts || !F->NTris) continue;
		char Name[sizeof F->Material + 1] = {};
		FMemory::Memcpy(Name, F->Material, sizeof F->Material);
		ByActor.FindOrAdd(RecordSlot[F->Model]).FindOrAdd(FString(ANSI_TO_TCHAR(Name))).Add(F);
	}
	TArray<FVector> Pos, Nrm;
	TArray<FVector2D> UV;
	TArray<int32> Tris;
	TArray<FProcMeshTangent> Tan;
	TArray<FVector3f> SumU, SumV;
	for (int32 I = 0; I < SceneActors.Num() && I < SceneFaces.Num(); I++)
	{
		FActorFaces& State = SceneFaces[I];
		AActor* A = SceneActors[I];
		UPoseableMeshComponent* C = A ? Cast<UPoseableMeshComponent>(A->GetRootComponent()) : nullptr;
		const TMap<FString, TArray<const FSceneFace*>>* Mine = ByActor.Find(I);
		if (!C || (!Mine && !State.Sections.Num())) continue;
		UProceduralMeshComponent* P = State.Mesh.Get();
		for (TPair<FString, FFaceSection>& S : State.Sections)
			if (S.Value.bShown && (!Mine || !Mine->Contains(S.Key)))
			{
				if (P) P->SetMeshSectionVisible(S.Value.Section, false);
				ShowModelSection(C, S.Value.Slot, true);
				S.Value.bShown = false;
			}
		if (!Mine) continue;
		if (!P)
		{
			P = NewObject<UProceduralMeshComponent>(A, TEXT("Faces"));
			P->SetMobility(EComponentMobility::Movable);
			P->SetUsingAbsoluteLocation(true);
			P->SetUsingAbsoluteRotation(true);
			P->SetUsingAbsoluteScale(true);
			P->SetupAttachment(C);
			P->RegisterComponent();
			P->SetWorldTransform(FTransform::Identity);  // the faces' vertices are in the world
			State.Mesh = P;
		}
		for (const TPair<FString, TArray<const FSceneFace*>>& M : *Mine)
		{
			FFaceSection* Sec = State.Sections.Find(M.Key);
			if (!Sec)
			{
				Sec = &State.Sections.Add(M.Key);
				Sec->Section = State.Sections.Num() - 1;
				Sec->Slot = FaceSlot(C->GetSkinnedAsset(), M.Key);
			}
			if (Sec->Slot == INDEX_NONE) continue;
			// Its strips put together, in Unreal's axes (y the other way) and centimetres.
			Pos.Reset(), Nrm.Reset(), UV.Reset(), Tris.Reset();
			uint32 Topology = 0;
			for (const FSceneFace* F : M.Value)
			{
				const float* V = (const float*)(F + 1);
				const uint16* T = (const uint16*)(V + 8 * F->NVerts);
				const int32 Base = Pos.Num();
				for (uint32 J = 0; J < F->NVerts; J++, V += 8)
				{
					Pos.Add(FVector(V[0], -V[1], V[2]) * Scale);
					Nrm.Add(FVector(V[3], -V[4], V[5]));
					UV.Add(FVector2D(V[6], V[7]));
				}
				// Each triangle's second and third corners swapped: y the other way turns the game's
				// order around, and Unreal draws a triangle's side by its order.
				for (uint32 J = 0; J < 3 * F->NTris; J++)
				{
					const uint16 Ix = T[J % 3 == 0 ? J : J % 3 == 1 ? J + 1 : J - 1];
					Tris.Add(Base + (Ix < F->NVerts ? Ix : 0));
				}
				Topology = FCrc::MemCrc32(T, F->NTris * 6, Topology ^ F->NVerts);
			}
			// Tangents along the texture's u, the bitangent's side along its v (as Unreal makes
			// them for a mesh: KismetProceduralMeshLibrary's CalculateTangentsForMesh); the
			// triangles' own normals where the game gave none.
			SumU.Init(FVector3f::ZeroVector, Pos.Num());
			SumV.Init(FVector3f::ZeroVector, Pos.Num());
			bool bNoNormals = true;
			for (int32 J = 0; J < Nrm.Num() && bNoNormals; J++) bNoNormals = Nrm[J].IsNearlyZero();
			for (int32 J = 0; J + 2 < Tris.Num(); J += 3)
			{
				const int32 Ia = Tris[J], Ib = Tris[J + 1], Ic = Tris[J + 2];
				const FVector3f E1 = FVector3f(Pos[Ib] - Pos[Ia]), E2 = FVector3f(Pos[Ic] - Pos[Ia]);
				const FVector2D D1 = UV[Ib] - UV[Ia], D2 = UV[Ic] - UV[Ia];
				const double Det = D1.X * D2.Y - D2.X * D1.Y;
				if (bNoNormals)
					for (int32 Ix : {Ia, Ib, Ic}) Nrm[Ix] += FVector(E2 ^ E1);
				if (FMath::Abs(Det) < 1e-12) continue;
				const float R = float(1.0 / Det);
				const FVector3f U = (E1 * float(D2.Y) - E2 * float(D1.Y)) * R, W = (E2 * float(D1.X) - E1 * float(D2.X)) * R;
				for (int32 Ix : {Ia, Ib, Ic}) SumU[Ix] += U, SumV[Ix] += W;
			}
			Tan.SetNum(Pos.Num());
			for (int32 J = 0; J < Pos.Num(); J++)
			{
				const FVector N = Nrm[J] = Nrm[J].GetSafeNormal();
				FVector X = FVector(SumU[J]) - N * (FVector(SumU[J]) | N), Y;
				if (X.IsNearlyZero()) N.FindBestAxisVectors(X, Y);
				else X.Normalize();
				Tan[J] = FProcMeshTangent(X, ((N ^ X) | FVector(SumV[J])) < 0);
			}
			static const TArray<FColor> NoColors;
			if (Sec->NVerts == Pos.Num() && Sec->Topology == Topology)
				P->UpdateMeshSection(Sec->Section, Pos, Nrm, UV, NoColors, Tan);
			else
			{
				P->CreateMeshSection(Sec->Section, Pos, Tris, Nrm, UV, NoColors, Tan, false);
				P->SetMaterial(Sec->Section, C->GetMaterial(Sec->Slot));
				Sec->NVerts = Pos.Num(), Sec->Topology = Topology;
				Sec->bShown = false;
			}
			if (!Sec->bShown)
			{
				P->SetMeshSectionVisible(Sec->Section, true);
				ShowModelSection(C, Sec->Slot, false);
				Sec->bShown = true;
			}
		}
	}
}

// The lights with a light style as bright as the style now is; the game's dynamic lights as
// point lights (those that light the world: the entity lights, for models only, are left
// out). A dynamic light's brightness falls to nothing at its radius; its colour (1 a full
// byte) is matched at half its radius, as the level's lights are matched (build_level.py).
void UBLLinkSubsystem::ShowLights(const FSceneHeader& Head)
{
	for (const FStyledLight& L : StyledLights)
		if (ULightComponent* C = L.Light.Get())
		{
			const float K = L.Style >= 0 && L.Style < 64 ? Head.Style[L.Style] : 1.f;
			if (!FMath::IsNearlyEqual(C->Intensity, L.Base * K)) C->SetIntensity(L.Base * K);
		}
	int32 N = 0;
	for (uint32 I = 0; I < FMath::Min<uint32>(Head.Lights, 96); I++)
	{
		const FSceneLight& D = Head.Light[I];
		const float Peak = FMath::Max3(D.Color[0], D.Color[1], D.Color[2]);
		if ((D.Flags & 5) || D.Radius <= 0 || Peak <= 0) continue;
		if (N == DynamicLights.Num())
		{
			APointLight* P = GetWorld()->SpawnActor<APointLight>();
			P->GetLightComponent()->SetMobility(EComponentMobility::Movable);
			P->GetLightComponent()->SetCastShadows(false);
			Cast<UPointLightComponent>(P->GetLightComponent())->SetIntensityUnits(ELightUnits::Candelas);
			DynamicLights.Add(P);
		}
		APointLight* P = Cast<APointLight>(DynamicLights[N++]);
		if (!P) continue;
		UPointLightComponent* C = Cast<UPointLightComponent>(P->GetLightComponent());
		const float HalfM = D.Radius * 0.5f * 0.0254f;
		P->SetActorLocation(FVector(D.Origin[0], -D.Origin[1], D.Origin[2]) * Scale);
		C->SetAttenuationRadius(D.Radius * Scale);
		C->SetIntensity(Peak * 1.2f * PI * HalfM * HalfM);
		C->SetLightColor(FLinearColor(D.Color[0] / Peak, D.Color[1] / Peak, D.Color[2] / Peak));
		C->SetVisibility(true);
	}
	for (int32 I = N; I < DynamicLights.Num(); I++)
		if (DynamicLights[I]) DynamicLights[I]->GetLightComponent()->SetVisibility(false);
}
