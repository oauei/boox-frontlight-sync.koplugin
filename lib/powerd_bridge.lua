-- lib/powerd_bridge.lua
-- Hooks KOReader's Device and AndroidPowerD to route brightness/warmth through BooxLightJNI.
-- Supports volatile mode: snapshots Boox hardware state on entry and restores it on pause/suspend/exit.

local Event = require("ui/event")
local logger = require("logger")

local PowerDBridge = {
    hooked = false,
    volatile = true,
    _orig = {},
    _device = nil,
    _powerd = nil,
    _jni = nil,
    _saved_hw = nil,
    _ko_override = nil,
    _dirty = false,
    _restored = false,
}

local function clamp(val, lo, hi)
    if val < lo then return lo end
    if val > hi then return hi end
    return val
end

local function round(val)
    return math.floor(val + 0.5)
end

-- Maps KOReader brightness [fl_min..fl_max] (0..100) to Boox hardware [0..hw_max].
function PowerDBridge.intensityToHW(intensity, fl_max, hw_max)
    local max_ko = (fl_max and fl_max > 0) and fl_max or 100
    local max_hw = (hw_max and hw_max > 0) and hw_max or 32
    local clamped = clamp(tonumber(intensity) or 0, 0, max_ko)
    if clamped <= 0 then return 0 end
    local mapped = round(clamped * max_hw / max_ko)
    if mapped < 1 then mapped = 1 end
    return clamp(mapped, 0, max_hw)
end

-- Maps Boox hardware [0..hw_max] to KOReader brightness [0..fl_max] (0..100).
function PowerDBridge.hwToIntensity(hw_val, fl_max, hw_max)
    local max_ko = (fl_max and fl_max > 0) and fl_max or 100
    local max_hw = (hw_max and hw_max > 0) and hw_max or 32
    local clamped = clamp(tonumber(hw_val) or 0, 0, max_hw)
    return clamp(round(clamped * max_ko / max_hw), 0, max_ko)
end

-- Maps Boox native warmth [0..hw_max] to KOReader warmth [0..100].
function PowerDBridge.hwToWarmthPct(hw_val, hw_max)
    local max_hw = (hw_max and hw_max > 0) and hw_max or 32
    local clamped = clamp(tonumber(hw_val) or 0, 0, max_hw)
    return clamp(round(clamped * 100 / max_hw), 0, 100)
end

-- Maps KOReader warmth [0..100] to Boox native warmth [0..hw_max].
function PowerDBridge.warmthPctToHW(ko_pct, hw_max)
    local max_hw = (hw_max and hw_max > 0) and hw_max or 32
    local clamped = clamp(tonumber(ko_pct) or 0, 0, 100)
    return clamp(round(clamped * max_hw / 100), 0, max_hw)
end

local function snapshotHardware(jni)
    if not (jni and jni.state and jni.state.available) then
        return nil
    end
    local br = jni.getBrightness()
    if not br then
        return nil
    end
    local wm = jni.hasWarmth() and jni.getWarmth() or nil
    return {
        brightness = { value = br.value, max = br.max, is_on = br.is_on },
        warmth = wm and { value = wm.value, max = wm.max, is_on = wm.is_on } or nil,
    }
end

local function recordKOReaderOverride(powerd)
    if not powerd then return end
    PowerDBridge._dirty = true
    PowerDBridge._restored = false
    PowerDBridge._ko_override = {
        intensity = powerd.fl_intensity or 0,
        warmth = powerd.fl_warmth,
        is_on = (powerd.is_fl_on == true),
    }
end

function PowerDBridge.setVolatile(enabled)
    local next_val = (enabled == true)
    if PowerDBridge.volatile == next_val then
        return
    end
    PowerDBridge.volatile = next_val
    if next_val and PowerDBridge.hooked and PowerDBridge._jni then
        PowerDBridge._saved_hw = snapshotHardware(PowerDBridge._jni)
        PowerDBridge._dirty = false
        PowerDBridge._restored = false
        PowerDBridge._ko_override = nil
    elseif not next_val then
        PowerDBridge._saved_hw = nil
        PowerDBridge._dirty = false
        PowerDBridge._restored = false
        PowerDBridge._ko_override = nil
    end
end

function PowerDBridge.restoreSystemHardware(reason)
    if not (PowerDBridge.hooked and PowerDBridge.volatile) then
        return false
    end
    if not PowerDBridge._dirty or PowerDBridge._restored or not PowerDBridge._saved_hw then
        return false
    end
    local jni = PowerDBridge._jni
    if not (jni and jni.state and jni.state.available) then
        return false
    end

    local saved = PowerDBridge._saved_hw
    if saved.brightness then
        if saved.brightness.is_on and saved.brightness.value > 0 then
            jni.setBrightness(saved.brightness.value)
        else
            jni.turnOff()
        end
    end
    if saved.warmth and jni.hasWarmth() then
        jni.setWarmth(saved.warmth.value)
    end

    PowerDBridge._restored = true
    logger.info(string.format(
        "[BooxFrontlightSync] Restored Boox system light (%s): br=%s(on=%s), warmth=%s",
        tostring(reason or "leave"),
        saved.brightness and tostring(saved.brightness.value) or "nil",
        saved.brightness and tostring(saved.brightness.is_on) or "nil",
        saved.warmth and tostring(saved.warmth.value) or "nil"
    ))
    return true
end

function PowerDBridge.onAppResume()
    if not (PowerDBridge.hooked and PowerDBridge._powerd and PowerDBridge._jni) then
        return false
    end
    local jni = PowerDBridge._jni
    local powerd = PowerDBridge._powerd

    if PowerDBridge.volatile and PowerDBridge._restored then
        -- Re-snapshot external Boox system state in case the user adjusted it in another app
        local latest_sys = snapshotHardware(jni)
        if latest_sys then
            PowerDBridge._saved_hw = latest_sys
        end
        PowerDBridge._restored = false

        if PowerDBridge._dirty and PowerDBridge._ko_override then
            local ov = PowerDBridge._ko_override
            if ov.is_on and (ov.intensity or 0) > 0 then
                local hw_br = PowerDBridge.intensityToHW(ov.intensity, powerd.fl_max, jni.state.brightness_max)
                local hw_wm = (ov.warmth ~= nil and jni.hasWarmth())
                    and PowerDBridge.warmthPctToHW(ov.warmth, jni.state.warmth_max)
                    or nil
                jni.turnOn(hw_br, hw_wm)
            else
                jni.turnOff()
                if ov.warmth ~= nil and jni.hasWarmth() then
                    jni.setWarmth(PowerDBridge.warmthPctToHW(ov.warmth, jni.state.warmth_max))
                end
            end
            powerd.fl_intensity = ov.intensity
            powerd.is_fl_on = ov.is_on
            if ov.warmth ~= nil then
                powerd.fl_warmth = ov.warmth
            end
            logger.info(string.format(
                "[BooxFrontlightSync] Re-applied KOReader light on resume (intensity=%s%%, warmth=%s%%, on=%s)",
                tostring(ov.intensity), tostring(ov.warmth), tostring(ov.is_on)
            ))
            return true
        end
    end

    return PowerDBridge.syncFromHardware(true)
end

function PowerDBridge.syncFromHardware(broadcast)
    local powerd = PowerDBridge._powerd
    local jni = PowerDBridge._jni
    if not (PowerDBridge.hooked and powerd and jni and jni.state and jni.state.available) then
        return false
    end

    local changed = false
    local br = jni.getBrightness()
    if br then
        local new_on = br.is_on and (br.value > 0)
        local new_intensity = PowerDBridge.hwToIntensity(br.value, powerd.fl_max, br.max)
        if new_on then
            if powerd.fl_intensity ~= new_intensity then
                powerd.fl_intensity = new_intensity
                changed = true
            end
        else
            if powerd.fl_intensity == nil then
                powerd.fl_intensity = 0
            end
        end
        if powerd.is_fl_on ~= new_on then
            powerd.is_fl_on = new_on
            changed = true
        end
    end

    local wm = nil
    if jni.hasWarmth() then
        wm = jni.getWarmth()
        if wm then
            local new_warmth = PowerDBridge.hwToWarmthPct(wm.value, wm.max)
            if powerd.fl_warmth ~= new_warmth then
                powerd.fl_warmth = new_warmth
                changed = true
            end
        end
    end

    -- Keep volatile baseline or active override aligned with external Boox shade changes
    if PowerDBridge.volatile and not PowerDBridge._restored then
        if not PowerDBridge._dirty and br then
            PowerDBridge._saved_hw = {
                brightness = { value = br.value, max = br.max, is_on = br.is_on },
                warmth = wm and { value = wm.value, max = wm.max, is_on = wm.is_on } or nil,
            }
        elseif PowerDBridge._dirty and changed then
            PowerDBridge._ko_override = {
                intensity = powerd.fl_intensity or 0,
                warmth = powerd.fl_warmth,
                is_on = (powerd.is_fl_on == true),
            }
        end
    end

    if changed and broadcast ~= false then
        local ok_ui, UIManager = pcall(require, "ui/uimanager")
        if ok_ui and UIManager and UIManager.broadcastEvent then
            pcall(UIManager.broadcastEvent, UIManager, Event:new("FrontlightStateChanged"))
        end
    end
    return true, changed
end

function PowerDBridge.installHooks(device, powerd, jni, show_lua_dialog_cb, volatile_mode)
    if PowerDBridge.hooked then
        return true
    end
    if not (device and powerd and jni and jni.state and jni.state.available) then
        return false
    end

    PowerDBridge._device = device
    PowerDBridge._powerd = powerd
    PowerDBridge._jni = jni
    PowerDBridge.volatile = (volatile_mode ~= false)
    PowerDBridge._saved_hw = PowerDBridge.volatile and snapshotHardware(jni) or nil
    PowerDBridge._ko_override = nil
    PowerDBridge._dirty = false
    PowerDBridge._restored = false

    -- Snapshot originals for clean restoration
    PowerDBridge._orig = {
        fl_min = powerd.fl_min,
        fl_max = powerd.fl_max,
        fl_warmth_min = powerd.fl_warmth_min,
        fl_warmth_max = powerd.fl_warmth_max,
        warmth_scale = powerd.warmth_scale,
        frontlightIntensityHW = rawget(powerd, "frontlightIntensityHW"),
        setIntensityHW = rawget(powerd, "setIntensityHW"),
        frontlightWarmthHW = rawget(powerd, "frontlightWarmthHW"),
        setWarmthHW = rawget(powerd, "setWarmthHW"),
        isFrontlightOnHW = rawget(powerd, "isFrontlightOnHW"),
        turnOffFrontlightHW = rawget(powerd, "turnOffFrontlightHW"),
        turnOnFrontlightHW = rawget(powerd, "turnOnFrontlightHW"),
        dev_hasFrontlight = rawget(device, "hasFrontlight"),
        dev_hasNaturalLight = rawget(device, "hasNaturalLight"),
        dev_showLightDialog = rawget(device, "showLightDialog"),
    }

    -- Configure KOReader PowerD scale to match Boox hardware
    powerd.fl_min = 0
    powerd.fl_max = 100
    if jni.hasWarmth() then
        powerd.fl_warmth_min = 0
        powerd.fl_warmth_max = jni.state.warmth_max
        powerd.warmth_scale = 100 / powerd.fl_warmth_max
    end

    device.hasFrontlight = function() return true end
    if jni.hasWarmth() then
        device.hasNaturalLight = function() return true end
    end

    -- Route Android native light dialog to KOReader's Lua FrontLightWidget (which uses our hooked powerd)
    if type(show_lua_dialog_cb) == "function" then
        device.showLightDialog = function()
            PowerDBridge.syncFromHardware(false)
            show_lua_dialog_cb()
        end
    end

    local function ensureBaselineSnapshot()
        if PowerDBridge.volatile and not PowerDBridge._saved_hw then
            PowerDBridge._saved_hw = snapshotHardware(jni)
        end
    end

    powerd.frontlightIntensityHW = function(self)
        local br = jni.getBrightness()
        if not br then
            return self.fl_intensity or 0
        end
        if not br.is_on then
            return 0
        end
        return PowerDBridge.hwToIntensity(br.value, self.fl_max, br.max)
    end

    powerd.isFrontlightOnHW = function(self)
        local on = jni.isBrightnessOn()
        if on ~= nil then
            return on
        end
        return (self.fl_intensity or 0) > (self.fl_min or 0)
    end

    powerd.setIntensityHW = function(self, intensity)
        ensureBaselineSnapshot()
        local hw_val = PowerDBridge.intensityToHW(intensity, self.fl_max, jni.state.brightness_max)
        self.fl_intensity = intensity
        jni.setBrightness(hw_val)
        if self._decideFrontlightState then
            self:_decideFrontlightState()
        else
            self.is_fl_on = (hw_val > 0)
        end
        recordKOReaderOverride(self)
    end

    powerd.frontlightWarmthHW = function(self)
        if not jni.hasWarmth() then return 0 end
        local wm = jni.getWarmth()
        if not wm then
            return self.fl_warmth or 0
        end
        return PowerDBridge.hwToWarmthPct(wm.value, wm.max)
    end

    powerd.setWarmthHW = function(self, nat_warmth)
        if not jni.hasWarmth() then return end
        ensureBaselineSnapshot()
        jni.setWarmth(nat_warmth)
        recordKOReaderOverride(self)
    end

    powerd.turnOffFrontlightHW = function(self)
        if not self:isFrontlightOnHW() then
            return false
        end
        ensureBaselineSnapshot()
        jni.turnOff()
        self.is_fl_on = false
        recordKOReaderOverride(self)
        return false
    end

    powerd.turnOnFrontlightHW = function(self)
        ensureBaselineSnapshot()
        local target_int = self.fl_intensity or 0
        if target_int <= (self.fl_min or 0) then
            target_int = 10
            self.fl_intensity = target_int
        end
        local hw_br = PowerDBridge.intensityToHW(target_int, self.fl_max, jni.state.brightness_max)
        local hw_wm = nil
        if jni.hasWarmth() and self.fl_warmth ~= nil then
            hw_wm = PowerDBridge.warmthPctToHW(self.fl_warmth, jni.state.warmth_max)
        end
        jni.turnOn(hw_br, hw_wm)
        self.is_fl_on = true
        recordKOReaderOverride(self)
        return false
    end

    PowerDBridge.hooked = true
    PowerDBridge.syncFromHardware(false)
    logger.info(string.format(
        "[BooxFrontlightSync] PowerD hooks installed (intensity=%s%%, warmth=%s%%, on=%s, volatile=%s)",
        tostring(powerd.fl_intensity), tostring(powerd.fl_warmth),
        tostring(powerd.is_fl_on), tostring(PowerDBridge.volatile)
    ))
    return true
end

function PowerDBridge.removeHooks()
    if not PowerDBridge.hooked then
        return
    end
    PowerDBridge.restoreSystemHardware("disable")

    local powerd = PowerDBridge._powerd
    local device = PowerDBridge._device
    local orig = PowerDBridge._orig

    if powerd then
        powerd.fl_min = orig.fl_min
        powerd.fl_max = orig.fl_max
        powerd.fl_warmth_min = orig.fl_warmth_min
        powerd.fl_warmth_max = orig.fl_warmth_max
        powerd.warmth_scale = orig.warmth_scale
        powerd.frontlightIntensityHW = orig.frontlightIntensityHW
        powerd.setIntensityHW = orig.setIntensityHW
        powerd.frontlightWarmthHW = orig.frontlightWarmthHW
        powerd.setWarmthHW = orig.setWarmthHW
        powerd.isFrontlightOnHW = orig.isFrontlightOnHW
        powerd.turnOffFrontlightHW = orig.turnOffFrontlightHW
        powerd.turnOnFrontlightHW = orig.turnOnFrontlightHW
    end

    if device then
        device.hasFrontlight = orig.dev_hasFrontlight
        device.hasNaturalLight = orig.dev_hasNaturalLight
        device.showLightDialog = orig.dev_showLightDialog
    end

    PowerDBridge.hooked = false
    PowerDBridge._orig = {}
    PowerDBridge._device = nil
    PowerDBridge._powerd = nil
    PowerDBridge._jni = nil
    PowerDBridge._saved_hw = nil
    PowerDBridge._ko_override = nil
    PowerDBridge._dirty = false
    PowerDBridge._restored = false
    logger.info("[BooxFrontlightSync] PowerD hooks removed")
end

return PowerDBridge
