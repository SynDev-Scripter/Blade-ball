--[[
    Auto Parry + Discord Logger
    Curve-Aware, Close-Clash & Far-Range Luau Script
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local StarterGui = game:GetService("StarterGui")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")
local Stats = game:GetService("Stats")
local HttpService = game:GetService("HttpService")

local LocalPlayer = Players.LocalPlayer
local rng = Random.new()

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

    -- Range & Timing Parameters
    BaseReactionWindow = 0.175,
    PingScalar = 0.92,
    CloseClashDistance = 26,
    CloseClashMinClosingSpeed = 12,
    FarDistanceThreshold = 100,
    FarWindowMultiplier = 0.76,
    MinTriggerWindow = 0.055,
    MaxTriggerWindow = 0.68,

    -- Curve & Trajectory Detection
    BaseInboundDotThreshold = -0.22,
    CurveInboundDotThreshold = 0.12, -- Allows sharp sideways curve flicks
    CurveTurnRateThreshold = 1.8,    -- rad/s angular velocity threshold
    CurveWindowBonus = 0.045,        -- Extra buffer when ball is curving sharply
    MaxMissRadius = 11.5,            -- Closest approach radius (studs) to count as inbound

    -- Speed & Acceleration Scaling
    SpeedScalingFactor = 0.0008,
    UseAccelerationSolve = true,

    -- Lockouts
    CloseClashLockout = 0.016,
    MinLockout = 0.025,
    MaxLockout = 0.22,

    -- Humanization / Jitter
    TimingJitterSeconds = 0.01,
    KeyHoldMin = 0.008,
    KeyHoldMax = 0.016,

    -- Discord
    WebhookURL = "",
    LogEnabled = false,
    LogParries = false,
    LogToggles = true,
    LogDeaths = true,
    LogCooldown = 1.25,
}

-- ======================
-- SCOPED STATE & CLEANUP
-- ======================
local State = {
    Destroyed = false,
    Enabled = false,
    IsParried = false,
    ParryCount = 0,
    SessionStart = os.time(),
    LastLogTime = 0,
    LockoutToken = 0,
    IsSendingLog = false,

    -- Ball tracking & kinematics
    CachedBall = nil,
    LastBallDir = nil,
    LastBallSpeed = nil,
    SmoothedTurnRate = 0,
    SmoothedAccel = 0,

    TargetConn = nil,
    BallRemovedConn = nil,
    DiedConn = nil,
    Connections = {},
    LogQueue = {},
}

local env = (getgenv and getgenv()) or _G
local cleanupSlotKey = "_ap_cleanup_" .. tostring(math.random(100000, 999999))

local function CleanupAll()
    if State.Destroyed then
        return
    end
    State.Destroyed = true
    State.Enabled = false

    if State.TargetConn then
        State.TargetConn:Disconnect()
        State.TargetConn = nil
    end
    if State.BallRemovedConn then
        State.BallRemovedConn:Disconnect()
        State.BallRemovedConn = nil
    end
    if State.DiedConn then
        State.DiedConn:Disconnect()
        State.DiedConn = nil
    end

    for _, conn in ipairs(State.Connections) do
        if conn and conn.Connected then
            conn:Disconnect()
        end
    end
    table.clear(State.Connections)
    table.clear(State.LogQueue)
    State.CachedBall = nil
end

if typeof(env._ap_active_cleanup) == "function" then
    pcall(env._ap_active_cleanup)
end
env[cleanupSlotKey] = CleanupAll
env._ap_active_cleanup = CleanupAll

-- ======================
-- UTILS
-- ======================
local function Jitter(amount)
    if amount <= 0 then
        return 0
    end
    return rng:NextNumber(-amount, amount)
end

local function Notify(title, text)
    if State.Destroyed then
        return
    end
    pcall(function()
        StarterGui:SetCore("SendNotification", {
            Title = title,
            Text = text,
            Duration = 2.0,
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
    if ok and typeof(ping) == "number" and ping >= 0 and ping < 5 then
        return ping
    end
    return 0.045
end

local function IsValidVector(v)
    return typeof(v) == "Vector3" and v == v and v.Magnitude > 0.001
end

local function ResetKinematics()
    State.LastBallDir = nil
    State.LastBallSpeed = nil
    State.SmoothedTurnRate = 0
    State.SmoothedAccel = 0
end

local function FindActiveBall()
    local ballsFolder = workspace:FindFirstChild("Balls")
    if not ballsFolder then
        return nil
    end

    for _, ball in ipairs(ballsFolder:GetChildren()) do
        if ball:IsA("BasePart") then
            local isReal = ball:GetAttribute("realBall")
            if isReal == true or (isReal == nil and ball:FindFirstChild("zoomies") ~= nil) then
                return ball
            end
        end
    end

    return nil
end

local function SetParryLockout(duration)
    State.LockoutToken += 1
    local currentToken = State.LockoutToken
    State.IsParried = true

    task.delay(math.max(0.01, duration), function()
        if not State.Destroyed and State.LockoutToken == currentToken then
            State.IsParried = false
        end
    end)
end

local function ClearParryLockout()
    State.LockoutToken += 1
    State.IsParried = false
end

-- Solves time-to-impact factoring in constant acceleration: d = v*t + 0.5*a*t^2
local function ComputeTimeToImpact(distance, closingSpeed, accel)
    if closingSpeed <= 0.1 then
        return math.huge
    end

    if not Config.UseAccelerationSolve or math.abs(accel) < 1 then
        return distance / closingSpeed
    end

    -- Clamp acceleration to reasonable bounds so frame spikes don't distort ETA
    local clampedAccel = math.clamp(accel, -150, 450)
    local discriminant = (closingSpeed * closingSpeed) + (2 * clampedAccel * distance)
    if discriminant <= 0 then
        return distance / closingSpeed
    end

    local t = (-closingSpeed + math.sqrt(discriminant)) / clampedAccel
    if t > 0 and t < 10 then
        return t
    end
    return distance / closingSpeed
end

-- ======================
-- DISCORD LOGGER (QUEUED)
-- ======================
local function ProcessLogQueue()
    if State.Destroyed or State.IsSendingLog or not Config.LogEnabled or typeof(httpRequest) ~= "function" then
        return
    end

    local url = Config.WebhookURL
    if typeof(url) ~= "string" or url == "" or url == "YOUR_WEBHOOK_URL_HERE" then
        table.clear(State.LogQueue)
        return
    end

    local now = os.clock()
    local elapsed = now - State.LastLogTime
    if elapsed < Config.LogCooldown then
        task.delay(Config.LogCooldown - elapsed + 0.03, function()
            if not State.Destroyed then
                ProcessLogQueue()
            end
        end)
        return
    end

    local nextPayload = table.remove(State.LogQueue, 1)
    if not nextPayload then
        return
    end

    State.IsSendingLog = true
    State.LastLogTime = os.clock()

    task.spawn(function()
        pcall(function()
            httpRequest({
                Url = url,
                Method = "POST",
                Headers = {
                    ["Content-Type"] = "application/json",
                },
                Body = nextPayload,
            })
        end)
        State.IsSendingLog = false
        if not State.Destroyed and #State.LogQueue > 0 then
            ProcessLogQueue()
        end
    end)
end

local function SendDiscordLog(title, description, color, fields)
    if State.Destroyed or not Config.LogEnabled or typeof(httpRequest) ~= "function" then
        return
    end

    local url = Config.WebhookURL
    if typeof(url) ~= "string" or url == "" or url == "YOUR_WEBHOOK_URL_HERE" then
        return
    end

    if #State.LogQueue >= 10 then
        table.remove(State.LogQueue, 1)
    end

    local payload = HttpService:JSONEncode({
        username = "Match Logger",
        embeds = {
            {
                title = title,
                description = description,
                color = color or 5793266,
                timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
                footer = {
                    text = "Session • " .. LocalPlayer.Name,
                },
                fields = fields or {},
            },
        },
    })

    table.insert(State.LogQueue, payload)
    ProcessLogQueue()
end

local function LogParry(distance, speed, timeToReach, tag)
    if not Config.LogParries then
        return
    end
    State.ParryCount += 1

    SendDiscordLog(
        "Parry Triggered",
        "Parry event recorded",
        5763719,
        {
            { name = "Distance", value = string.format("%.1f", distance), inline = true },
            { name = "Speed", value = string.format("%.1f", speed), inline = true },
            { name = "ETA", value = string.format("%.3fs", timeToReach), inline = true },
            { name = "Type", value = tag or "Standard", inline = true },
            { name = "Count", value = tostring(State.ParryCount), inline = true },
            { name = "Ping", value = string.format("%.0fms", GetPingSeconds() * 1000), inline = true },
        }
    )
end

local function LogToggle(enabled)
    if not Config.LogToggles then
        return
    end
    SendDiscordLog(
        enabled and "Mode Active" or "Mode Paused",
        enabled and "Auto parry toggled on" or "Auto parry toggled off",
        enabled and 5763719 or 15548997
    )
end

local function LogDeath()
    if not Config.LogDeaths then
        return
    end
    SendDiscordLog(
        "Round Reset",
        "Character died or reset",
        15158332,
        {
            { name = "Parries", value = tostring(State.ParryCount), inline = true },
            { name = "Elapsed", value = string.format("%ds", os.time() - State.SessionStart), inline = true },
        }
    )
    State.ParryCount = 0
end

-- ======================
-- PARRY INPUT
-- ======================
local function FireParryInput()
    if typeof(mouse1click) == "function" then
        task.spawn(mouse1click)
        return "mouse1click"
    end

    if VirtualInputManager then
        local holdTime = rng:NextNumber(Config.KeyHoldMin, Config.KeyHoldMax)
        task.spawn(function()
            VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.F, false, game)
            task.wait(holdTime)
            if not State.Destroyed then
                VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.F, false, game)
            end
        end)
        return "VirtualInputManager"
    end

    if typeof(keypress) == "function" and typeof(keyrelease) == "function" then
        local holdTime = rng:NextNumber(Config.KeyHoldMin, Config.KeyHoldMax)
        task.spawn(function()
            keypress(0x46)
            task.wait(holdTime)
            if not State.Destroyed then
                keyrelease(0x46)
            end
        end)
        return "keypress F"
    end

    return "None"
end

-- ======================
-- BALL & CHARACTER TRACKING
-- ======================
local function DisconnectBallListeners()
    if State.TargetConn then
        State.TargetConn:Disconnect()
        State.TargetConn = nil
    end
    if State.BallRemovedConn then
        State.BallRemovedConn:Disconnect()
        State.BallRemovedConn = nil
    end
end

local function BindBall(ball)
    DisconnectBallListeners()
    State.CachedBall = ball
    ClearParryLockout()
    ResetKinematics()

    if not ball or State.Destroyed then
        return
    end

    State.TargetConn = ball:GetAttributeChangedSignal("target"):Connect(function()
        if not State.Destroyed then
            ClearParryLockout()
        end
    end)

    State.BallRemovedConn = ball.AncestryChanged:Connect(function(_, parent)
        if not parent and State.CachedBall == ball then
            State.CachedBall = nil
            DisconnectBallListeners()
            ClearParryLockout()
            ResetKinematics()
        end
    end)
end

local function RefreshBall()
    if State.Destroyed then
        return nil
    end
    local ball = FindActiveBall()
    if ball ~= State.CachedBall then
        BindBall(ball)
    end
    return State.CachedBall
end

local function OnCharacterAdded(character)
    if State.Destroyed then
        return
    end
    ClearParryLockout()
    ResetKinematics()

    if State.DiedConn then
        State.DiedConn:Disconnect()
        State.DiedConn = nil
    end

    local humanoid = character:WaitForChild("Humanoid", 8)
    if humanoid and not State.Destroyed then
        State.DiedConn = humanoid.Died:Connect(function()
            if not State.Destroyed then
                LogDeath()
            end
        end)
    end
end

if LocalPlayer.Character then
    OnCharacterAdded(LocalPlayer.Character)
end
table.insert(State.Connections, LocalPlayer.CharacterAdded:Connect(OnCharacterAdded))

table.insert(State.Connections, UserInputService.InputBegan:Connect(function(input, gameProcessed)
    if State.Destroyed or gameProcessed then
        return
    end
    if input.KeyCode == Config.ToggleKey then
        State.Enabled = not State.Enabled
        Notify("Status", State.Enabled and "ON" or "OFF")
        LogToggle(State.Enabled)
    end
end))

task.spawn(function()
    local ballsFolder = workspace:WaitForChild("Balls", 10)
    if not ballsFolder or State.Destroyed then
        return
    end

    table.insert(State.Connections, ballsFolder.ChildAdded:Connect(RefreshBall))
    table.insert(State.Connections, ballsFolder.ChildRemoved:Connect(RefreshBall))
    RefreshBall()
end)

-- ======================
-- MAIN LOOP
-- ======================
table.insert(State.Connections, RunService.Heartbeat:Connect(function(dt)
    if State.Destroyed or not State.Enabled then
        return
    end

    local ball = (State.CachedBall and State.CachedBall.Parent) and State.CachedBall or RefreshBall()
    if not ball or not ball:IsDescendantOf(workspace) then
        ResetKinematics()
        return
    end

    local zoomies = ball:FindFirstChild("zoomies")
    local velocity = (zoomies and zoomies:IsA("LinearVelocity") and IsValidVector(zoomies.VectorVelocity))
        and zoomies.VectorVelocity
        or ball.AssemblyLinearVelocity

    if not IsValidVector(velocity) then
        return
    end

    local speed = velocity.Magnitude
    local ballDir = velocity.Unit

    -- Update smoothed curvature (turn rate) & acceleration even before target switches to us
    if dt > 0.0001 and dt < 0.25 then
        if State.LastBallDir then
            local dot = math.clamp(State.LastBallDir:Dot(ballDir), -1, 1)
            local angleDelta = math.acos(dot)
            local instantTurnRate = angleDelta / dt
            State.SmoothedTurnRate = (State.SmoothedTurnRate * 0.65) + (instantTurnRate * 0.35)
        end

        if State.LastBallSpeed then
            local instantAccel = (speed - State.LastBallSpeed) / dt
            State.SmoothedAccel = (State.SmoothedAccel * 0.7) + (instantAccel * 0.3)
        end
    end
    State.LastBallDir = ballDir
    State.LastBallSpeed = speed

    -- Only parry when we are the active target and not currently in lockout
    if State.IsParried or ball:GetAttribute("target") ~= LocalPlayer.Name then
        return
    end

    local character = LocalPlayer.Character
    local hrp = character and character:FindFirstChild("HumanoidRootPart")
    local humanoid = character and character:FindFirstChildOfClass("Humanoid")
    if not hrp or not humanoid or humanoid.Health <= 0 then
        return
    end

    local toBall = ball.Position - hrp.Position
    local distance = toBall.Magnitude
    if distance <= 0.05 then
        return
    end

    local toBallDir = toBall / distance
    local playerVel = hrp.AssemblyLinearVelocity
    local relativeVel = velocity - playerVel
    -- Positive closingSpeed means the ball is getting closer to the player
    local closingSpeed = -toBallDir:Dot(relativeVel)
    local inboundDot = toBallDir:Dot(ballDir)
    local ping = GetPingSeconds()

    local isCurving = State.SmoothedTurnRate >= Config.CurveTurnRateThreshold

    -- 1. Close-range clash mode (handles rapid back-and-forth exchanges)
    if distance <= Config.CloseClashDistance then
        if inboundDot < 0.15 or closingSpeed >= Config.CloseClashMinClosingSpeed then
            local eta = distance / math.max(speed, closingSpeed, 1)
            SetParryLockout(Config.CloseClashLockout)
            local method = FireParryInput()
            LogParry(distance, speed, eta, method .. " [Close Clash]")
            return
        end
    end

    -- 2. Curve-aware trajectory & closest-approach check for mid/far range
    local allowedInboundDot = isCurving and Config.CurveInboundDotThreshold or Config.BaseInboundDotThreshold
    if inboundDot > allowedInboundDot then
        return
    end

    -- Project closest approach along the current velocity ray
    local forwardProj = math.max(0, -toBall:Dot(ballDir))
    local closestOffset = (toBall + ballDir * forwardProj).Magnitude
    local maxRadius = Config.MaxMissRadius + (isCurving and 8.0 or 0)
    if closestOffset > maxRadius and not isCurving then
        return
    end

    local effectiveSpeed = math.max(speed * 0.75, closingSpeed)
    local timeToReach = ComputeTimeToImpact(distance, effectiveSpeed, State.SmoothedAccel)

    local dynamicBase = Config.BaseReactionWindow
    if distance > Config.FarDistanceThreshold then
        dynamicBase *= Config.FarWindowMultiplier
    end
    if isCurving then
        dynamicBase += Config.CurveWindowBonus
    end

    local rawWindow = dynamicBase
        + (ping * Config.PingScalar)
        + (speed * Config.SpeedScalingFactor)
        + Jitter(Config.TimingJitterSeconds)

    local triggerWindow = math.clamp(rawWindow, Config.MinTriggerWindow, Config.MaxTriggerWindow)

    if timeToReach <= triggerWindow then
        local lockoutDelay = math.clamp(
            (timeToReach * 0.24) + Jitter(Config.TimingJitterSeconds * 0.4),
            Config.MinLockout,
            Config.MaxLockout
        )
        SetParryLockout(lockoutDelay)
        local method = FireParryInput()
        local tag = isCurving and "[Curve]" or (distance > Config.FarDistanceThreshold and "[Far]" or "[Mid]")
        LogParry(distance, speed, timeToReach, method .. " " .. tag)
    end
end))
