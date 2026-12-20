local MOD_ROOT = "ue4ss\\Mods\\WukongDSX"
local QUEUE_DIR = MOD_ROOT .. "\\queue"
local BRIDGE_EXE = MOD_ROOT .. "\\WukongDSX.Bridge.exe"
local UEHelpers = require("UEHelpers")

local sequence = 0
local lastSentAt = {}
local cooldownSeconds = 0.12
local loggedMontages = {}
local loggedMontageCount = 0
local maxMontageLogs = 250
local cloudStepUntil = 0
local cloudStepFollowupWindowSeconds = 15
local heavyChargeStage = -1
local montagePollIntervalMs = 50
local montagePollCount = 0
local heavyChargeLoopStartPoll
local heavyChargeLoopStartStage
local heavyChargeStageIntervalSeconds = 0.9
local lastPolledMontageName
local lastHookMontageAt = {}
local cachedPlayerController
local montagePollingErrorLogged = false
local healingPollingErrorLogged = false
local cachedAttributeLibrary
local lastPlayerName
local lastPlayerHealth
local healingPollSuppressUntil = 0
local impactWords = {
    "ground", "quake", "tremor", "earthquake", "stomp",
    "impact", "slam", "explosion", "shockwave", "crash",
}

local function log(message)
    print("[WukongDSX] " .. message)
end

local function startBridge()
    local bridgeFile, openError = io.open(BRIDGE_EXE, "rb")
    if not bridgeFile then
        log("bridge executable not found; build the mod package before launching the game: "
            .. tostring(openError))
        return
    end
    bridgeFile:close()

    if type(os) ~= "table" or type(os.execute) ~= "function" then
        log("automatic bridge startup is unavailable in this Lua runtime")
        return
    end

    local command = 'start "" /B /D "' .. MOD_ROOT
        .. '" "WukongDSX.Bridge.exe" "queue" --game-child --log-file "bridge.log"'
    local callSucceeded, result, reason, code = pcall(os.execute, command)
    local commandSucceeded = callSucceeded and (result == true or result == 0)
    if reason == "exit" and code ~= 0 then
        commandSucceeded = false
    end

    if not commandSucceeded then
        log("bridge auto-start failed: " .. tostring(result or reason or code))
        return
    end
    log("bridge auto-start requested; see " .. MOD_ROOT .. "\\bridge.log")
end

startBridge()

local hooksAttempted = 0
local hooksRegistered = 0

local function registerHook(path, callback)
    hooksAttempted = hooksAttempted + 1
    local ok, err = pcall(RegisterHook, path, callback)
    if ok then
        hooksRegistered = hooksRegistered + 1
    else
        log("hook unavailable: " .. path .. " (" .. tostring(err) .. ")")
    end
end

local function fullName(object)
    if object == nil then
        return nil
    end

    local resolved = object
    if type(object.get) == "function" then
        resolved = object:get()
    end
    if resolved == nil then
        return nil
    end

    local ok, name = pcall(function()
        return resolved:GetFullName()
    end)
    if ok then
        return name
    end
    return nil
end

local function emit(action)
    local now = os.clock()
    if lastSentAt[action] and now - lastSentAt[action] < cooldownSeconds then
        return
    end
    lastSentAt[action] = now
    if action == "healing" then
        healingPollSuppressUntil = now + 2.5
    end

    sequence = sequence + 1
    local stem = tostring(os.time()) .. "_" .. tostring(sequence)
    local temporaryPath = QUEUE_DIR .. "\\" .. stem .. ".tmp"
    local eventPath = QUEUE_DIR .. "\\" .. stem .. ".evt"
    local file, openError = io.open(temporaryPath, "wb")
    if not file then
        log("could not write event queue file: " .. tostring(openError))
        return
    end

    file:write(action)
    file:close()
    local renamed, renameError = os.rename(temporaryPath, eventPath)
    if not renamed then
        log("could not publish event: " .. tostring(renameError))
        return
    end
    log("queued " .. action)
end

local function classifyMontage(name)
    if not name then
        return nil
    end

    name = name:lower()
    local assetName = name:match("[^/%.]+$") or name
    if assetName == "am_wukong_caiji_slow_01"
        or assetName == "am_wukong_caiji_slow_02"
        or assetName == "am_wukong_caiji_slow_02_jiu" then
        return "herb_pickup"
    end
    if name:find("open_chest", 1, true)
        or (name:find("/treasurebox/", 1, true)
            and assetName:find("_open", 1, true)) then
        return "chest_pickup"
    end
    local pickupDetected = name:find("pickup", 1, true) or name:find("pick_up", 1, true)
        or name:find("collect", 1, true) or name:find("obtain", 1, true)
        or name:find("itemget", 1, true) or name:find("gather", 1, true)
        or name:find("loot", 1, true)
    if pickupDetected or (name:find("chest", 1, true)
        and (name:find("open", 1, true) or name:find("unlock", 1, true))) then
        if name:find("chest", 1, true) then
            return "chest_pickup"
        end
        if name:find("herb", 1, true) or name:find("plant", 1, true) then
            return "herb_pickup"
        end
        if name:find("gourd", 1, true) then
            return "gourd_pickup"
        end
        if name:find("soul", 1, true) or name:find("spirit", 1, true) then
            return "soul_pickup"
        end
        return "item_pickup"
    end
    local immobilized = name:find("immobil", 1, true)
        or name:find("frozen", 1, true)
        or name:find("freeze", 1, true)
    if immobilized and (name:find("break", 1, true)
        or name:find("shatter", 1, true) or name:find("crack", 1, true)) then
        return "immobilize_break"
    end
    if name:find("heal", 1, true) or name:find("heyao", 1, true)
        or name:find("recover", 1, true)
        or name:find("gourd", 1, true) or name:find("drink", 1, true)
        or name:find("meditation", 1, true) then
        return "healing"
    end
    if name:find("dodge", 1, true) or name:find("evade", 1, true) or name:find("roll", 1, true) then
        return "dodge"
    end
    if name:find("hurt", 1, true) or name:find("hitreact", 1, true)
        or name:find("damage", 1, true) or name:find("behit", 1, true)
        or name:find("knockback", 1, true) then
        return "damage"
    end
    if name:find("spell", 1, true) or name:find("immobil", 1, true)
        or name:find("cloudstep", 1, true) or name:find("cloud_step", 1, true)
        or name:find("plucks", 1, true)
        or name:find("transform", 1, true) then
        return "spell"
    end
    local lightAttackIndex = assetName:match("comboa_q([1-5])")
    if lightAttackIndex then
        return "light_attack_" .. lightAttackIndex
    end
    if assetName:find("comboa_z_", 1, true) then
        return "staff_spin"
    end
    local xuliStartStage = assetName:match("xuli_start_(%d+)")
    if xuliStartStage then
        local stage = tonumber(xuliStartStage)
        return "heavy_charge_" .. tostring(math.min(stage, 3))
    end
    if assetName:find("xuli_loop", 1, true)
        or assetName:find("comboc_q_loop", 1, true) then
        return "heavy_charge_loop"
    end
    if assetName:find("comboc_q_start", 1, true) then
        return "heavy_charge_0"
    end
    if assetName:find("xuli_attack_", 1, true)
        or assetName:find("comboc_q_end", 1, true) then
        return "heavy_attack"
    end
    local hasChargeName = assetName:find("charge", 1, true)
        or assetName:find("charging", 1, true)
    if hasChargeName then
        return "heavy_charge_1"
    end
    if assetName:find("heavy", 1, true) or assetName:find("_z_", 1, true)
        or assetName:find("attack_4", 1, true) or assetName:find("comboc", 1, true)
        or assetName:find("specialend", 1, true) or assetName:find("smash", 1, true)
        or assetName:find("slam", 1, true) then
        return "heavy_attack"
    end
    if assetName:find("attack", 1, true) or assetName:find("combo", 1, true)
        or assetName:find("punch", 1, true) or assetName:find("strike", 1, true)
        or assetName:find("swing", 1, true) or assetName:find("slash", 1, true)
        or assetName:find("kick", 1, true) then
        return "light_attack"
    end

    return nil
end

local function onMontagePlayed(montage, source)
    local name = fullName(montage)
    if not name then
        return
    end

    if source == "play hook" then
        lastHookMontageAt[name] = os.clock()
    end

    local action = classifyMontage(name)
    local lowerName = name:lower()
    local assetName = lowerName:match("[^/%.]+$") or lowerName
    local diagnosticAction = action
    if action == "heavy_charge_loop" then
        if heavyChargeStage < 1 then
            action = "heavy_charge_1"
            diagnosticAction = action
        else
            action = nil
            diagnosticAction = "heavy_charge_loop"
        end
        if not heavyChargeLoopStartPoll then
            heavyChargeLoopStartPoll = montagePollCount
            heavyChargeLoopStartStage = math.max(1, heavyChargeStage)
        end
    elseif action and action:match("^heavy_charge_(%d+)$") then
        local stage = tonumber(action:match("(%d+)$"))
        if stage == 0 then
            heavyChargeStage = 0
            heavyChargeLoopStartPoll = nil
            heavyChargeLoopStartStage = nil
        elseif stage > heavyChargeStage then
            heavyChargeStage = stage
            heavyChargeLoopStartPoll = nil
            heavyChargeLoopStartStage = nil
        else
            diagnosticAction = action
            action = nil
        end
    elseif action ~= nil then
        heavyChargeStage = -1
        heavyChargeLoopStartPoll = nil
        heavyChargeLoopStartStage = nil
    end

    if lowerName:find("cloudstep", 1, true) or lowerName:find("cloud_step", 1, true) then
        cloudStepUntil = os.clock() + cloudStepFollowupWindowSeconds
    elseif (action == "light_attack" or action == "heavy_attack"
        or (action and action:match("^light_attack_%d$"))) then
        if os.clock() <= cloudStepUntil then
            action = "cloudstep_strike"
            diagnosticAction = action
            cloudStepUntil = 0
        end
    end

    if not loggedMontages[name] then
        loggedMontages[name] = true
        if loggedMontageCount < maxMontageLogs then
            loggedMontageCount = loggedMontageCount + 1
            log("montage observed (" .. (diagnosticAction or "unmatched") .. ", " .. source .. "): " .. name)
        elseif loggedMontageCount == maxMontageLogs then
            loggedMontageCount = loggedMontageCount + 1
            log("montage diagnostics capped at " .. maxMontageLogs .. " unique names")
        end
    end
    if action then
        emit(action)
    end
end

local function advanceHeavyCharge(montageName)
    if not heavyChargeLoopStartPoll or heavyChargeStage >= 3 then
        return
    end

    local assetName = montageName:lower():match("[^/%.]+$") or montageName:lower()
    if not assetName:find("xuli_loop", 1, true)
        and not assetName:find("comboc_q_loop", 1, true) then
        return
    end

    local pollsPerStage = math.max(1, math.ceil(
        heavyChargeStageIntervalSeconds * 1000 / montagePollIntervalMs))
    local elapsedPolls = montagePollCount - heavyChargeLoopStartPoll
    local targetStage = math.min(3, heavyChargeLoopStartStage
        + math.floor(elapsedPolls / pollsPerStage))
    if targetStage > heavyChargeStage then
        for stage = heavyChargeStage + 1, targetStage do
            emit("heavy_charge_" .. tostring(stage))
        end
        heavyChargeStage = targetStage
    end
end

registerHook("/Script/Engine.Character:Jump", function(self)
    local name = fullName(self)
    if name and name:find("Unit_Player_Wukong", 1, true) then
        emit("jump")
    end
end)

registerHook("/Script/Engine.AnimInstance:Montage_Play",
    function(self, Montage, InPlayRate, InPlayMode, InTimeToStartMontageAt, bStopAllMontages)
        onMontagePlayed(Montage, "play hook")
    end)

registerHook("/Script/Engine.AnimInstance:PlaySlotAnimationAsDynamicMontage",
    function(self, Animation)
        onMontagePlayed(Animation, "play hook")
    end)

registerHook("/Script/Engine.SkeletalMeshComponent:PlayAnimation",
    function(self, Animation)
        onMontagePlayed(Animation, "play hook")
    end)

local function isValidObject(object)
    if object == nil then
        return false
    end
    local ok, valid = pcall(function()
        return object:IsValid()
    end)
    return ok and valid
end

local function getPlayerPawn()
    if not isValidObject(cachedPlayerController) then
        cachedPlayerController = UEHelpers.GetPlayerController()
    end
    if not isValidObject(cachedPlayerController) then
        return nil
    end

    local player = cachedPlayerController.Pawn
    if isValidObject(player) then
        return player
    end
    return nil
end

local function pollPlayerMontage()
    local player = getPlayerPawn()
    if not player or not isValidObject(player.Mesh) then
        lastPolledMontageName = nil
        return
    end

    local animInstance = player.Mesh:GetAnimInstance()
    if not isValidObject(animInstance) then
        lastPolledMontageName = nil
        return
    end

    local montage = animInstance:GetCurrentActiveMontage()
    local name = fullName(montage)
    if not name then
        lastPolledMontageName = nil
        heavyChargeStage = -1
        heavyChargeLoopStartPoll = nil
        heavyChargeLoopStartStage = nil
        return
    end
    if name ~= lastPolledMontageName then
        lastPolledMontageName = name
        local lastHookTime = lastHookMontageAt[name]
        if not (lastHookTime and os.clock() - lastHookTime < cooldownSeconds) then
            onMontagePlayed(montage, "active montage poll")
        end
    end
    advanceHeavyCharge(name)
end

local function pollPlayerHealing()
    local player = getPlayerPawn()
    if not player then
        lastPlayerName = nil
        lastPlayerHealth = nil
        return
    end

    if not isValidObject(cachedAttributeLibrary) then
        local ok, library = pcall(StaticFindObject,
            "/Script/b1-Managed.Default__BGUFunctionLibraryCS")
        if not ok then
            if not healingPollingErrorLogged then
                healingPollingErrorLogged = true
                log("healing stat lookup failed: " .. tostring(library))
            end
            return
        end
        cachedAttributeLibrary = library
    end
    if not isValidObject(cachedAttributeLibrary) then
        if not healingPollingErrorLogged then
            healingPollingErrorLogged = true
            log("healing stat monitor unavailable: BGUFunctionLibraryCS not found")
        end
        return
    end

    local ok, health = pcall(function()
        return tonumber(cachedAttributeLibrary:GetAttrValue(player, 151))
    end)
    if not ok or health == nil then
        if not healingPollingErrorLogged then
            healingPollingErrorLogged = true
            log("healing stat read failed: " .. tostring(health))
        end
        return
    end

    local playerName = fullName(player) or tostring(player)
    if playerName ~= lastPlayerName then
        lastPlayerName = playerName
        lastPlayerHealth = health
        return
    end

    local previousHealth = lastPlayerHealth
    lastPlayerHealth = health
    if previousHealth and health > previousHealth + 0.1
        and os.clock() >= healingPollSuppressUntil then
        emit("healing")
    end
end

local healthPollTicks = 0
local function runPollTick()
    montagePollCount = montagePollCount + 1
    local pollOk, pollErr = pcall(pollPlayerMontage)
    if not pollOk and not montagePollingErrorLogged then
        montagePollingErrorLogged = true
        log("active montage polling failed: " .. tostring(pollErr))
    end
    healthPollTicks = healthPollTicks + 1
    if healthPollTicks >= 2 then
        healthPollTicks = 0
        local healthOk, healthErr = pcall(pollPlayerHealing)
        if not healthOk and not healingPollingErrorLogged then
            healingPollingErrorLogged = true
            log("healing stat polling failed: " .. tostring(healthErr))
        end
    end
end

if type(LoopInGameThreadWithDelay) == "function" then
    local pollStarted, pollError = pcall(LoopInGameThreadWithDelay, montagePollIntervalMs, function()
        runPollTick()
        return false
    end)
    if not pollStarted then
        log("active montage polling unavailable: " .. tostring(pollError))
    end
else
    log("active montage polling unavailable: LoopInGameThreadWithDelay not found in this UE4SS build")
end

local function onCameraShakeStarted(self, shakeClass, scale)
    local name = fullName(shakeClass)
    if not name then
        return
    end

    name = name:lower()
    local isImpact = false
    for _, word in ipairs(impactWords) do
        if name:find(word, 1, true) then
            isImpact = true
            break
        end
    end
    if not isImpact then
        return
    end

    local strength = scale
    pcall(function()
        strength = scale:get()
    end)
    if tonumber(strength) and tonumber(strength) >= 0.6 then
        emit("impact")
    end
end

for _, path in ipairs({
    "/Script/Engine.PlayerCameraManager:StartCameraShake",
    "/Script/Engine.PlayerController:ClientStartCameraShake",
}) do
    registerHook(path, onCameraShakeStarted)
end

log(string.format("hook setup complete: %d/%d registered", hooksRegistered, hooksAttempted))
