-- lib/boox_light_jni.lua
-- JNI bridge to Onyx Boox android.onyx.hardware.DeviceController for frontlight brightness & warmth.

local logger = require("logger")

local BooxLightJNI = {}

local JNI_OK = 0
local JNI_VERSION_1_6 = 0x00010006

-- Constants from android.onyx.config.LightConfig
BooxLightJNI.LIGHT_TYPE = {
    NONE = 0,
    FL = 1,
    CTM_WARM = 2,
    CTM_COLD = 3,
    CTM_ALL = 4,
    CTM = 5,
    CTM_TEMPERATURE = 6,
    CTM_BRIGHTNESS = 7,
}

BooxLightJNI.FLAGS = {
    NONE = 0,
    SHOW_DIALOG_UI = 1,
}

-- When false (default), passes FLAGS.NONE (0) to suppress Boox's side overlay bar.
BooxLightJNI.show_overlay = false

-- Probe state (populated by probe())
BooxLightJNI.state = {
    probed = false,
    available = false,
    mode = "none", -- "ctm" | "dual_wc" | "single_fl" | "none"
    reason = "not probed",
    brightness_type = nil,
    warmth_type = nil,
    brightness_max = 0,
    warmth_max = 0,
    has_set_2arg = false,
    has_set_3arg = false,
    has_is_light_on = false,
    has_open_close = false,
}

-- Cache for dual warm/cold mode so brightness/warmth sliders remain independent
BooxLightJNI._dual_cache = {
    brightness = nil, -- 0..brightness_max
    warmth = nil,     -- 0..100
}

function BooxLightJNI.reset()
    BooxLightJNI.state = {
        probed = false,
        available = false,
        mode = "none",
        reason = "not probed",
        brightness_type = nil,
        warmth_type = nil,
        brightness_max = 0,
        warmth_max = 0,
        has_set_2arg = false,
        has_set_3arg = false,
        has_is_light_on = false,
        has_open_close = false,
    }
    BooxLightJNI._dual_cache = {
        brightness = nil,
        warmth = nil,
    }
end

local function clamp(val, lo, hi)
    if val < lo then return lo end
    if val > hi then return hi end
    return val
end

local function round(val)
    return math.floor(val + 0.5)
end

local function getAndroidModule()
    if package.loaded["android"] then
        return package.loaded["android"]
    end
    local ok, mod = pcall(require, "android")
    if ok and mod then
        return mod
    end
    return nil
end

local function clearJNIException(env)
    if env ~= nil and env[0] ~= nil and env[0].ExceptionCheck then
        if env[0].ExceptionCheck(env) ~= 0 then
            env[0].ExceptionClear(env)
            return true
        end
    end
    return false
end

local function runWithEnv(env, ffi_mod, fn)
    local ok, res = pcall(fn, env, ffi_mod)
    clearJNIException(env)
    if not ok and logger and logger.warn then
        logger.warn("[BooxFrontlightSync] JNI error: " .. tostring(res))
    end
    return ok, res
end

-- Re-entrant-safe JNI helper matching BooxRefreshManager's pattern.
function BooxLightJNI.withJNIEnv(p_android, fn)
    local android_mod = p_android or getAndroidModule()
    if not (android_mod and android_mod.app and android_mod.app.activity and android_mod.app.activity.vm) then
        return false, "android VM unavailable"
    end

    local ok_ffi, ffi_mod = pcall(require, "ffi")
    if not ok_ffi or not ffi_mod then
        return false, "ffi unavailable"
    end

    local jvm = android_mod.app.activity.vm
    if jvm == nil or jvm[0] == nil then
        return false, "null jvm"
    end

    if android_mod.jni then
        if type(android_mod.jni.context) == "function" then
            local ok_ctx, ok_fn, res_fn = pcall(android_mod.jni.context, android_mod.jni, jvm, function(jni)
                local env = jni and jni.env
                if env == nil or env[0] == nil then
                    return false, "null jni.env"
                end
                return runWithEnv(env, ffi_mod, fn)
            end)
            if ok_ctx then
                return ok_fn, res_fn
            end
        elseif android_mod.jni.env ~= nil and android_mod.jni.env[0] ~= nil then
            return runWithEnv(android_mod.jni.env, ffi_mod, fn)
        end
    end

    local env_ptr
    if type(jvm) == "table" then
        env_ptr = { [0] = nil }
    else
        local ok_alloc, ptr = pcall(ffi_mod.new, "JNIEnv*[1]")
        if not ok_alloc or not ptr then
            return false, "JNIEnv* alloc failed"
        end
        env_ptr = ptr
    end

    local void_ptr = (type(jvm) == "table") and env_ptr or ffi_mod.cast("void**", env_ptr)
    local get_res = jvm[0].GetEnv(jvm, void_ptr, JNI_VERSION_1_6)
    local attached_here = false
    if get_res ~= JNI_OK then
        if jvm[0].AttachCurrentThread(jvm, env_ptr, nil) ~= JNI_OK then
            return false, "AttachCurrentThread failed"
        end
        attached_here = true
    end

    local env = env_ptr[0]
    if env == nil or env[0] == nil then
        if attached_here then
            jvm[0].DetachCurrentThread(jvm)
        end
        return false, "null env"
    end

    local ok, res = runWithEnv(env, ffi_mod, fn)
    if attached_here then
        jvm[0].DetachCurrentThread(jvm)
    end
    return ok, res
end

local function jint(ffi_mod, val)
    if ffi_mod and type(ffi_mod.cast) == "function" then
        local ok, casted = pcall(ffi_mod.cast, "jint", val)
        if ok then
            return casted
        end
    end
    return val
end

local function callStaticIntMethod(env, cls, name, sig, ...)
    local mid = env[0].GetStaticMethodID(env, cls, name, sig)
    if mid == nil then
        clearJNIException(env)
        return nil, false
    end
    local res = env[0].CallStaticIntMethod(env, cls, mid, ...)
    if clearJNIException(env) then
        return nil, false
    end
    return tonumber(res), true
end

local function callStaticBooleanMethod(env, cls, name, sig, ...)
    local mid = env[0].GetStaticMethodID(env, cls, name, sig)
    if mid == nil then
        clearJNIException(env)
        return nil, false
    end
    local res = env[0].CallStaticBooleanMethod(env, cls, mid, ...)
    if clearJNIException(env) then
        return nil, false
    end
    if type(res) == "boolean" then
        return res, true
    end
    return (tonumber(res) or 0) ~= 0, true
end

local function callStaticVoidMethod(env, cls, name, sig, ...)
    local mid = env[0].GetStaticMethodID(env, cls, name, sig)
    if mid == nil then
        clearJNIException(env)
        return false
    end
    env[0].CallStaticVoidMethod(env, cls, mid, ...)
    if clearJNIException(env) then
        return false
    end
    return true
end

local function withDeviceController(p_android, fn)
    return BooxLightJNI.withJNIEnv(p_android, function(env, ffi_mod)
        local cls = env[0].FindClass(env, "android/onyx/hardware/DeviceController")
        if cls == nil then
            clearJNIException(env)
            return { ok = false, reason = "DeviceController class not found" }
        end
        local ok, res = pcall(fn, env, ffi_mod, cls)
        clearJNIException(env)
        if env[0].DeleteLocalRef then
            pcall(env[0].DeleteLocalRef, env, cls)
        end
        if not ok then
            return { ok = false, reason = tostring(res) }
        end
        return res
    end)
end

-- Probes android.onyx.hardware.DeviceController capabilities and selects the active light mode.
function BooxLightJNI.probe(p_android)
    BooxLightJNI.reset()
    local st = BooxLightJNI.state
    st.probed = true

    local ok, res = withDeviceController(p_android, function(env, ffi_mod, cls)
        local mid_get = env[0].GetStaticMethodID(env, cls, "getLightValue", "(I)I")
        clearJNIException(env)
        local mid_max = env[0].GetStaticMethodID(env, cls, "getMaxLightValue", "(I)I")
        clearJNIException(env)
        local mid_set2 = env[0].GetStaticMethodID(env, cls, "setLightValue", "(II)V")
        clearJNIException(env)
        local mid_set3 = env[0].GetStaticMethodID(env, cls, "setLightValue", "(III)V")
        clearJNIException(env)
        local mid_on = env[0].GetStaticMethodID(env, cls, "isLightOn", "(I)Z")
        clearJNIException(env)
        local mid_open = env[0].GetStaticMethodID(env, cls, "openFrontLight", "(I)Z")
        clearJNIException(env)
        local mid_close = env[0].GetStaticMethodID(env, cls, "closeFrontLight", "(I)Z")
        clearJNIException(env)

        if mid_get == nil or mid_max == nil or (mid_set2 == nil and mid_set3 == nil) then
            return {
                ok = false,
                reason = "DeviceController light methods inaccessible (check hidden_api_policy)",
            }
        end

        local lt = BooxLightJNI.LIGHT_TYPE
        local max_ctm_br = select(1, callStaticIntMethod(env, cls, "getMaxLightValue", "(I)I", jint(ffi_mod, lt.CTM_BRIGHTNESS))) or 0
        local max_ctm_ct = select(1, callStaticIntMethod(env, cls, "getMaxLightValue", "(I)I", jint(ffi_mod, lt.CTM_TEMPERATURE))) or 0
        local max_cold = select(1, callStaticIntMethod(env, cls, "getMaxLightValue", "(I)I", jint(ffi_mod, lt.CTM_COLD))) or 0
        local max_warm = select(1, callStaticIntMethod(env, cls, "getMaxLightValue", "(I)I", jint(ffi_mod, lt.CTM_WARM))) or 0
        local max_fl = select(1, callStaticIntMethod(env, cls, "getMaxLightValue", "(I)I", jint(ffi_mod, lt.FL))) or 0

        local mode, b_type, w_type, b_max, w_max

        if max_ctm_br > 0 and max_ctm_ct > 0 then
            mode = "ctm"
            b_type = lt.CTM_BRIGHTNESS
            w_type = lt.CTM_TEMPERATURE
            b_max = max_ctm_br
            w_max = max_ctm_ct
        elseif max_cold > 0 and max_warm > 0 then
            mode = "dual_wc"
            b_type = lt.CTM_COLD
            w_type = lt.CTM_WARM
            b_max = math.max(max_cold, max_warm)
            w_max = 100
        elseif max_fl > 0 then
            mode = "single_fl"
            b_type = lt.FL
            w_type = nil
            b_max = max_fl
            w_max = 0
        else
            return {
                ok = false,
                reason = string.format(
                    "No active light channels reported (ctm_br=%d, ctm_ct=%d, cold=%d, warm=%d, fl=%d)",
                    max_ctm_br, max_ctm_ct, max_cold, max_warm, max_fl
                ),
            }
        end

        return {
            ok = true,
            mode = mode,
            brightness_type = b_type,
            warmth_type = w_type,
            brightness_max = b_max,
            warmth_max = w_max,
            has_set_2arg = (mid_set2 ~= nil),
            has_set_3arg = (mid_set3 ~= nil),
            has_is_light_on = (mid_on ~= nil),
            has_open_close = (mid_open ~= nil and mid_close ~= nil),
        }
    end)

    if not ok then
        st.reason = tostring(res or "JNI invocation failed")
        return st
    end
    if type(res) ~= "table" or not res.ok then
        st.reason = (type(res) == "table" and res.reason) or "probe failed"
        return st
    end

    st.available = true
    st.mode = res.mode
    st.reason = "ok"
    st.brightness_type = res.brightness_type
    st.warmth_type = res.warmth_type
    st.brightness_max = res.brightness_max
    st.warmth_max = res.warmth_max
    st.has_set_2arg = res.has_set_2arg
    st.has_set_3arg = res.has_set_3arg
    st.has_is_light_on = res.has_is_light_on
    st.has_open_close = res.has_open_close

    logger.info(string.format(
        "[BooxFrontlightSync] Probed DeviceController: mode=%s, br_type=%s(max=%d), warmth_type=%s(max=%d), open_close=%s",
        st.mode, tostring(st.brightness_type), st.brightness_max,
        tostring(st.warmth_type), st.warmth_max, tostring(st.has_open_close)
    ))
    return st
end

local function writeLightChannel(env, ffi_mod, cls, light_type, value, ensure_open)
    local st = BooxLightJNI.state
    if ensure_open and value > 0 and st.has_open_close then
        local is_on = true
        if st.has_is_light_on then
            local on_val, on_ok = callStaticBooleanMethod(env, cls, "isLightOn", "(I)Z", jint(ffi_mod, light_type))
            if on_ok then
                is_on = on_val
            end
        end
        if not is_on then
            callStaticBooleanMethod(env, cls, "openFrontLight", "(I)Z", jint(ffi_mod, light_type))
        end
    end

    local wrote = false
    if st.has_set_3arg then
        local flags = BooxLightJNI.show_overlay
            and BooxLightJNI.FLAGS.SHOW_DIALOG_UI
            or BooxLightJNI.FLAGS.NONE
        wrote = callStaticVoidMethod(
            env, cls, "setLightValue", "(III)V",
            jint(ffi_mod, light_type), jint(ffi_mod, value), jint(ffi_mod, flags)
        )
    elseif st.has_set_2arg then
        wrote = callStaticVoidMethod(
            env, cls, "setLightValue", "(II)V",
            jint(ffi_mod, light_type), jint(ffi_mod, value)
        )
    end
    return wrote
end

local function readLightChannel(env, ffi_mod, cls, light_type)
    local st = BooxLightJNI.state
    local val, val_ok = callStaticIntMethod(env, cls, "getLightValue", "(I)I", jint(ffi_mod, light_type))
    if not val_ok then
        return nil, false
    end
    local is_on = (val > 0)
    if st.has_is_light_on then
        local on_val, on_ok = callStaticBooleanMethod(env, cls, "isLightOn", "(I)Z", jint(ffi_mod, light_type))
        if on_ok then
            is_on = on_val
        end
    end
    return val, is_on
end

function BooxLightJNI.hasWarmth()
    local st = BooxLightJNI.state
    return st.available and (st.mode == "ctm" or st.mode == "dual_wc")
end

-- Returns { value = native_int, max = native_max, is_on = bool } or nil on failure
function BooxLightJNI.getBrightness(p_android)
    local st = BooxLightJNI.state
    if not st.available then return nil end

    local ok, res = withDeviceController(p_android, function(env, ffi_mod, cls)
        if st.mode == "dual_wc" then
            local cold, cold_on = readLightChannel(env, ffi_mod, cls, st.brightness_type)
            local warm, warm_on = readLightChannel(env, ffi_mod, cls, st.warmth_type)
            if cold == nil or warm == nil then
                return { ok = false }
            end
            local eff_cold = cold_on and cold or 0
            local eff_warm = warm_on and warm or 0
            local combined = clamp(eff_cold + eff_warm, 0, st.brightness_max)
            local is_on = (cold_on or warm_on) and (combined > 0)
            BooxLightJNI._dual_cache.brightness = combined
            if combined > 0 then
                BooxLightJNI._dual_cache.warmth = clamp(round(eff_warm * 100 / (eff_cold + eff_warm)), 0, 100)
            end
            return { ok = true, value = combined, max = st.brightness_max, is_on = is_on }
        end

        local val, is_on = readLightChannel(env, ffi_mod, cls, st.brightness_type)
        if val == nil then
            return { ok = false }
        end
        local eff = is_on and clamp(val, 0, st.brightness_max) or 0
        return { ok = true, value = eff, raw = val, max = st.brightness_max, is_on = is_on }
    end)

    if ok and type(res) == "table" and res.ok then
        return res
    end
    return nil
end

-- Sets brightness in native hardware scale [0..brightness_max].
function BooxLightJNI.setBrightness(native_val, p_android)
    local st = BooxLightJNI.state
    if not st.available then return false end
    local target = clamp(round(tonumber(native_val) or 0), 0, st.brightness_max)

    local ok, res = withDeviceController(p_android, function(env, ffi_mod, cls)
        if st.mode == "dual_wc" then
            BooxLightJNI._dual_cache.brightness = target
            local w_pct = BooxLightJNI._dual_cache.warmth
            if w_pct == nil then
                local cold = select(1, readLightChannel(env, ffi_mod, cls, st.brightness_type)) or 0
                local warm = select(1, readLightChannel(env, ffi_mod, cls, st.warmth_type)) or 0
                w_pct = (cold + warm > 0) and round(warm * 100 / (cold + warm)) or 0
                BooxLightJNI._dual_cache.warmth = w_pct
            end
            local warm_v = round(target * w_pct / 100)
            local cold_v = target - warm_v
            local w1 = writeLightChannel(env, ffi_mod, cls, st.brightness_type, cold_v, cold_v > 0)
            local w2 = writeLightChannel(env, ffi_mod, cls, st.warmth_type, warm_v, warm_v > 0)
            return { ok = w1 and w2 }
        end

        if target <= 0 then
            local wrote = writeLightChannel(env, ffi_mod, cls, st.brightness_type, 0, false)
            if st.has_open_close then
                callStaticBooleanMethod(env, cls, "closeFrontLight", "(I)Z", jint(ffi_mod, st.brightness_type))
            end
            return { ok = wrote }
        end

        local wrote = writeLightChannel(env, ffi_mod, cls, st.brightness_type, target, true)
        return { ok = wrote }
    end)

    return ok and type(res) == "table" and res.ok == true
end

-- Returns { value = native_int, max = native_max, is_on = bool } or nil on failure
function BooxLightJNI.getWarmth(p_android)
    local st = BooxLightJNI.state
    if not BooxLightJNI.hasWarmth() then return nil end

    local ok, res = withDeviceController(p_android, function(env, ffi_mod, cls)
        if st.mode == "dual_wc" then
            local cold, cold_on = readLightChannel(env, ffi_mod, cls, st.brightness_type)
            local warm, warm_on = readLightChannel(env, ffi_mod, cls, st.warmth_type)
            if cold == nil or warm == nil then
                return { ok = false }
            end
            local eff_cold = cold_on and cold or 0
            local eff_warm = warm_on and warm or 0
            local total = eff_cold + eff_warm
            local pct
            if total > 0 then
                pct = clamp(round(eff_warm * 100 / total), 0, 100)
                BooxLightJNI._dual_cache.warmth = pct
            else
                pct = BooxLightJNI._dual_cache.warmth or 0
            end
            return { ok = true, value = pct, max = 100, is_on = warm_on }
        end

        local val, is_on = readLightChannel(env, ffi_mod, cls, st.warmth_type)
        if val == nil then
            return { ok = false }
        end
        local eff = is_on and clamp(val, 0, st.warmth_max) or 0
        return { ok = true, value = eff, raw = val, max = st.warmth_max, is_on = is_on }
    end)

    if ok and type(res) == "table" and res.ok then
        return res
    end
    return nil
end

-- Sets warmth in native hardware scale [0..warmth_max].
function BooxLightJNI.setWarmth(native_val, p_android)
    local st = BooxLightJNI.state
    if not BooxLightJNI.hasWarmth() then return false end
    local target = clamp(round(tonumber(native_val) or 0), 0, st.warmth_max)

    local ok, res = withDeviceController(p_android, function(env, ffi_mod, cls)
        if st.mode == "dual_wc" then
            BooxLightJNI._dual_cache.warmth = target
            local total = BooxLightJNI._dual_cache.brightness
            if total == nil then
                local cold = select(1, readLightChannel(env, ffi_mod, cls, st.brightness_type)) or 0
                local warm = select(1, readLightChannel(env, ffi_mod, cls, st.warmth_type)) or 0
                total = clamp(cold + warm, 0, st.brightness_max)
                BooxLightJNI._dual_cache.brightness = total
            end
            local warm_v = round(total * target / 100)
            local cold_v = total - warm_v
            local w1 = writeLightChannel(env, ffi_mod, cls, st.brightness_type, cold_v, cold_v > 0)
            local w2 = writeLightChannel(env, ffi_mod, cls, st.warmth_type, warm_v, warm_v > 0)
            return { ok = w1 and w2 }
        end

        -- In CTM mode, warmth=0 means coolest color temp (not frontlight off).
        local wrote = writeLightChannel(env, ffi_mod, cls, st.warmth_type, target, target > 0)
        return { ok = wrote }
    end)

    return ok and type(res) == "table" and res.ok == true
end

function BooxLightJNI.isBrightnessOn(p_android)
    local br = BooxLightJNI.getBrightness(p_android)
    if br == nil then return nil end
    return br.is_on and (br.value > 0)
end

function BooxLightJNI.turnOff(p_android)
    local st = BooxLightJNI.state
    if not st.available then return false end

    local ok, res = withDeviceController(p_android, function(env, ffi_mod, cls)
        if st.mode == "dual_wc" then
            local w1 = writeLightChannel(env, ffi_mod, cls, st.brightness_type, 0, false)
            local w2 = writeLightChannel(env, ffi_mod, cls, st.warmth_type, 0, false)
            if st.has_open_close then
                callStaticBooleanMethod(env, cls, "closeFrontLight", "(I)Z", jint(ffi_mod, st.brightness_type))
                callStaticBooleanMethod(env, cls, "closeFrontLight", "(I)Z", jint(ffi_mod, st.warmth_type))
            end
            return { ok = w1 and w2 }
        end

        if st.has_open_close then
            callStaticBooleanMethod(env, cls, "closeFrontLight", "(I)Z", jint(ffi_mod, st.brightness_type))
        end
        local wrote = writeLightChannel(env, ffi_mod, cls, st.brightness_type, 0, false)
        return { ok = wrote }
    end)

    return ok and type(res) == "table" and res.ok == true
end

function BooxLightJNI.turnOn(native_brightness, native_warmth, p_android)
    local st = BooxLightJNI.state
    if not st.available then return false end

    local ok_br = BooxLightJNI.setBrightness(native_brightness, p_android)
    if native_warmth ~= nil and BooxLightJNI.hasWarmth() and st.mode == "ctm" then
        BooxLightJNI.setWarmth(native_warmth, p_android)
    end
    return ok_br
end

return BooxLightJNI
