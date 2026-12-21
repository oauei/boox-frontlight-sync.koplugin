-- main.lua
-- Boox Frontlight Sync: Links KOReader's brightness and warmth controls directly
-- to Onyx Boox hardware via android.onyx.hardware.DeviceController (JNI).

local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")

local plugin_name = (...)
local plugin_dir = ""
if type(plugin_name) == "string" then
    plugin_dir = plugin_name:match("(.-)[^/%.]+$") or ""
end

local BooxLightJNI = require(plugin_dir .. "lib/boox_light_jni")
local PowerDBridge = require(plugin_dir .. "lib/powerd_bridge")

local BooxFrontlightSync = WidgetContainer:extend{
    name = "boox_frontlight_sync",
    is_doc_only = false,
}

local SETTING_ENABLED = "boox_frontlight_sync_enabled"
local SETTING_VOLATILE = "boox_frontlight_sync_volatile"
local SETTING_SHOW_OVERLAY = "boox_frontlight_sync_show_overlay"

local function readBoolSetting(key, default_val)
    if G_reader_settings and G_reader_settings.readSetting then
        local val = G_reader_settings:readSetting(key)
        if val ~= nil then
            return val == true
        end
    end
    return default_val
end

local function saveBoolSetting(key, val)
    if G_reader_settings and G_reader_settings.saveSetting then
        G_reader_settings:saveSetting(key, val == true)
    end
end

local function isEnabledInSettings()
    return readBoolSetting(SETTING_ENABLED, true)
end

local function isVolatileInSettings()
    return readBoolSetting(SETTING_VOLATILE, true)
end

local function isShowOverlayInSettings()
    return readBoolSetting(SETTING_SHOW_OVERLAY, false)
end

local function openLuaFrontLightWidget()
    local ok_fl, FrontLightWidget = pcall(require, "ui/widget/frontlightwidget")
    if ok_fl and FrontLightWidget then
        UIManager:show(FrontLightWidget:new{})
    else
        UIManager:show(InfoMessage:new{
            text = _("Could not load KOReader FrontLightWidget."),
        })
    end
end

function BooxFrontlightSync:applyHooksIfEnabled()
    if not isEnabledInSettings() then
        PowerDBridge.removeHooks()
        return false
    end

    if not BooxLightJNI.state.probed then
        BooxLightJNI.probe()
    end

    BooxLightJNI.show_overlay = isShowOverlayInSettings()

    if not BooxLightJNI.state.available then
        logger.warn("[BooxFrontlightSync] Hardware unavailable: " .. tostring(BooxLightJNI.state.reason))
        return false
    end

    local powerd = Device.getPowerDevice and Device:getPowerDevice() or Device.powerd
    if not powerd then
        logger.warn("[BooxFrontlightSync] Device powerd unavailable")
        return false
    end

    return PowerDBridge.installHooks(Device, powerd, BooxLightJNI, openLuaFrontLightWidget, isVolatileInSettings())
end

function BooxFrontlightSync:init()
    BooxFrontlightSync.instance = self

    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end

    self:applyHooksIfEnabled()
end

function BooxFrontlightSync:onPause()
    if isEnabledInSettings() and PowerDBridge.hooked then
        PowerDBridge.restoreSystemHardware("pause")
    end
end

function BooxFrontlightSync:onSuspend()
    if isEnabledInSettings() and PowerDBridge.hooked then
        PowerDBridge.restoreSystemHardware("suspend")
    end
end

function BooxFrontlightSync:onExit()
    if isEnabledInSettings() and PowerDBridge.hooked then
        PowerDBridge.restoreSystemHardware("exit")
    end
end

function BooxFrontlightSync:onResume()
    if isEnabledInSettings() and PowerDBridge.hooked then
        PowerDBridge.onAppResume()
    end
end

function BooxFrontlightSync:onFocusChanged(has_focus)
    if has_focus and isEnabledInSettings() and PowerDBridge.hooked then
        PowerDBridge.syncFromHardware(true, true)
    end
end

function BooxFrontlightSync:onShowFlDialog()
    if isEnabledInSettings() and PowerDBridge.hooked then
        PowerDBridge.syncFromHardware(false, true)
    end
    return false
end

function BooxFrontlightSync:buildDiagnosticsText()
    local st = BooxLightJNI.state
    local powerd = Device.getPowerDevice and Device:getPowerDevice() or Device.powerd
    local lines = {
        "Boox Frontlight Sync Diagnostics",
        "--------------------------------",
        "Plugin enabled: " .. tostring(isEnabledInSettings()),
        "Volatile mode: " .. tostring(isVolatileInSettings()),
        "Show Boox overlay: " .. tostring(isShowOverlayInSettings()),
        "PowerD hooked: " .. tostring(PowerDBridge.hooked),
        "JNI available: " .. tostring(st.available),
        "Mode: " .. tostring(st.mode),
        "Status: " .. tostring(st.reason),
    }

    if st.available then
        table.insert(lines, string.format(
            "Channels: br_type=%s (max=%d), warmth_type=%s (max=%d)",
            tostring(st.brightness_type), st.brightness_max,
            tostring(st.warmth_type), st.warmth_max
        ))
        local br = BooxLightJNI.getBrightness()
        if br then
            table.insert(lines, string.format(
                "HW Brightness: %d / %d (on=%s)",
                br.value, br.max, tostring(br.is_on)
            ))
        end
        if BooxLightJNI.hasWarmth() then
            local wm = BooxLightJNI.getWarmth()
            if wm then
                table.insert(lines, string.format(
                    "HW Warmth: %d / %d (on=%s)",
                    wm.value, wm.max, tostring(wm.is_on)
                ))
            end
        end
        if PowerDBridge.volatile and PowerDBridge._saved_hw then
            local sb = PowerDBridge._saved_hw.brightness
            local sw = PowerDBridge._saved_hw.warmth
            table.insert(lines, string.format(
                "Saved Boox baseline: br=%s(on=%s), warmth=%s, dirty=%s",
                sb and tostring(sb.value) or "nil",
                sb and tostring(sb.is_on) or "nil",
                sw and tostring(sw.value) or "nil",
                tostring(PowerDBridge._dirty)
            ))
        end
    else
        table.insert(lines, "")
        table.insert(lines, "If DeviceController methods are blocked by Android hidden API policy, run once via ADB:")
        table.insert(lines, "adb shell settings put global hidden_api_policy 1")
    end

    if powerd then
        table.insert(lines, string.format(
            "KOReader PowerD: intensity=%s%%, warmth=%s%%, on=%s",
            tostring(powerd.fl_intensity), tostring(powerd.fl_warmth), tostring(powerd.is_fl_on)
        ))
    end

    return table.concat(lines, "\n")
end

function BooxFrontlightSync:addToMainMenu(menu_items)
    menu_items.boox_frontlight_sync = {
        text = _("Boox Frontlight Sync"),
        sorting_hint = "device",
        sub_item_table = {
            {
                text = _("Enable Boox frontlight sync"),
                checked_func = function()
                    return isEnabledInSettings()
                end,
                callback = function()
                    local next_val = not isEnabledInSettings()
                    saveBoolSetting(SETTING_ENABLED, next_val)
                    if next_val then
                        BooxLightJNI.reset()
                        local ok = self:applyHooksIfEnabled()
                        UIManager:show(Notification:new{
                            text = ok and _("Boox Frontlight Sync enabled.")
                                or _("Boox Frontlight Sync enabled, but hardware probe failed. Check Diagnostics."),
                        })
                    else
                        PowerDBridge.removeHooks()
                        UIManager:show(Notification:new{
                            text = _("Boox Frontlight Sync disabled."),
                        })
                    end
                end,
            },
            {
                text = _("Volatile mode (restore Boox light on leave)"),
                checked_func = function()
                    return isVolatileInSettings()
                end,
                callback = function()
                    local next_val = not isVolatileInSettings()
                    saveBoolSetting(SETTING_VOLATILE, next_val)
                    PowerDBridge.setVolatile(next_val)
                    UIManager:show(Notification:new{
                        text = next_val
                            and _("Volatile mode enabled: Boox light restores when leaving KOReader.")
                            or _("Volatile mode disabled: KOReader light changes persist globally."),
                    })
                end,
            },
            {
                text = _("Show Boox overlay bar"),
                checked_func = function()
                    return isShowOverlayInSettings()
                end,
                callback = function()
                    local next_val = not isShowOverlayInSettings()
                    saveBoolSetting(SETTING_SHOW_OVERLAY, next_val)
                    BooxLightJNI.show_overlay = next_val
                    UIManager:show(Notification:new{
                        text = next_val
                            and _("Boox brightness/warmth overlay bar enabled.")
                            or _("Boox brightness/warmth overlay bar suppressed."),
                    })
                end,
            },
            {
                text = _("Open frontlight controls"),
                enabled_func = function()
                    return PowerDBridge.hooked
                end,
                callback = function()
                    PowerDBridge.syncFromHardware(false, true)
                    openLuaFrontLightWidget()
                end,
            },
            {
                text = _("Sync from Boox now"),
                enabled_func = function()
                    return PowerDBridge.hooked
                end,
                callback = function()
                    local ok = PowerDBridge.syncFromHardware(true, true)
                    local powerd = Device.getPowerDevice and Device:getPowerDevice() or Device.powerd
                    if ok and powerd then
                        UIManager:show(Notification:new{
                            text = string.format(
                                _("Synced: Brightness %d%%, Warmth %d%%"),
                                powerd.fl_intensity or 0, powerd.fl_warmth or 0
                            ),
                        })
                    else
                        UIManager:show(Notification:new{
                            text = _("Could not read Boox frontlight state."),
                        })
                    end
                end,
            },
            {
                text = _("Status & Diagnostics"),
                keep_menu_open = true,
                callback = function()
                    if not BooxLightJNI.state.probed then
                        BooxLightJNI.probe()
                    end
                    UIManager:show(InfoMessage:new{
                        text = self:buildDiagnosticsText(),
                    })
                end,
            },
        },
    }
end

return BooxFrontlightSync
