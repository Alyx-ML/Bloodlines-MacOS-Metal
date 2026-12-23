"""Shared by init_unreal.py (as the editor opens) and build_level.py (when it runs in the
open editor): the meshes' distance fields for Lumen."""
import unreal


def lumen_ready():
    """Distance fields for Lumen's rays as if the map's surfaces were two-sided: its walls are
    open shells seen from one side, which Unreal's distance fields (made for closed meshes)
    otherwise leave out, so Lumen's bounced light passed through them to the sky. The world's
    cells get twice the detail (thin walls). Done here, once for each new mesh, as the setting
    can only be changed with the editor open (build_level.py runs without it)."""
    sms = unreal.get_editor_subsystem(unreal.StaticMeshEditorSubsystem)
    reg = unreal.AssetRegistryHelpers.get_asset_registry()
    n = 0
    for a in reg.get_assets_by_path("/Game/Meshes", recursive=True):
        if str(a.asset_class_path.asset_name) != "StaticMesh":
            continue
        mesh = a.get_asset()
        b = sms.get_lod_build_settings(mesh, 0)
        if b.generate_distance_field_as_if_two_sided:
            continue
        b.generate_distance_field_as_if_two_sided = True
        b.distance_field_resolution_scale = 2.0 if "/World/" in str(a.package_name) + "/" else 1.0
        sms.set_lod_build_settings(mesh, 0, b)
        unreal.EditorAssetLibrary.save_loaded_asset(mesh, only_if_is_dirty=False)
        n += 1
    if n:
        unreal.log_warning("[bl] %d meshes given two-sided distance fields" % n)
