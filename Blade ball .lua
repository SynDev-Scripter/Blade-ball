--[[
    Auto Parry + Discord Logger
    Updated Luau Script
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local StarterGui = game:GetService("StarterGui")
local UserInputService = game:GetService("UserInputService")
local Stats = game:GetService("Stats")
local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LocalPlayer = Players.LocalPlayer

local httpRequest = (syn and syn.request)
    or (http and http.request)
    or http_request
    or request
    or (fluxus and fluxus.request)

-- ======================
-- CONFIG
-- ======================
local Config = {
    ToggleKey = Enum.KeyCode.K,

    -- Timing & Distance Parameters
    BaseReactionWindow = 0.18,
    PingScalar = 0.85,
    CloseClashDistance = 25,
    FarDistanceThreshold = 100,
    FarWindowMultiplier = 0.75,
    InboundDotThreshold = -0.2,

    -- Speed Scaling
    SpeedScalingFactor = 0.0008,

    -- Lockout (Cooldown between parries)
    MinLockout = 0.015,
    MaxLockout = 0.2,

    -- Discord (Leave blank or set per-user before public distribution)
    WebhookURL = "",
    LogEnabled = true,
    LogParries = true,
    LogToggles = true,
    LogDeaths = true,
    LogCooldown = 0.6,
}

-- ======================
-- STATE
-- ======================
local AutoParryEnabled = false
local IsParried = false
local ParryCount = 0
local SessionStart = os.time()
local LastLogTime = 0
local LockoutToken = 0

local CachedBall = nil
local TargetConn = nil
local BallRemovedConn = nil
local Connections = {}

-- ======================
-- UTILS
-- ======================
local function Notify(title, text)
    pcall(function()
        StarterGui:SetCore("SendNotification", {
            Title = title,
            Text = text,
            Duration = 2.2,
        })
    end)
end

local function GetPingSeconds()
    local ok, ping = pcall(function()
        local netStats = Stats:FindFirstChild("Network")
        local serverStats = netStats and netStats:FindFirstChild("ServerStatsItem")
        local dataPing = serverStats and serverStats:FindFirstChild("Data Ping")
        if dataPing and typeof(dataPing.GetValue) == "function" then
            return dataPing:GetValue() / 1000
        end
        return LocalPlayer:GetNetworkPing()
    end)
    return (ok and typeof(ping) == "number" and ping >= 0) and ping or 0.04
end

local function FindActiveBall()
    local ballsFolder = workspace:FindFirstChild("Balls")
    if not ballsFolder then
        return nil
    end

    for _, ball in ipairs(ballsFolder:GetChildren()) do
        if ball:IsA("BasePart") and (ball:GetAttribute("realBall") or ball:FindFirstChild("zoomies")) then
            return ball
        end
    end

    return nil
end

local function SetParryLockout(duration)
    LockoutToken += 1
    local currentToken = LockoutToken
    IsParried = true

    task.delay(duration, function()
        if LockoutToken == currentToken then
            IsParried = false
        end
    end)
end

local function ClearParryLockout()
    LockoutToken += 1
    IsParried = false
end

-- ======================
-- DISCORD LOGGER
-- ======================
local function SendDiscordLog(title, description, color, fields)
    if not Config.LogEnabled then
        return
    end

    local url = Config.WebhookURL
    if typeof(url) ~= "string" or url == "" or url == "YOUR_WEBHOOK_URL_HERE" then
        return
    end

    local now = os.clock()
    if now - LastLogTime < Config.LogCooldown then
        return
    end
    LastLogTime = now

    local payload = HttpService:JSONEncode({
        username = "Blade Ball Logger",
        embeds = {
            {
                title = title,
                description = description,
                color = color or 5793266,
                timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
                footer = {
                    text = "Auto Parry Logger • " .. LocalPlayer.Name,
                },
                fields = fields or {},
            },
        },
    })

    task.spawn(function()
        pcall(function()
            if typeof(httpRequest) == "function" then
                httpRequest({
                    Url = url,
                    Method = "POST",
                    Headers = {
                        ["Content-Type"] = "application/json",
                    },
                    Body = payload,
                })
            else
                HttpService:PostAsync(url, payload, Enum.HttpContentType.ApplicationJson)
            end
        end)
    end)
end

local function LogParry(distance, speed, timeToReach, method)
    if not Config.LogParries then
        return
    end
    ParryCount += 1

    SendDiscordLog(
        "Parry Fired",
        "Triggered a parry action",
        5763719,
        {
            { name = "Distance", value = string.format("%.1f studs", distance), inline = true },
            { name = "Speed", value = string.format("%.1f", speed), inline = true },
            { name = "Time to Hit", value = string.format("%.3fs", timeToReach), inline = true },
            { name = "Method", value = method or "None", inline = true },
            { name = "Total Parries", value = tostring(ParryCount), inline = true },
            { name = "Ping", value = string.format("%.0fms", GetPingSeconds() * 1000), inline = true },
        }
    )
end

local function LogToggle(enabled)
    if not Config.LogToggles then
        return
    end
    SendDiscordLog(
        enabled and "Auto Parry Enabled" or "Auto Parry Disabled",
        enabled and "Script is now active" or "Script has been turned off",
        enabled and 5763719 or 15548997
    )
end

local function LogDeath()
    if not Config.LogDeaths then
        return
    end
    SendDiscordLog(
        "Player Died",
        "Character died or reset",
        15158332,
        {
            { name = "Parries This Life", value = tostring(ParryCount), inline = true },
            { name = "Session Time", value = string.format("%ds", os.time() - SessionStart), inline = true },
        }
    )
    ParryCount = 0
end

-- ======================
-- PARRY INPUT
-- ======================
local function FindParryRemote()
    local direct = ReplicatedStorage:FindFirstChild("ParryAttempt", true)
    if direct and direct:IsA("RemoteEvent") then
        return direct
    end

    local remotesFolder = ReplicatedStorage:FindFirstChild("Remotes")
    local buttonRemote = remotesFolder and remotesFolder:FindFirstChild("ParryButtonPress")
    if buttonRemote and buttonRemote:IsA("RemoteEvent") then
        return buttonRemote
    end

    return nil
end

local function FireParryInput()
    local methods = {}

    if typeof(mouse1click) == "function" then
        task.spawn(mouse1click)
        table.insert(methods, "mouse1click")
    end

    if typeof(keypress) == "function" and typeof(keyrelease) == "function" then
        task.spawn(function()
            keypress(0x46)
            task.wait(0.005)
            keyrelease(0x46)
        end)
        table.insert(methods, "keypress F")
    end

    local remote = FindParryRemote()
    if remote then
        remote:FireServer()
        table.insert(methods, "Remote")
    end

    return #methods > 0 and table.concat(methods, " + ") or "None"
end

-- ======================
-- BALL & CHARACTER TRACKING
-- ======================
local function DisconnectBallListeners()
    if TargetConn then
        TargetConn:Disconnect()
        TargetConn = nil
    end
    if BallRemovedConn then
        BallRemovedConn:Disconnect()
        BallRemovedConn = nil
    end
end

local function BindBall(ball)
    DisconnectBallListeners()
    CachedBall = ball
    ClearParryLockout()

    if not ball then
        return
    end

    TargetConn = ball:GetAttributeChangedSignal("target"):Connect(function()
        ClearParryLockout()
    end)

    BallRemovedConn = ball.AncestryChanged:Connect(function(_, parent)
        if not parent and CachedBall == ball then
            CachedBall = nil
            DisconnectBallListeners()
            ClearParryLockout()
        end
    end)
end

local function RefreshBall()
    local ball = FindActiveBall()
    if ball ~= CachedBall then
        BindBall(ball)
    end
    return CachedBall
end

local function OnCharacterAdded(character)
    ClearParryLockout()
    local humanoid = character:WaitForChild("Humanoid", 8)
    if humanoid then
        humanoid.Died:Connect(LogDeath)
    end
end

if LocalPlayer.Character then
    OnCharacterAdded(LocalPlayer.Character)
end
table.insert(Connections, LocalPlayer.CharacterAdded:Connect(OnCharacterAdded))

table.insert(Connections, UserInputService.InputBegan:Connect(function(input, gameProcessed)
    if gameProcessed then
        return
    end
    if input.KeyCode == Config.ToggleKey then
        AutoParryEnabled = not AutoParryEnabled
        Notify("Auto Parry", AutoParryEnabled and "ENABLED" or "DISABLED")
        LogToggle(AutoParryEnabled)
    end
end))

task.spawn(function()
    local ballsFolder = workspace:WaitForChild("Balls", 10)
    if not ballsFolder then
        return
    end

    table.insert(Connections, ballsFolder.ChildAdded:Connect(function()
        RefreshBall()
    end))

    table.insert(Connections, ballsFolder.ChildRemoved:Connect(function()
        RefreshBall()
    end))

    RefreshBall()
end)

-- ======================
-- MAIN LOOP
-- ======================
table.insert(Connections, RunService.PreRender:Connect(function()
    if not AutoParryEnabled or IsParried then
        return
    end

    local ball = (CachedBall and CachedBall.Parent) and CachedBall or RefreshBall()
    if not ball then
        return
    end

    if ball:GetAttribute("target") ~= LocalPlayer.Name then
        return
    end

    local character = LocalPlayer.Character
    local hrp = character and character:FindFirstChild("HumanoidRootPart")
    if not hrp then
        return
    end

    local zoomies = ball:FindFirstChild("zoomies")
    local velocity = (zoomies and zoomies:IsA("LinearVelocity"))
        and zoomies.VectorVelocity
        or ball.AssemblyLinearVelocity

    local speed = velocity.Magnitude
    if speed <= 0 then
        return
    end

    local toBall = ball.Position - hrp.Position
    local distance = toBall.Magnitude
    if distance <= 0 then
        return
    end

    local timeToReach = distance / speed
    local toBallDir = toBall / distance
    local ballDir = velocity.Unit
    local inboundDot = toBallDir:Dot(ballDir)
    local ping = GetPingSeconds()

    -- 1. Close clash
    if distance <= Config.CloseClashDistance then
        SetParryLockout(Config.MinLockout)
        local method = FireParryInput()
        LogParry(distance, speed, timeToReach, method .. " [Close Clash]")
        return
    end

    -- 2. Medium & long range
    if inboundDot <= Config.InboundDotThreshold then
        local dynamicBase = Config.BaseReactionWindow
        if distance > Config.FarDistanceThreshold then
            dynamicBase *= Config.FarWindowMultiplier
        end

        local triggerWindow = dynamicBase + (ping * Config.PingScalar) + (speed * Config.SpeedScalingFactor)
        if timeToReach <= triggerWindow then
            local lockoutDelay = math.clamp(timeToReach * 0.25, Config.MinLockout, Config.MaxLockout)
            SetParryLockout(lockoutDelay)
            local method = FireParryInput()
            LogParry(distance, speed, timeToReach, method .. " [Dynamic]")
        end
    end
end))

-- Startup log
task.delay(1, function()
    SendDiscordLog(
        "Script Loaded",
        "Auto Parry + Discord Logger initialized",
        3447003,
        {
            { name = "Player", value = LocalPlayer.Name, inline = true },
            { name = "UserId", value = tostring(LocalPlayer.UserId), inline = true },
            { name = "Ping", value = string.format("%.0fms", GetPingSeconds() * 1000), inline = true },
        }
    )
end)

print("[Auto Parry] Loaded successfully | Press K to toggle")
