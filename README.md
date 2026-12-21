# Boox Frontlight Sync (`boox-frontlight-sync.koplugin`)

Links KOReader's brightness and warmth controls directly to Onyx Boox hardware on Android 11+ devices (tested on Onyx Boox NoteAir5C, Android 15) without requiring `hidden_api_policy` ADB tweaks.

## Why This Exists

On modern Onyx Boox devices (Android 11–15), KOReader's built-in `OnyxAdbLightsController` uses Java reflection to invoke `android.onyx.hardware.DeviceController`. Android's hidden API enforcement blocks those reflection calls (`blocked, reflection, denied`), leaving KOReader displaying frontlight sliders and gestures that do not change the physical LEDs.

`boox-frontlight-sync.koplugin` calls `android.onyx.hardware.DeviceController` directly from LuaJIT via Android JNI (`withJNIEnv`), hooks KOReader's `AndroidPowerD` and `Device:showLightDialog()`, and keeps KOReader bidirectionally synchronized with Boox Control Center changes.

## Features

- **Direct JNI Hardware Control**: Calls `DeviceController.getLightValue`, `getMaxLightValue`, `isLightOn`, `setLightValue(type, value, flags)`, `openFrontLight`, and `closeFrontLight` directly.
- **Silent Updates (Default On)**: Uses `FLAGS_NONE (0)` by default to suppress Boox's side brightness/warmth overlay bar, with an optional menu toggle to re-enable it (`FLAGS_SHOW_DIALOG_UI = 1`).
- **Automatic Hardware Mode Detection**:
  - **CTM Mode** (`LIGHT_TYPE_CTM_BRIGHTNESS = 7`, `LIGHT_TYPE_CTM_TEMPERATURE = 6`, e.g., NoteAir5C `0..32`).
  - **Dual Warm/Cold Mode** (`LIGHT_TYPE_CTM_COLD = 3`, `LIGHT_TYPE_CTM_WARM = 2`).
  - **Single-Channel Frontlight** (`LIGHT_TYPE_FL = 1`).
- **Bidirectional Sync**: Re-reads live Boox hardware state on startup, resume, focus regain (e.g., after using the Boox quick-settings shade), and before opening the Frontlight dialog.
- **Volatile Mode (Default On)**: Snapshots Boox system brightness and warmth before KOReader modifies them, restores the Boox baseline on `onPause` / `onSuspend` / `onExit` / plugin disable (covering minimize, app switch, standby, clean exit, and background OOM/pkill), and re-applies KOReader's settings on `onResume` while respecting any system light changes made in other apps.
- **Native Dialog Bypass**: Routes `Device:showLightDialog()` to KOReader's Lua `FrontLightWidget` so both sliders, gestures, and AutoWarmth use the working JNI bridge.
- **Clean Toggle & Diagnostics**: Enable/disable cleanly from `Device -> Boox Frontlight Sync` (restores all original KOReader hooks when disabled).
