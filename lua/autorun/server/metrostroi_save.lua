-- Metrostroi: save / load server state
--   * all trains (cars, coupling, positions, skins/numbers, system states)
--   * track switch positions
--   * map doors and gates (depot gates etc.): open / closed
--   * player positions (and train seats) by SteamID
--
-- Commands (server console, or admins in game):
--   ms_save [name]     save state (default name: "manual")
--   ms_load [name]     remove current trains and load state (default: autosave of current map)
--   ms_saves           list saves
-- Autosave every ms_autosave_interval seconds and on server shutdown (to "autosave_<map>").
-- After a map cleanup the Metrostroi signalling is reloaded (cleanup removes it).
-- On server start the autosave of the current map is loaded automatically.

if not SERVER then return end

local DIR = "metrostroi_saves"
file.CreateDir(DIR)

local cv_interval = CreateConVar("ms_autosave_interval", "900", FCVAR_ARCHIVE, "Metrostroi autosave interval, seconds (0 = off)")
local cv_autoload = CreateConVar("ms_autoload", "1", FCVAR_ARCHIVE, "Load the autosave on server start")

local function AutoName() return "autosave_" .. game.GetMap() end
local function Log(...) MsgC(Color(120, 200, 255), "[MS Save] ", color_white, string.format(...), "\n") end

local loading = false
local loadDone = false
local playerRecords = {} -- [steamid64] = {pos, ang, car = Entity|nil, seat = key|nil}

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------
local function IsTrain(ent)
    return IsValid(ent) and ent:GetClass():sub(1, 12) == "gmod_subway_" and ent.Systems ~= nil and ent.FrontBogey ~= nil
end

local function GetTrains()
    local list = {}
    for _, ent in ipairs(ents.GetAll()) do
        if IsTrain(ent) then list[#list + 1] = ent end
    end
    return list
end

local function SkipKey(k)
    return k == "Name"
end

-- Fields that hold CurTime() timestamps: saved as "seconds ago" and shifted on load
local function IsTimeKey(k)
    local l = k:lower()
    return l:find("time") or l:find("timer") or l:find("wait")
end

local function IsNumArray(t)
    local n = #t
    if n == 0 then return false end
    for i = 1, n do if type(t[i]) ~= "number" and type(t[i]) ~= "boolean" then return false end end
    for k in pairs(t) do if type(k) ~= "number" then return false end end
    return true
end

-- Primitive fields of a system (numbers, booleans, numeric arrays)
-- only (optional): the set of field names to take, instead of all
local function DumpSystem(sys, only)
    local out = {}
    for k, v in pairs(sys) do
        if type(k) == "string" and not SkipKey(k) and (not only or only[k]) then
            local tv = type(v)
            if tv == "number" and IsTimeKey(k) then
                out[k] = { ago = CurTime() - v }
            elseif tv == "number" or tv == "boolean" then
                out[k] = v
            elseif tv == "table" and IsNumArray(v) then
                out[k] = table.Copy(v)
            end
        end
    end
    return out
end

local function RestoreSystem(sys, data)
    for k, v in pairs(data) do
        local cur = sys[k]
        if type(v) == "table" and v.ago then
            -- Timestamp: keep the same elapsed time. If the fresh system already has a
            -- number here it is a configured value (duration), leave it alone.
            if type(cur) ~= "number" then sys[k] = CurTime() - v.ago end
        elseif type(v) == "table" then
            if type(cur) == "table" then
                for i, x in ipairs(v) do cur[i] = x end
            end
        elseif type(cur) == type(v) or cur == nil then
            sys[k] = v
        end
    end
    if sys.Value ~= nil and sys.TargetValue ~= nil then sys.TargetValue = sys.Value end
end

-- Raw snapshot of a system's primitive fields, to roll back a system that breaks
local function Snapshot(sys)
    local s = {}
    for k, v in pairs(sys) do
        local tv = type(v)
        if tv == "number" or tv == "boolean" or tv == "string" then s[k] = v
        elseif tv == "table" and IsNumArray(v) then s[k] = table.Copy(v) end
    end
    return s
end

local function Rollback(sys, snap, restored)
    for k in pairs(restored) do
        if snap[k] == nil and type(sys[k]) ~= "table" then sys[k] = nil end
    end
    for k, v in pairs(snap) do
        if type(v) == "table" and type(sys[k]) == "table" then
            for i, x in ipairs(v) do sys[k][i] = x end
        else
            sys[k] = v
        end
    end
end

-- Restore a system and test-run it once; roll back on error
local function SafeRestoreSystem(ent, sname, sys, data)
    local snap = Snapshot(sys)
    RestoreSystem(sys, data)
    if type(sys.Think) ~= "function" then return true end
    local orig = sys.Think
    local ok, err = pcall(orig, sys, 0.01, 1)
    if not ok then
        Rollback(sys, snap, data)
        Log("System %s of %s could not be restored (%s), reset to default", sname, ent:GetClass(), tostring(err))
        return false
    end
    -- Guard the system for a while: some errors only appear once power is applied
    local guard
    guard = function(self, ...)
        local ok2, err2 = pcall(orig, self, ...)
        if not ok2 then
            sys.Think = orig
            Rollback(sys, snap, data)
            Log("System %s of %s failed after load (%s), reset to default", sname, ent:GetClass(), tostring(err2))
        end
    end
    sys.Think = guard
    timer.Simple(60, function() if sys.Think == guard then sys.Think = orig end end)
    return true
end

-- Systems that are pure physics / derived values: restoring them into a train that now
-- stands still causes current spikes (BV trips, RP lamp). They start from defaults.
local NO_RESTORE = {
    Electric = true, Engines = true, TR = true, Panel = true,
    RheostatController = true, PositionSwitch = true,
}

local NW2_TYPES = { Int = true, Float = true, Bool = true, String = true }

local function DumpNW2(ent)
    local out = {}
    if not ent.GetNW2VarTable then return out end
    for k, v in pairs(ent:GetNW2VarTable() or {}) do
        if type(v) == "table" and NW2_TYPES[v.type] then
            out[#out + 1] = { k = k, t = v.type, v = v.value }
        end
    end
    return out
end

local function RestoreNW2(ent, list)
    for _, e in ipairs(list or {}) do
        local f = ent["SetNW2" .. e.t]
        if f then f(ent, e.k, e.v) end
    end
end

-- Train-level door/flag fields worth keeping (cab doors etc.)
-- (KVWrenchMode: the reverser wrench in the controller, 0 none / 1 reverser / 2 KRU)
local TRAIN_FIELDS = { "RearDoor", "PassengerDoor", "CabinDoor", "OtsekDoor1", "OtsekDoor2",
    "FrontAutoCouple", "RearAutoCouple", "WagonNumber", "CustomSettings", "Dot5", "KVWrenchMode" }

--------------------------------------------------------------------------------
-- Turbostroi: the train's systems run in its own thread. The train entity keeps
-- copies of them that only receive their outputs: writing the saved state into
-- those copies changed nothing in the simulation (half-started trains that did
-- not move; the client, fed by the thread, showed no reverser, no headlights,
-- batteries off). Into the thread the only way is a system's inputs: the saved
-- state goes in as a driver would set it.
--------------------------------------------------------------------------------
local function Accelerated(ent, sys)
    return Turbostroi ~= nil and not ent.DontAccelerateSimulation and not sys.DontAccelerateSimulation
end

-- For the save: with Turbostroi only the outputs of the server's copy are the
-- train's real state, every other field keeps its initial value. Those were
-- saved too, and a load without Turbostroi wrote them into the train.
local function RealFields(ent, sys)
    if not Accelerated(ent, sys) then return nil end   -- simulated here: all of them
    local set = {}
    for _, name in pairs(sys.OutputsList or {}) do set[name] = true end
    return set
end

local function HasInput(sys, name)
    if type(sys.Inputs) ~= "function" then return false end
    local ok, list = pcall(sys.Inputs, sys)
    if not ok or type(list) ~= "table" then return false end
    for _, n in ipairs(list) do if n == name then return true end end
    return false
end

-- The reverser wrench first: the controller ignores the reverser without it
local function ReplayWrench(ent, c)
    local mode = c.fields and c.fields.KVWrenchMode
    local kv = c.systems and c.systems.KV
    -- saves made before the wrench was kept: a reverser out of 0 means it was in
    if mode == nil and kv and type(kv.ReverserPosition) == "number" and kv.ReverserPosition ~= 0 then mode = 1 end
    if mode == nil then return end
    ent.KVWrenchMode = mode
    if ent.KV and HasInput(ent.KV, "Enabled") then ent.KV:TriggerInput("Enabled", mode == 1 and 1 or 0) end
    if ent.KRU and HasInput(ent.KRU, "Enabled") then ent.KRU:TriggerInput("Enabled", mode == 2 and 1 or 0) end
    -- the wrench decides, not the saved copies of the switch: saves made with
    -- Turbostroi before 2026-12-17 hold its initial value there
    if mode <= 2 then
        for _, name in ipairs({ "KV", "KRU" }) do
            local d = c.systems and c.systems[name]
            if d then d.Enabled = nil end
        end
    end
end

-- One system's saved state through its inputs: the controller, the driver's
-- brake valve, the KRU, relays and switches. Returns how many inputs it sent.
local function ReplaySystem(sys, d)
    if HasInput(sys, "ReverserSet") then
        local n = 0
        if type(d.ReverserPosition) == "number" then sys:TriggerInput("ReverserSet", d.ReverserPosition) n = n + 1 end
        if type(d.ControllerPosition) == "number" then sys:TriggerInput("ControllerSet", d.ControllerPosition) n = n + 1 end
        return n
    end
    if HasInput(sys, "BrakeSet") and type(d.DriverValvePosition) == "number" then
        sys:TriggerInput("BrakeSet", d.DriverValvePosition)
        return 1
    end
    if HasInput(sys, "Set") then
        local want, cur
        if type(d.Value) == "number" then want, cur = d.Value, sys.Value
        elseif type(d.Position) == "number" then want, cur = d.Position, sys.Position end
        -- only what differs from the fresh train (no needless relay clicks)
        if want ~= nil and want ~= cur then sys:TriggerInput("Set", want) return 1 end
    end
    return 0
end

-- Map doors and gates (depot gates, cabin doors of the map, ...): open or closed.
-- Map entities, so a stable MapCreationID. Switch blades are saved separately;
-- "doors" a map uses as logic state (names with "logic") are left alone.
local DOOR_CLASSES = { func_door = true, func_door_rotating = true, prop_door_rotating = true }

local function IsBlade(d)
    local n = d:GetName()
    return n:find("switch") or n:find("swh") or n:find("swit")
end

local function IsMapDoor(d)
    if not DOOR_CLASSES[d:GetClass()] or IsBlade(d) then return false end
    if d:GetName():lower():find("logic") then return false end
    local id = d:MapCreationID()
    return id and id >= 0
end

-- open (or opening) now?
local function DoorOpen(d)
    local st = d:GetSaveTable()
    if d:GetClass() == "prop_door_rotating" then
        local s = st.m_eDoorState or 0          -- 0 closed, 1 opening, 2 open, 3 closing
        return s == 1 or s == 2
    end
    local s = st.m_toggle_state or 1            -- 0 at top (open), 1 at bottom (closed), 2 going up, 3 going down
    return s == 0 or s == 2
end

local function PartTransform(e)
    if not IsValid(e) then return nil end
    return { p = e:GetPos(), a = e:GetAngles() }
end

local function SetPart(e, t)
    if not IsValid(e) or not t then return end
    e:SetPos(t.p); e:SetAngles(t.a)
    local phys = e:GetPhysicsObject()
    if IsValid(phys) then phys:SetVelocity(Vector()); phys:SetAngleVelocity(Vector()) end
end

local function FindSeat(veh)
    if not IsValid(veh) then return end
    for _, car in ipairs(GetTrains()) do
        for k, v in pairs(car:GetTable()) do
            if v == veh and type(k) == "string" then return car, k end
        end
    end
end

local function RecordPlayer(ply)
    local rec = { pos = ply:GetPos(), ang = ply:EyeAngles() }
    if ply:InVehicle() then
        local car, key = FindSeat(ply:GetVehicle())
        if car then rec.car, rec.seat = car, key end
    end
    playerRecords[ply:SteamID64()] = rec
end

--------------------------------------------------------------------------------
-- Save
--------------------------------------------------------------------------------
local function Save(name)
    name = (name and name ~= "") and name or "manual"
    local trains = GetTrains()
    local index = {}
    for i, car in ipairs(trains) do index[car] = i end

    local data = { map = game.GetMap(), time = os.time(), cars = {}, couples = {}, blades = {}, switches = {}, players = {} }

    for i, car in ipairs(trains) do
        local c = {
            class = car:GetClass(),
            body = PartTransform(car),
            fb = PartTransform(car.FrontBogey), rb = PartTransform(car.RearBogey),
            fc = PartTransform(car.FrontCouple), rc = PartTransform(car.RearCouple),
            nw2 = DumpNW2(car),
            systems = {},
            fields = {},
            plombs = car.Plombs and table.Copy(car.Plombs) or nil,
            owner = IsValid(car.Owner) and car.Owner:IsPlayer() and car.Owner:SteamID64() or car.MSOwnerSID,
        }
        for sname, sys in pairs(car.Systems) do c.systems[sname] = DumpSystem(sys, RealFields(car, sys)) end
        for _, f in ipairs(TRAIN_FIELDS) do
            local v = car[f]
            if type(v) == "number" or type(v) == "boolean" then c.fields[f] = v end
        end
        data.cars[i] = c

        -- Coupling links (recorded once per pair)
        for _, side in ipairs({ "Front", "Rear" }) do
            local cp = car[side .. "Couple"]
            if IsValid(cp) and IsValid(cp.CoupledEnt) then
                local other = cp.CoupledEnt
                local ocar = other:GetNW2Entity("TrainEntity")
                local j = index[ocar]
                if j and j > i then
                    local oside = ocar.FrontCouple == other and "Front" or "Rear"
                    data.couples[#data.couples + 1] = { i, side, j, oside }
                end
            end
        end
    end

    -- Track switch blades (map entities: stable MapCreationID)
    for _, d in ipairs(ents.FindByClass("prop_door_rotating")) do
        if d:GetName():find("switch") or d:GetName():find("swh") or d:GetName():find("swit") then
            local id = d:MapCreationID()
            if id and id >= 0 then
                data.blades[#data.blades + 1] = { id = id, s = d:GetSaveTable().m_eDoorState or 0 }
            end
        end
    end
    -- Map doors and gates
    data.doors = {}
    for _, d in ipairs(ents.GetAll()) do
        if IsMapDoor(d) then data.doors[#data.doors + 1] = { id = d:MapCreationID(), open = DoorOpen(d) } end
    end
    -- Metrostroi switch logic
    for _, sw in ipairs(ents.FindByClass("gmod_track_switch")) do
        data.switches[#data.switches + 1] = {
            p = sw:GetPos(), alt = sw.AlternateTrack == true,
            locked = sw.LockedSignal, nochange = sw.NotChangePos == true,
        }
    end

    -- Players: online players now, plus remembered offline ones
    for _, ply in ipairs(player.GetHumans()) do RecordPlayer(ply) end
    -- A list, not a map by SteamID64: JSONToTable turns number-like keys into numbers
    -- and a 17-digit SteamID64 does not survive as a double (lookup never matched).
    for sid, rec in pairs(playerRecords) do
        local r = { sid = tostring(sid), pos = rec.pos, ang = rec.ang }
        if IsValid(rec.car) and index[rec.car] then r.car, r.seat = index[rec.car], rec.seat end
        data.players[#data.players + 1] = r
    end

    -- Other addons can store their own state with the save:
    --   hook.Add("MetrostroiSave_Save", id, function(ext, cars, index) ext.myaddon = {...} end)
    -- cars = saved cars in order, index[car] = its number in the save (use numbers, not entities)
    data.ext = {}
    local ok, err = pcall(hook.Run, "MetrostroiSave_Save", data.ext, trains, index)
    if not ok then Log("An addon failed to save its state: %s", tostring(err)) end

    file.Write(DIR .. "/" .. name .. ".txt", util.TableToJSON(data))
    Log("Saved '%s': %d cars, %d couplings, %d players", name, #data.cars, #data.couples, table.Count(data.players))
    return true
end

--------------------------------------------------------------------------------
-- Load
--------------------------------------------------------------------------------
-- Put the player where the save had him. Returns true if there was a record for him.
local function ApplyPlayer(ply)
    if not IsValid(ply) or not ply:Alive() then return false end
    local rec = playerRecords[ply:SteamID64()]
    if not rec then return false end
    playerRecords[ply:SteamID64()] = nil   -- once; from now on he is recorded live again
    if ply:InVehicle() then ply:ExitVehicle() end
    local seat = IsValid(rec.car) and rec.seat and rec.car[rec.seat]
    if IsValid(seat) and seat:IsVehicle() and not IsValid(seat:GetDriver()) then
        ply:EnterVehicle(seat)
    elseif rec.pos then
        ply:SetPos(rec.pos)
        ply:SetVelocity(-ply:GetVelocity())
        if rec.ang then ply:SetEyeAngles(rec.ang) end
    end
    Log("Restored %s %s", ply:Nick(), IsValid(seat) and ("in " .. rec.seat) or "at saved position")
    return true
end

local function Load(name)
    name = (name and name ~= "") and name or AutoName()
    local raw = file.Read(DIR .. "/" .. name .. ".txt", "DATA")
    if not raw then Log("No save '%s'", name) return false end
    local data = util.JSONToTable(raw)
    if not data then Log("Save '%s' is corrupted", name) return false end
    if data.map ~= game.GetMap() then
        Log("Save '%s' is for map %s, current map is %s", name, tostring(data.map), game.GetMap())
        return false
    end

    loading, loadDone = true, false
    for _, car in ipairs(GetTrains()) do SafeRemoveEntity(car) end

    -- 1) Spawn cars and place body, bogeys and couplers
    local cars = {}
    for i, c in ipairs(data.cars or {}) do
        local ent = ents.Create(c.class)
        if IsValid(ent) then
            ent:SetPos(c.body.p); ent:SetAngles(c.body.a)
            ent:Spawn()
            ent:Activate()
            -- Place the car and let Metrostroi put it on the rails below it, like the spawner:
            -- body at the saved spot, bogeys/couplers at their default offsets (the rerailer
            -- computes the body height from where the bogeys are), then RerailTrain.
            local function TryRerail()
                if not IsValid(ent) then return true end
                SetPart(ent, c.body)
                for _, part in ipairs({ ent.FrontBogey, ent.RearBogey, ent.FrontCouple, ent.RearCouple }) do
                    if IsValid(part) and part.SpawnPos then
                        part:SetPos(ent:LocalToWorld(part.SpawnPos))
                        if part.SpawnAng then part:SetAngles(ent:LocalToWorldAngles(part.SpawnAng)) end
                    end
                end
                return Metrostroi.RerailTrain and Metrostroi.RerailTrain(ent)
            end
            if not TryRerail() then
                -- Retry once a moment later (right after map start the car may not be ready)
                timer.Simple(0.5, function()
                    if not TryRerail() and IsValid(ent) then
                        Log("Rerail failed for car %d (%s), using saved positions", i, c.class)
                        SetPart(ent, c.body)
                        SetPart(ent.FrontBogey, c.fb); SetPart(ent.RearBogey, c.rb)
                        SetPart(ent.FrontCouple, c.fc); SetPart(ent.RearCouple, c.rc)
                    end
                end)
            end
            -- Owner (needed for rerail and other owner-only actions)
            ent.MSOwnerSID = c.owner
            if c.owner then
                local owner = player.GetBySteamID64(c.owner)
                if IsValid(owner) then ent.Owner = owner end
            end
            -- Hold the train in place until systems are restored
            ent.IgnoreEngine = true
            for _, b in ipairs({ ent.FrontBogey, ent.RearBogey }) do
                if IsValid(b) then b.BrakeCylinderPressure = 3; b.MotorPower = 0; b.PneumaticBrakeForce = 50000 end
            end
            cars[i] = ent
        else
            Log("Can't create %s (addon missing?)", tostring(c.class))
        end
    end

    -- 2) Couple (after the rerailer has released the cars, ~1-1.5 s)
    timer.Simple(2.5, function()
        for _, l in ipairs(data.couples or {}) do
            local a, b = cars[l[1]], cars[l[3]]
            if IsValid(a) and IsValid(b) then
                local ca, cb = a[l[2] .. "Couple"], b[l[4] .. "Couple"]
                if IsValid(ca) and IsValid(cb) and not ca.CoupledEnt and not cb.CoupledEnt then
                    ca:Couple(cb)
                end
            end
        end
    end)

    -- 3) Restore skins, numbers and system states (after the trains' first think)
    timer.Simple(3.5, function()
        for i, c in pairs(data.cars or {}) do
            local ent = cars[i]
            if IsValid(ent) then
                -- TrainSpawnerUpdate turns spawner *choices* into final looks (ARS panel,
                -- KV, BPSN...), seeded by the wagon number. Our NW2 values are already
                -- final, so: restore number/flags, let it run (server-side config),
                -- then write the saved final values back over whatever it changed.
                for f, v in pairs(c.fields or {}) do ent[f] = v end
                RestoreNW2(ent, c.nw2)
                if ent.TrainSpawnerUpdate then pcall(ent.TrainSpawnerUpdate, ent) end
                RestoreNW2(ent, c.nw2)
                if ent.UpdateTextures then pcall(ent.UpdateTextures, ent) end
                for f, v in pairs(c.fields or {}) do ent[f] = v end
                ReplayWrench(ent, c)
                local sent = 0
                for sname, sdata in pairs(c.systems or {}) do
                    local sys = ent.Systems[sname]
                    if sys and not NO_RESTORE[sname] then
                        if Accelerated(ent, sys) then
                            local ok, n = pcall(ReplaySystem, sys, sdata)
                            if ok then sent = sent + n
                            else Log("System %s of %s: %s", sname, ent:GetClass(), tostring(n)) end
                        else
                            SafeRestoreSystem(ent, sname, sys, sdata)
                        end
                    end
                end
                if sent > 0 then Log("Car %d (%s): %d system inputs sent to Turbostroi", i, ent:GetClass(), sent) end
                if c.plombs then
                    ent.Plombs = c.plombs
                    ent.Plombs.Init = nil
                end
            end
        end
    end)

    -- 4) Release the trains, restore switches and players
    timer.Simple(5.5, function()
        for _, ent in pairs(cars) do if IsValid(ent) then ent.IgnoreEngine = false end end

        local byId = {}
        for _, b in ipairs(data.blades or {}) do byId[b.id] = b.s end
        for _, d in ipairs(ents.FindByClass("prop_door_rotating")) do
            local s = byId[d:MapCreationID()]
            if s ~= nil then d:Fire((s == 1 or s == 2) and "Open" or "Close", "", 0) end
        end
        -- map doors and gates: only those not already in the saved state (no
        -- needless sounds / outputs of the map's logic)
        local doorOpen, moved = {}, 0
        for _, dd in ipairs(data.doors or {}) do doorOpen[dd.id] = dd.open end
        for _, d in ipairs(ents.GetAll()) do
            if IsMapDoor(d) then
                local want = doorOpen[d:MapCreationID()]
                if want ~= nil and want ~= DoorOpen(d) then
                    d:Fire(want and "Open" or "Close", "", 0)
                    moved = moved + 1
                end
            end
        end
        if moved > 0 then Log("Doors / gates restored: %d", moved) end
        for _, saved in ipairs(data.switches or {}) do
            for _, sw in ipairs(ents.FindInSphere(saved.p, 16)) do
                if sw:GetClass() == "gmod_track_switch" then
                    sw.NotChangePos = saved.nochange
                    sw.LockedSignal = saved.locked
                    if not saved.nochange then sw:SendSignal(saved.alt and "alt" or "main", sw:GetChannel()) end
                end
            end
        end

        playerRecords = {}
        for k, r in pairs(data.players or {}) do
            -- new saves: a list with r.sid; old ones: a map whose keys lost precision (unusable)
            local sid = r.sid or (type(k) == "string" and k or nil)
            if sid then playerRecords[sid] = { pos = r.pos, ang = r.ang, car = r.car and cars[r.car] or nil, seat = r.seat } end
        end
        loading, loadDone = false, true
        for _, ply in ipairs(player.GetHumans()) do
            if not ply.MSRestored and ApplyPlayer(ply) then ply.MSRestored = true end
        end
        -- Trains are coupled and running again: let other addons restore their state
        --   hook.Add("MetrostroiSave_Load", id, function(ext, cars, savedAt) ... end)
        -- cars[n] = the new entity of car number n; savedAt = os.time() of the save
        local ok, err = pcall(hook.Run, "MetrostroiSave_Load", data.ext or {}, cars, data.time)
        if not ok then Log("An addon failed to restore its state: %s", tostring(err)) end
        Log("Loaded '%s': %d cars", name, table.Count(cars))
    end)
    return true
end

--------------------------------------------------------------------------------
-- Commands
--------------------------------------------------------------------------------
local function Allowed(ply) return not IsValid(ply) or ply:IsAdmin() end
local function Reply(ply, msg) if IsValid(ply) then ply:ChatPrint("[MS Save] " .. msg) end Log("%s", msg) end

concommand.Add("ms_save", function(ply, _, args)
    if not Allowed(ply) then return end
    if loading then Reply(ply, "Loading in progress, try later") return end
    Save(args[1])
    Reply(ply, "Saved " .. (args[1] or "manual"))
end)

concommand.Add("ms_load", function(ply, _, args)
    if not Allowed(ply) then return end
    if loading then Reply(ply, "Loading already in progress") return end
    for _, p in ipairs(player.GetHumans()) do p.MSRestored = false end
    if not Load(args[1]) then Reply(ply, "Load failed, see server console") end
end)

concommand.Add("ms_saves", function(ply)
    if not Allowed(ply) then return end
    local files = file.Find(DIR .. "/*.txt", "DATA", "datedesc")
    for _, f in ipairs(files) do
        Reply(ply, f:gsub("%.txt$", "") .. "  " .. os.date("%Y-%m-%d %H:%M", file.Time(DIR .. "/" .. f, "DATA")))
    end
    if #files == 0 then Reply(ply, "No saves") end
end)

--------------------------------------------------------------------------------
-- Hooks: players, autosave, autoload
--------------------------------------------------------------------------------
hook.Add("PlayerDisconnected", "MetrostroiSave", function(ply)
    if not loading then RecordPlayer(ply) end
end)

-- Give loaded cars back to their owner when he (re)joins
hook.Add("PlayerInitialSpawn", "MetrostroiSaveOwner", function(ply)
    local sid = ply:SteamID64()
    for _, car in ipairs(GetTrains()) do
        if car.MSOwnerSID == sid and not IsValid(car.Owner) then car.Owner = ply end
    end
end)

hook.Add("PlayerSpawn", "MetrostroiSave", function(ply)
    if ply.MSRestored or ply:IsBot() then return end
    local tries = 0
    local id = "MSRestore" .. ply:EntIndex()
    timer.Create(id, 1, 60, function()
        tries = tries + 1
        if not IsValid(ply) then timer.Remove(id) return end
        if loading then return end -- wait until trains are loaded
        -- Nothing for him yet: the autoload may not have started (it waits 10 s after
        -- map start). Keep trying; the load itself also places everyone not yet placed.
        if ApplyPlayer(ply) then
            ply.MSRestored = true
            timer.Remove(id)
        end
    end)
end)

-- Map cleanup (admin "Clean up map") removes Metrostroi's signals, signs and switches
-- too: they are spawned from its data file, not by the map, and Metrostroi does not
-- put them back. Do it: same as the metrostroi_load command.
local signalsBeforeCleanup = 0
hook.Add("PreCleanupMap", "MetrostroiSave_Signals", function()
    signalsBeforeCleanup = #ents.FindByClass("gmod_track_signal")
end)
hook.Add("PostCleanupMap", "MetrostroiSave_Signals", function()
    if signalsBeforeCleanup == 0 then return end
    timer.Simple(1, function()
        if #ents.FindByClass("gmod_track_signal") > 0 then return end
        Log("Map cleanup removed the signalling (%d signals), reloading it", signalsBeforeCleanup)
        game.ConsoleCommand("metrostroi_load\n")
    end)
end)

local function StartAutosaveTimer()
    timer.Create("MetrostroiAutosave", math.max(cv_interval:GetFloat(), 30), 0, function()
        if cv_interval:GetFloat() <= 0 or loading then return end
        Save(AutoName())
    end)
end
cvars.AddChangeCallback("ms_autosave_interval", StartAutosaveTimer, "MetrostroiSave")

hook.Add("ShutDown", "MetrostroiSave", function()
    if not loading and #GetTrains() > 0 then Save(AutoName()) end
end)

hook.Add("InitPostEntity", "MetrostroiSave", function()
    StartAutosaveTimer()
    if not cv_autoload:GetBool() then return end
    -- Give Metrostroi time to build its rail network and switches
    timer.Simple(10, function()
        local raw = file.Read(DIR .. "/" .. AutoName() .. ".txt", "DATA")
        local data = raw and util.JSONToTable(raw)
        if data and data.map == game.GetMap() and #GetTrains() == 0 then
            Log("Autoloading autosave from %s", os.date("%Y-%m-%d %H:%M", data.time or 0))
            Load(AutoName())
        end
    end)
end)
