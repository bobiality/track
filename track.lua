local UNIQUE_NAMESPACE = "TRACKSTAT_AUTOSEND_RUNTIME_V1"

if getgenv()[UNIQUE_NAMESPACE] then
    warn("[TrackStat] Script is already running in this executor instance.")
    return
end
getgenv()[UNIQUE_NAMESPACE] = true

--------------------------------------------------------------------------------
-- CONFIGURATION
--------------------------------------------------------------------------------

local ENV = getgenv and getgenv() or _G

local TrackStatConfig =
    type(ENV.TRACKSTAT_CONFIG) == "table"
    and ENV.TRACKSTAT_CONFIG
    or {}

local GlobalConfig =
    type(_G.Config) == "table"
    and _G.Config
    or {}

local ClientToken =
    TrackStatConfig.ClientToken
    or GlobalConfig.ClientToken
    or ENV.TRACKSTAT_CLIENT_TOKEN

local HasNoteTag =
    rawget(TrackStatConfig, "Note") ~= nil
    or rawget(GlobalConfig, "Note") ~= nil
    or rawget(ENV, "TRACKSTAT_NOTE") ~= nil

local NoteTag

if rawget(TrackStatConfig, "Note") ~= nil then
    NoteTag = TrackStatConfig.Note
elseif rawget(GlobalConfig, "Note") ~= nil then
    NoteTag = GlobalConfig.Note
elseif rawget(ENV, "TRACKSTAT_NOTE") ~= nil then
    NoteTag = ENV.TRACKSTAT_NOTE
end

if type(ClientToken) ~= "string"
    or ClientToken == ""
    or not string.match(ClientToken, "^ts_live_") then

    warn("[TrackStat] Missing or invalid ClientToken")
    ENV[UNIQUE_NAMESPACE] = nil
    return
end

if HasNoteTag then
    NoteTag = tostring(NoteTag or "")
    NoteTag = NoteTag:gsub("[%c]", "")
    NoteTag = NoteTag:match("^%s*(.-)%s*$") or ""
    NoteTag = string.sub(NoteTag, 1, 64)
end

ENV.TRACKSTAT_CONFIG = nil
ENV.TRACKSTAT_CLIENT_TOKEN = nil
ENV.TRACKSTAT_NOTE = nil

if type(_G.Config) == "table" then
    _G.Config.ClientToken = nil
end

local CFG = {
    ApiBaseUrl          = "https://cooltrackstat.uk", -- For VPS/public usage, replace with public HTTPS domain.
    ClientToken         = ClientToken,

    -- Game technical limit: max count per single SendBatch entry
    MaxStackPerEntry    = 9999,

    -- Trade safety limit: max stack amount backend may approve per batch
    -- Client rejects any approvedBatch tuple exceeding this
    MaxApprovedStackAmountPerBatch = 10000,

    -- Max SendBatch entries per batch (game limit)
    MaxEntriesPerBatch  = 18,

    GiftCooldown        = 3.5,

    SnapshotInterval    = 30,
    SnapshotDupDelay    = 0.5,
    IdlePollInterval    = 30,
    StopAckRepeatCount  = 3,

    DebugLogs           = false,
    VerboseInventoryLogs = false,
    VerboseGardenLogs   = false,
    VerboseSnapshotItems= false,
    
    PreSendGraceSeconds = 15,
    
    -- SAFETY: Dry-run mode by default
    -- Set to true to actually execute SendBatch/Trade logic in Roblox
    REAL_SEND_ENABLED   = true
}

--------------------------------------------------------------------------------
-- SERVICES (cached once)
--------------------------------------------------------------------------------
local Players            = game:GetService("Players")
local ReplicatedStorage  = game:GetService("ReplicatedStorage")
local HttpService        = game:GetService("HttpService")
local LocalPlayer        = Players.LocalPlayer
local UserId             = LocalPlayer.UserId
local Username           = LocalPlayer.Name

--------------------------------------------------------------------------------
-- EXECUTOR HTTP
--------------------------------------------------------------------------------
local httpReq = (syn and syn.request)
    or (http and http.request)
    or http_request
    or (fluxus and fluxus.request)
    or request

--------------------------------------------------------------------------------
-- LOGGER
--------------------------------------------------------------------------------
local function log(event, ...)
    if not CFG.DebugLogs then return end
    local parts = {}
    for i = 1, select("#", ...) do
        parts[i] = tostring(select(i, ...))
    end
    print(string.format("[TrackStat] [%s] %s", event, table.concat(parts, " ")))
end

local function logErr(event, ...)
    warn(string.format("[TrackStat] [ERROR] [%s]", event), ...)
end

if not httpReq then
    logErr("startup_failed", "No executor HTTP request function found.")
    getgenv()[UNIQUE_NAMESPACE] = nil
    return
end

--------------------------------------------------------------------------------
-- HTTP CLIENT
--------------------------------------------------------------------------------
local function makeRequest(method, endpoint, payload)
    local url = CFG.ApiBaseUrl .. endpoint
    local body = payload and HttpService:JSONEncode(payload) or nil

    local ok, resp = pcall(httpReq, {
        Url     = url,
        Method  = method,
        Headers = {
            ["Content-Type"]  = "application/json",
            ["Authorization"] = "Bearer " .. CFG.ClientToken,
        },
        Body = body,
    })

    if not ok then
        logErr("http_pcall_failed", endpoint, tostring(resp))
        return false, nil, "pcall_failed"
    end

    if not resp then
        return false, nil, "no_response"
    end

    local httpOk = resp.StatusCode >= 200 and resp.StatusCode < 300

    if not resp.Body or resp.Body == "" then
        return httpOk, nil, resp.StatusCode
    end

    local decodeOk, decoded = pcall(HttpService.JSONDecode, HttpService, resp.Body)
    if not decodeOk then
        return false, nil, "invalid_json"
    end

    return httpOk, decoded, resp.StatusCode
end

local function postEvent(jobId, tradeId, eventId, eventType, details)
    makeRequest("POST", "/api/autosend/jobs/" .. tostring(jobId) .. "/event", {
        tradeId      = tradeId,
        jobId        = jobId,
        sourceUserId = UserId,
        eventId      = eventId,
        type         = eventType,
        details      = details or {},
    })
end

local function sendStopAck(tradeId, jobId, batchIndex, confirmedSentTable, unknownResult, localState)
    for i = 1, CFG.StopAckRepeatCount do
        makeRequest("POST",
            "/api/autosend/jobs/" .. tostring(jobId) .. "/event",
            {
                eventId      = HttpService:GenerateGUID(false),
                type         = "stop_ack",
                tradeId      = tradeId,
                jobId        = jobId,
                sourceUserId = UserId,
                details = {
                    reason = "user_cancelled",
                    localState = localState or "stopped",
                    realSendEnabled = CFG.REAL_SEND_ENABLED,
                    lastBatchIndex = batchIndex or 0,
                    confirmedSent = confirmedSentTable or {},
                    unknownResult = unknownResult or false,
                    message = "Worker stopped and will not process more batches."
                }
            }
        )
        task.wait(1)
    end
end

local function sendTradeLevelStopAck(tradeId)
    for i = 1, CFG.StopAckRepeatCount do
        makeRequest("POST",
            "/api/autosend/trades/" .. tostring(tradeId) .. "/stop-ack",
            {
                eventId = HttpService:GenerateGUID(false),
                type = "stop_ack",
                tradeId = tradeId,
                sourceUserId = UserId,
                details = {
                    reason = "user_cancelled",
                    localState = "idle_stopped",
                    realSendEnabled = CFG.REAL_SEND_ENABLED,
                    unknownResult = false,
                    message = "Idle worker received STOP_TRADE without jobId and acknowledged at trade level."
                }
            }
        )
        task.wait(1)
    end
end

--------------------------------------------------------------------------------
-- GAME MODULES
--------------------------------------------------------------------------------
local PlayerStateClient
local Networking
local MailboxReady = false

local function loadGameModules()
    local ok1 = pcall(function()
        PlayerStateClient = require(ReplicatedStorage.ClientModules.PlayerStateClient)
    end)
    local ok2 = pcall(function()
        Networking = require(ReplicatedStorage.SharedModules.Networking)
    end)
    if ok2 and Networking and Networking.Mailbox then
        if Networking.Mailbox.SendBatch and Networking.Mailbox.LookupPlayer then
            MailboxReady = true
        end
    end
    return ok1 and ok2
end

local LIST_CATEGORIES  = { Pets = true, HarvestedFruits = true }
local STACK_CATEGORIES = { Seeds = true, Gears = true, Produce = true, Materials = true }

local GEAR_RAW_CATEGORIES = {
    Sprinklers = true,
    Rakes = true,
    MagicDice = true,
    WeatherStaffs = true,
    Teleporters = true,
    Ladders = true,
    WateringCans = true,
    Trowels = true,
    Flashbangs = true,
    Magnets = true,
    StrawberrySnipers = true,
}

local function getRawInventory()
    if not PlayerStateClient then return nil end
    local ok, replica = pcall(PlayerStateClient.GetLocalReplica, PlayerStateClient)
    if ok and replica and replica.Data and replica.Data.Inventory then
        return replica.Data.Inventory
    end
    return nil
end

--------------------------------------------------------------------------------
-- SNAPSHOT BUILDER
--------------------------------------------------------------------------------
local function getGardenSnapshotData()
    local myPlot = nil
    local gardens = workspace:FindFirstChild("Gardens")
    if not gardens then return {} end

    for _, plot in ipairs(gardens:GetChildren()) do
        if tonumber(plot:GetAttribute("OwnerUserId")) == tonumber(UserId) then
            myPlot = plot
            break
        end
    end

    if not myPlot then return {} end
    if CFG.VerboseGardenLogs then
        log("GARDEN_FOUND", "plotName=" .. myPlot.Name)
    end

    local plantsFolder = myPlot:FindFirstChild("Plants")
    if not plantsFolder then return {} end

    local snapshotItems = {}

    local plantCount = 0
    local cropCount = 0

    for _, plant in ipairs(plantsFolder:GetChildren()) do
        local seedName = plant:GetAttribute("SeedName")
        if not seedName then continue end

        local mutation = plant:GetAttribute("Mutation") or plant:GetAttribute("Variant")
        local height = plant:GetAttribute("Height")
        local age = plant:GetAttribute("Age")
        local maxAge = plant:GetAttribute("MaxAge")
        local ready = plant:GetAttribute("PlantGrowthReady")
        local maxFruits = plant:GetAttribute("MaxFruits")
        
        local plantKey = seedName
        if mutation and mutation ~= "" then
            plantKey = seedName .. " [" .. mutation .. "]"
        end

        plantCount = plantCount + 1
        local fruitsFolder = plant:FindFirstChild("Fruits")
        local numFruits = fruitsFolder and #fruitsFolder:GetChildren() or 0

        if CFG.VerboseGardenLogs then
            log("PLANT_FOUND", "seedName=" .. tostring(seedName), "mutation=" .. tostring(mutation or "none"), "height=" .. tostring(height), "ready=" .. tostring(ready), "age=" .. tostring(age), "maxAge=" .. tostring(maxAge), "fruits=" .. tostring(numFruits))
        end
        
        local plantMeta = {
            itemType = "plant",
            seedName = seedName,
            mutation = mutation,
            height = height,
            age = age,
            maxAge = maxAge,
            ready = ready,
            maxFruits = maxFruits,
            source = "Workspace.Gardens"
        }
        
        if not snapshotItems["Plants"] then snapshotItems["Plants"] = {} end
        if not snapshotItems["Plants"][plantKey] then
            snapshotItems["Plants"][plantKey] = { count = 0, meta = plantMeta }
        end
        snapshotItems["Plants"][plantKey].count = snapshotItems["Plants"][plantKey].count + 1
        
        if fruitsFolder then
            for _, fruit in ipairs(fruitsFolder:GetChildren()) do
                local fruitMutation = fruit:GetAttribute("Mutation")
                local sizeMulti = fruit:GetAttribute("SizeMulti")
                local fruitId = fruit:GetAttribute("FruitId")
                
                local cropKey = seedName
                if fruitMutation and fruitMutation ~= "" then
                    cropKey = seedName .. " [" .. fruitMutation .. "]"
                end

                if CFG.VerboseGardenLogs then
                    log("CROP_FOUND", "cropKey=" .. tostring(cropKey), "mutation=" .. tostring(fruitMutation), "sizeMulti=" .. tostring(sizeMulti), "fruitId=" .. tostring(fruitId))
                end

                cropCount = cropCount + 1

                if not snapshotItems["Crops"] then snapshotItems["Crops"] = {} end
                if not snapshotItems["Crops"][cropKey] then
                    snapshotItems["Crops"][cropKey] = {
                        count = 0,
                        meta = {
                            itemType = "crop",
                            seedName = seedName,
                            mutation = fruitMutation,
                            source = "Workspace.Gardens",
                            minSizeMulti = sizeMulti,
                            maxSizeMulti = sizeMulti,
                            avgSizeMulti = sizeMulti,
                            sizeMultiSum = 0
                        }
                    }
                end
                
                local crp = snapshotItems["Crops"][cropKey]
                crp.count = crp.count + 1
                
                if sizeMulti then
                    if crp.meta.minSizeMulti == nil or sizeMulti < crp.meta.minSizeMulti then
                        crp.meta.minSizeMulti = sizeMulti
                    end
                    if crp.meta.maxSizeMulti == nil or sizeMulti > crp.meta.maxSizeMulti then
                        crp.meta.maxSizeMulti = sizeMulti
                    end
                    crp.meta.sizeMultiSum = crp.meta.sizeMultiSum + sizeMulti
                    crp.meta.avgSizeMulti = crp.meta.sizeMultiSum / crp.count
                end
            end
        end
    end

    log("SNAPSHOT_TOTAL", "Plants", plantCount)
    log("SNAPSHOT_TOTAL", "Crops", cropCount)

    return snapshotItems
end

local function buildSnapshot()
    local snap = {}
    local idx  = 0

    local sheckles = 0
    pcall(function() sheckles = LocalPlayer.leaderstats.Sheckles.Value end)
    idx = idx + 1; snap[idx] = {"Currency", "Sheckles", sheckles}

    local inv = getRawInventory()
    if not inv then return snap end

    for category, catData in pairs(inv) do
        if type(catData) ~= "table" then continue end

        if STACK_CATEGORIES[category] then
            for key, count in pairs(catData) do
                if type(count) == "number" and count > 0 then
                    idx = idx + 1; snap[idx] = {category, key, count}
                end
            end
        elseif LIST_CATEGORIES[category] then
            local counts = {}
            for _, entry in pairs(catData) do
                if type(entry) == "table" and entry.Name then
                    local n = entry.Name
                    counts[n] = (counts[n] or 0) + 1
                end
            end
            for name, count in pairs(counts) do
                idx = idx + 1; snap[idx] = {category, name, count}
            end
        elseif GEAR_RAW_CATEGORIES[category] then
            local aggregated = {}
            for key, value in pairs(catData) do
                if type(value) == "number" and value > 0 then
                    aggregated[key] = (aggregated[key] or 0) + value
                elseif type(value) == "table" and value.Name then
                    aggregated[value.Name] = (aggregated[value.Name] or 0) + 1
                end
            end
            for name, count in pairs(aggregated) do
                idx = idx + 1; snap[idx] = {"Gears", name, count}
            end
        end
    end

    local gardenData = getGardenSnapshotData()
    for cat, itemsData in pairs(gardenData) do
        for key, crpData in pairs(itemsData) do
            crpData.meta.sizeMultiSum = nil -- Clean up internal state
            local metaStr = HttpService:JSONEncode(crpData.meta)
            if CFG.VerboseSnapshotItems then
                log("SNAPSHOT_ITEM", "category=" .. cat, "item=" .. key, "count=" .. crpData.count, "meta=" .. metaStr)
            end
            idx = idx + 1; snap[idx] = {cat, key, crpData.count, crpData.meta}
        end
    end

    return snap
end

local function sendSnapshot(snap)
    local payload = {
        userId    = UserId,
        username  = Username,
        inventory = snap,
    }

    if HasNoteTag then
        payload.noteTag = NoteTag
    end

    return makeRequest("POST", "/api/snapshots", payload)
end

local function sendSingleSnapshot(reason)
    local okBuild, snap = pcall(buildSnapshot)
    if not okBuild then
        if CFG.DebugLogs then logErr("snapshot_build_failed", tostring(snap)) end
        return
    end
    local ok = sendSnapshot(snap)
    if CFG.DebugLogs then
        log(ok and "snapshot_sent" or "snapshot_failed", "reason=" .. tostring(reason), "items=" .. #snap)
    end
end

local function sendCriticalSnapshot(reason)
    local okBuild, snap = pcall(buildSnapshot)
    if not okBuild then
        if CFG.DebugLogs then logErr("critical_snapshot_build_failed", tostring(snap)) end
        return
    end
    local ok1 = sendSnapshot(snap)
    if CFG.DebugLogs then
        log(ok1 and "critical_snapshot_sent_primary" or "critical_snapshot_primary_failed", "reason=" .. tostring(reason), "items=" .. #snap)
    end

    task.wait(CFG.SnapshotDupDelay)
    local ok2 = sendSnapshot(snap)
    if CFG.DebugLogs then
        log(ok2 and "critical_snapshot_sent_duplicate" or "critical_snapshot_duplicate_failed", "reason=" .. tostring(reason), "items=" .. #snap)
    end
end

--------------------------------------------------------------------------------
-- MAILBOX ADAPTER
--------------------------------------------------------------------------------
local SEND_NOTES = {
    "here you go", "enjoy", "gift for you", "take this",
    "from me", "special delivery", "a little something",
}

local function resolveTarget(job)
    if job.targetUserId and type(job.targetUserId) == "number" and job.targetUserId > 0 then
        return { ok = true, targetUserId = job.targetUserId }
    end

    if not job.targetUsername or job.targetUsername == "" then
        return { ok = false, error = "target_lookup_failed", details = "No targetUsername provided." }
    end

    if not MailboxReady then
        return { ok = false, error = "mailbox_api_missing", details = "LookupPlayer not available." }
    end

    log("target_lookup_started", job.targetUsername)

    local lookupOk, result = pcall(function()
        return Networking.Mailbox.LookupPlayer:Fire(job.targetUsername)
    end)

    if not lookupOk then
        return { ok = false, error = "target_lookup_failed", details = tostring(result) }
    end

    local uid
    if type(result) == "number" and result > 0 then
        uid = result
    elseif type(result) == "table" then
        uid = result.UserId or result.userId
    end

    if not uid or type(uid) ~= "number" or uid <= 0 then
        return { ok = false, error = "target_lookup_failed", details = "Invalid userId from LookupPlayer." }
    end

    log("target_lookup_success", uid)
    return { ok = true, targetUserId = uid }
end

local function adapterSendBatch(targetUserId, entries)
    if not MailboxReady then
        return { ok = false, error = "mailbox_api_missing", details = "SendBatch not available." }
    end

    local note = SEND_NOTES[math.random(1, #SEND_NOTES)]

    local callOk, success, msg = pcall(function()
        return Networking.Mailbox.SendBatch:Fire(targetUserId, entries, note)
    end)

    if not callOk then
        return { ok = false, error = "sendbatch_unknown_result", details = "pcall failed: " .. tostring(success) }
    end

    if success then
        return { ok = true, resultKnown = true }
    end

    if type(msg) == "string" and msg:lower():find("wait") then
        return { ok = false, error = "sendbatch_cooldown", details = msg }
    end

    if msg and msg ~= "" then
        return { ok = false, error = "sendbatch_error", details = tostring(msg) }
    end

    return { ok = false, error = "sendbatch_unknown_result", details = "SendBatch returned false with no message." }
end

--------------------------------------------------------------------------------
-- ENTRY BUILDER
--------------------------------------------------------------------------------
local function validateApprovedBatch(approvedBatch)
    for i, tuple in ipairs(approvedBatch) do
        if type(tuple) ~= "table" or #tuple < 3 then
            return false, "Tuple #" .. i .. " is malformed."
        end
        local cat, key, count = tuple[1], tuple[2], tuple[3]
        if type(cat) ~= "string" or cat == "" then
            return false, "Tuple #" .. i .. " has invalid category."
        end
        if type(key) ~= "string" or key == "" then
            return false, "Tuple #" .. i .. " has invalid key."
        end
        if type(count) ~= "number" or count <= 0 or math.floor(count) ~= count then
            return false, "Tuple #" .. i .. " has invalid count: " .. tostring(count)
        end

        if STACK_CATEGORIES[cat] then
            if count > CFG.MaxApprovedStackAmountPerBatch then
                return false, "Tuple #" .. i .. " stack count " .. count .. " exceeds safety limit " .. CFG.MaxApprovedStackAmountPerBatch
            end
        end

        if LIST_CATEGORIES[cat] then
            if count > CFG.MaxEntriesPerBatch then
                return false, "Tuple #" .. i .. " list count " .. count .. " exceeds entry limit " .. CFG.MaxEntriesPerBatch
            end
        end

        if cat == "Currency" then
            return false, "Currency AutoSend is not supported."
        end
    end
    return true, nil
end

local function splitApprovedBatch(approvedBatch)
    local wave1 = {}
    local wave2 = {}
    
    for i, item in ipairs(approvedBatch) do
        local cat = item[1]
        local key = item[2]
        local count = item[3]
        
        local w1Count = 0
        local w2Count = 0
        
        if count == 1 then
            w1Count = 0
            w2Count = 1
        elseif count > 1 then
            w1Count = math.floor(count / 2)
            w2Count = count - w1Count
        end
        
        if w1Count > 0 then
            table.insert(wave1, {cat, key, w1Count})
        end
        if w2Count > 0 then
            table.insert(wave2, {cat, key, w2Count})
        end
    end
    
    return wave1, wave2
end

local function buildEntriesFromApprovedBatch(approvedBatch)
    local inv = getRawInventory()
    if not inv then
        return { ok = false, error = "local_entry_build_failed", details = "No raw inventory available." }
    end

    local entries    = {}
    local entryCount = 0

    for _, tuple in ipairs(approvedBatch) do
        local cat   = tuple[1]
        local key   = tuple[2]
        local count = tuple[3]

        local catData = inv[cat]
        local actualCat = cat
        local isGearList = false

        if cat == "Gears" then
            for rawCat, _ in pairs(GEAR_RAW_CATEGORIES) do
                if inv[rawCat] and type(inv[rawCat]) == "table" then
                    -- Check if it's a stack
                    if type(inv[rawCat][key]) == "number" then
                        catData = inv[rawCat]
                        actualCat = rawCat
                        break
                    end
                    -- Check if it's a list
                    local foundInList = false
                    for _, entryData in pairs(inv[rawCat]) do
                        if type(entryData) == "table" and entryData.Name == key then
                            foundInList = true
                            break
                        end
                    end
                    if foundInList then
                        catData = inv[rawCat]
                        actualCat = rawCat
                        isGearList = true
                        break
                    end
                end
            end
            if not catData then
                return { ok = false, error = "local_entry_build_failed", details = "Gears '" .. key .. "' not found in any raw category." }
            end
        elseif not catData or type(catData) ~= "table" then
            return { ok = false, error = "local_entry_build_failed", details = "Category '" .. cat .. "' not found in local inventory." }
        end

        if STACK_CATEGORIES[actualCat] or (cat == "Gears" and not isGearList) then
            local owned = tonumber(catData[key])
            if not owned or owned < count then
                return { ok = false, error = "local_entry_build_failed", details = "Stack '" .. key .. "' insufficient locally (" .. tostring(owned or 0) .. "/" .. count .. ")." }
            end
            local left = count
            while left > 0 do
                local c = math.min(CFG.MaxStackPerEntry, left)
                entryCount = entryCount + 1
                entries[entryCount] = { Category = actualCat, ItemKey = key, Count = c }
                left = left - c
            end

        elseif LIST_CATEGORIES[actualCat] or isGearList then
            local collected = {}
            local found = 0
            for entryId, entryData in pairs(catData) do
                if type(entryData) == "table" and entryData.Name == key then
                    if not entryData.Equipped then
                        found = found + 1
                        collected[found] = entryId
                        if found >= count then break end
                    end
                end
            end
            if found < count then
                return { ok = false, error = "local_entry_build_failed", details = "List '" .. key .. "' insufficient locally (" .. found .. "/" .. count .. ")." }
            end
            for i = 1, found do
                entryCount = entryCount + 1
                entries[entryCount] = { Category = actualCat, ItemKey = collected[i], Count = 1 }
            end
        else
            return { ok = false, error = "local_entry_build_failed", details = "Unknown category '" .. actualCat .. "'." }
        end
    end

    if entryCount == 0 then
        return { ok = false, error = "local_entry_build_failed", details = "No entries produced." }
    end

    if entryCount > CFG.MaxEntriesPerBatch then
        return { ok = false, error = "local_entry_build_failed", details = "Built " .. entryCount .. " entries, exceeds limit " .. CFG.MaxEntriesPerBatch .. "." }
    end

    return { ok = true, entries = entries }
end

--------------------------------------------------------------------------------
-- AUTOSEND WORKER
--------------------------------------------------------------------------------
local WorkerIsActive   = false
local JobStartInFlight = false
local CurrentJobId = nil
local CurrentTradeId = nil

local function clearLocalJobMemory()
    WorkerIsActive   = false
    JobStartInFlight = false
    CurrentJobId = nil
    CurrentTradeId = nil
    -- Everything else is lexically scoped and GC'd safely.
end

local function handleProgressDirective(progressData, jobId, tradeId)
    if not progressData then return false end

    if progressData.command and progressData.command.type == "STOP_TRADE" then
        log("progress_response_stop", jobId)
        sendStopAck(tradeId, jobId)
        log("stop_ack_sent", jobId)
        sendCriticalSnapshot("stop_received")
        return true
    end

    if progressData.completed then
        log("trade_completed", jobId)
        sendSingleSnapshot("trade_completed")
        return true
    end

    if progressData.mode == "needs_reconcile" then
        log("needs_reconcile_entered", jobId)
        sendCriticalSnapshot("needs_reconcile")
        return true
    end

    return false
end

local function pollForStop(jobId, tradeId)
    local ok, resp = makeRequest("GET", "/api/autosend/poll?robloxUserId=" .. tostring(UserId))
    if ok and resp and resp.command and resp.command.type == "STOP_TRADE" then
        if not resp.command.jobId or resp.command.jobId == jobId then
            return true
        end
    end
    return false
end

local function runJob(job)
    log("job_received", job.jobId)

    local tradeId = job.tradeId
    local jobId   = job.jobId
    local items   = job.items
    
    CurrentJobId = jobId
    CurrentTradeId = tradeId
    
    if not MailboxReady then
        logErr("mailbox_api_missing", "Cannot run AutoSend.")
        postEvent(jobId, tradeId, HttpService:GenerateGUID(false), "mailbox_api_missing", { message = "Mailbox API not loaded." })
        return
    end

    local targetResult = resolveTarget(job)
    if not targetResult.ok then
        logErr(targetResult.error, targetResult.details)
        postEvent(jobId, tradeId, HttpService:GenerateGUID(false), targetResult.error, { message = targetResult.details })
        return
    end
    local targetUserId = targetResult.targetUserId

    local batchIndex = 1

    while WorkerIsActive do
        log("batch_started_sent", batchIndex)

        local authOk, authData, authErr = makeRequest("POST",
            "/api/autosend/jobs/" .. tostring(jobId) .. "/batch-started",
            { tradeId = tradeId, jobId = jobId, sourceUserId = UserId, batchIndex = batchIndex }
        )

        if not authOk or not authData then
            log("batch_authorization_failed", jobId, tostring(authErr))
            postEvent(jobId, tradeId, HttpService:GenerateGUID(false), "batch_authorization_failed", {
                message = "batch-started request failed: " .. tostring(authErr),
            })
            return
        end

        if not authData.continue then
            log("batch_started_denied", jobId, authData.reason or "none")
            if authData.emergencyStop or (authData.command and authData.command.type == "STOP_TRADE") then
                log("stop_received", jobId)
                sendStopAck(tradeId, jobId)
                log("stop_ack_sent", jobId)
            end
            return
        end

        log("batch_started_continue", jobId)

        local eventId       = authData.eventId
        local approvedBatch = authData.approvedBatch
        local cooldown      = authData.giftCooldown or CFG.GiftCooldown

        if type(eventId) ~= "string" or eventId == "" then
            logErr("invalid_backend_response", "eventId missing or not a string")
            postEvent(jobId, tradeId, HttpService:GenerateGUID(false), "invalid_backend_response", { message = "eventId missing." })
            return
        end

        if type(approvedBatch) ~= "table" or #approvedBatch == 0 then
            logErr("invalid_backend_response", "approvedBatch empty or not a table")
            postEvent(jobId, tradeId, eventId, "invalid_backend_response", { message = "approvedBatch empty." })
            return
        end

        local validBatch, validErr = validateApprovedBatch(approvedBatch)
        if not validBatch then
            logErr("approved_batch_exceeds_safety_limit", validErr)
            postEvent(jobId, tradeId, eventId, "approved_batch_exceeds_safety_limit", { message = validErr })
            return
        end

        log("approved_batch_received", eventId)

        local wave1, wave2 = splitApprovedBatch(approvedBatch)

        local function executeWave(waveBatch, waveName)
            if #waveBatch == 0 then return {ok=true, sent=false} end
            
            local buildRes = buildEntriesFromApprovedBatch(waveBatch)
            if not buildRes.ok then
                logErr("local_entry_build_failed", buildRes.details)
                postEvent(jobId, tradeId, eventId, buildRes.error, { message = buildRes.details })
                return {ok=false}
            end
            
            local gameEntries = buildRes.entries
            local waveEventId = HttpService:GenerateGUID(false)
            
            log("pre_send_grace_started", "Waiting " .. CFG.PreSendGraceSeconds .. "s before " .. waveName)
            for i = 1, CFG.PreSendGraceSeconds do
                if pollForStop(jobId, tradeId) then
                    log("stop_received", jobId)
                    return {ok=false, stopped=true}
                end
                task.wait(1)
            end
            
            log("wave_started", waveEventId)
            
            if not CFG.REAL_SEND_ENABLED then
                log("DRY_RUN", "Would send " .. #gameEntries .. " entries for event " .. waveEventId)
                postEvent(jobId, tradeId, waveEventId, "dry_run_batch_seen", { details = "Dry run active. Batch evaluated." })
                task.wait(1.5)
                return {ok=true, sent=false, dry=true}
            end

            log("sendbatch_called", waveEventId)
            local sendResult = adapterSendBatch(targetUserId, gameEntries)
            
            if not sendResult.ok then
                logErr(sendResult.error, waveEventId, sendResult.details or "")
                postEvent(jobId, tradeId, waveEventId, sendResult.error, { message = sendResult.details or "" })
                return {ok=false}
            end

            log("sendbatch_success", waveEventId)

            local progressPayload = {
                eventId      = waveEventId,
                tradeId      = tradeId,
                jobId        = jobId,
                sourceUserId = UserId,
                batchIndex   = batchIndex,
                sentDelta    = waveBatch,
            }

            local progressOk   = false
            local progressData = nil

            for attempt = 1, 2 do
                local reqOk, resData = makeRequest("POST",
                    "/api/autosend/jobs/" .. tostring(jobId) .. "/progress",
                    progressPayload
                )
                if reqOk and resData then
                    progressOk   = true
                    progressData = resData
                    log("progress_sent", waveEventId)
                    break
                end
                if attempt < 2 then
                    log("progress_retry", waveEventId, "attempt", attempt)
                    task.wait(1)
                end
            end

            if not progressOk then
                logErr("progress_report_failed", waveEventId)
                postEvent(jobId, tradeId, waveEventId, "progress_report_failed", { message = "Failed after 2 attempts." })
                return {ok=false}
            end

            if not progressData then
                logErr("invalid_backend_response", "Progress response body is nil")
                postEvent(jobId, tradeId, waveEventId, "invalid_backend_response", { message = "Progress response nil." })
                return {ok=false}
            end

            sendSingleSnapshot("after_wave_progress")
            
            return {ok=true, sent=true, progressData=progressData}
        end
        
        local w1Res = executeWave(wave1, "Wave 1")
        if not w1Res.ok then
            if w1Res.stopped then
                log("stop_received_during_grace", jobId)
                sendStopAck(tradeId, jobId, batchIndex, {}, false, "stopped_before_wave1")
                log("stop_ack_sent_before_send", jobId)
                sendCriticalSnapshot("stopped_before_wave")
                return
            end
            return
        end
        if handleProgressDirective(w1Res.progressData, jobId, tradeId) then
            return
        end
        
        local w2Res = executeWave(wave2, "Wave 2")
        if not w2Res.ok then
            if w2Res.stopped then
                log("stop_received_during_grace", jobId)
                sendStopAck(tradeId, jobId, batchIndex, {}, false, "stopped_between_waves")
                log("stop_ack_sent_before_send", jobId)
                sendCriticalSnapshot("stopped_between_waves")
                return
            end
            return
        end
        
        if handleProgressDirective(w2Res.progressData, jobId, tradeId) then
            return
        end

        local progressData = w2Res.progressData or w1Res.progressData
        if not progressData then return end -- dry run

        if progressData.continue then
            batchIndex = batchIndex + 1
            task.wait(cooldown)
            continue
        end

        logErr("invalid_backend_response", "Progress response missing continue/completed/stop/reconcile")
        postEvent(jobId, tradeId, eventId, "invalid_backend_response", {
            message = "Progress response has no recognized directive.",
        })
        return
    end
end

local function pollJobs()
    if WorkerIsActive or JobStartInFlight then return end

    log("job_poll_started")
    local ok, resp = makeRequest("GET", "/api/autosend/poll?robloxUserId=" .. tostring(UserId))

    if not ok or not resp then return end

    -- Normalize response format
    local hasJob = false
    local jobData = nil
    if resp.success and resp.job then
        hasJob = true
        jobData = resp.job
    elseif resp.hasJob and resp.jobId then
        hasJob = true
        jobData = resp
    end

    if hasJob and jobData.mode == "needs_reconcile" then
        log("needs_reconcile_entered", jobData.jobId or "unknown")
        return
    end

    if hasJob and jobData.jobId then
        WorkerIsActive   = true
        JobStartInFlight = true

        task.spawn(function()
            JobStartInFlight = false

            local jobOk, runtimeErr = xpcall(function()
                runJob(jobData)
            end, debug.traceback)

            if not jobOk then
                logErr("runjob_crashed", tostring(runtimeErr))
                pcall(postEvent, jobData.jobId, jobData.tradeId, HttpService:GenerateGUID(false), "client_runtime_error", {
                    message = tostring(runtimeErr),
                })
            end

            task.delay(10, function()
                if CFG.REAL_SEND_ENABLED then
                    sendCriticalSnapshot("final_reconcile")
                else
                    sendSingleSnapshot("final_reconcile")
                end
            end)
            log("job_completed_or_aborted", jobData.jobId)
            clearLocalJobMemory()
        end)
        return
    end

    if resp.command and resp.command.type == "STOP_TRADE" then
        if resp.command.jobId then
            sendStopAck(resp.command.tradeId, resp.command.jobId)
            log("stop_ack_sent", resp.command.jobId)
        else
            log("stop_command_without_jobid", resp.command.tradeId, "using_trade_level_fallback")
            sendTradeLevelStopAck(resp.command.tradeId)
            log("trade_level_stop_ack_sent", resp.command.tradeId)
        end
    end
end

--------------------------------------------------------------------------------
-- BOOTSTRAP
--------------------------------------------------------------------------------
log("init", "Starting TrackStat & AutoSend V1...")

if not game:IsLoaded() then game.Loaded:Wait() end

while not loadGameModules() do task.wait(1) end

while not LocalPlayer:FindFirstChild("leaderstats")
   or not LocalPlayer.leaderstats:FindFirstChild("Sheckles") do
    task.wait(1)
end

while not getRawInventory() do task.wait(1) end

log("startup_ready", "All dependencies loaded. MailboxReady=" .. tostring(MailboxReady))

task.spawn(function()
    sendSingleSnapshot("startup")
    pollJobs()
end)

task.spawn(function()
    while true do
        task.wait(CFG.SnapshotInterval)
        if WorkerIsActive then continue end
        sendSingleSnapshot("periodic")
    end
end)

task.spawn(function()
    while true do
        task.wait(CFG.IdlePollInterval)
        if not WorkerIsActive and not JobStartInFlight then
            pollJobs()
        end
    end
end)

log("system_active", "Running in headless background mode.")
