-- Taking backups and putting them back. This is the part that talks to
-- Daylight UI.
--
-- Daylight UI's promised API (API.md) has no calls for exporting or importing
-- a profile, so this file reaches into its own code, which can change in any
-- update. Everything it uses is listed in `parts` below and checked before
-- use: if a piece is missing the plugin says so once and stops taking
-- backups, and the ones already kept stay readable as export text.
--
--   DaylightUI.Profiles  Snapshot, Encode, Unpack, Decode, PREFIX, Names,
--                        Create, MAX_NAME, ShowText, Wrap, WINDOW_SPOTS;
--                        wrapped: Replace, ImportInto, UpdateFromPack,
--                        ResetPreset, Delete, Rename
--   DaylightUI.DB        Root, ActiveName
--   DaylightUI.Print
--
-- It only reads profiles and adds new ones: Daylight UI refuses a plugin
-- that replaces or deletes a saved profile. The wraps only listen.

local ADDON, ns = ...
local Store = ns.Store

local Backups = {}
ns.Backups = Backups

local DUI = _G.DaylightUI
local API = DUI and DUI.API
if not (API and API.major == 1 and type(DUI.RegisterPlugin) == "function") then
    ns.off = true
    return
end

local plugin = DUI:RegisterPlugin(ADDON, {
    needs = { 1, 22 },
    icon = "Interface\\AddOns\\" .. ADDON .. "\\icon.png",
    color = "ffffff", -- the icon carries its own colors; white leaves them as drawn
    short = "Backups",
    blurb = "A history of your profiles, to undo a bad import or a lost setting.",
})
if type(plugin) == "table" and plugin.off then
    ns.off = true
    return
end

local me = API.For(ADDON)
ns.me = me

Backups.FIRST_CHECK = 20  -- seconds after login before the first compare
Backups.TICK = 60         -- how often it looks whether a compare is due

local function say(text, ...)
    text = select("#", ...) > 0 and string.format(text, ...) or text
    if type(DUI.Print) == "function" then DUI.Print("Profile Backups: " .. text) else print("Profile Backups: " .. text) end
end
Backups.Say = say

-- Daylight UI's pieces, or nil when one this plugin needs is gone.
local told = false
local function parts()
    local P, DB = DUI.Profiles, DUI.DB
    local ok = type(P) == "table" and type(DB) == "table"
    if ok then
        for _, k in ipairs({ "Snapshot", "Encode", "Unpack", "Decode", "Names", "Create" }) do
            if type(P[k]) ~= "function" then ok = false end
        end
        for _, k in ipairs({ "Root", "ActiveName" }) do
            if type(DB[k]) ~= "function" then ok = false end
        end
        if type(P.PREFIX) ~= "string" then ok = false end
    end
    if not ok then
        if not told then
            told = true
            say("this version of Daylight UI changed how profiles are exported, so no new backups are taken. "
                .. "The ones you have can still be copied out as text. Update Profile Backups.")
        end
        return nil
    end
    return P, DB
end
Backups.Parts = parts

function Backups.Working() return parts() ~= nil end

local function saved()
    if not Store.sv or Store.sv ~= _G.DaylightProfileBackupsDB then
        _G.DaylightProfileBackupsDB = Store.Init(_G.DaylightProfileBackupsDB)
    end
    return Store.sv
end
Backups.Saved = saved

-- Seconds from UTC to local time, so a day's backups end at midnight here.
local function offset()
    local now = time()
    local ok, utc = pcall(function() return time(date("!*t", now)) end)
    return ok and type(utc) == "number" and (now - utc) or 0
end

local function refresh()
    local P = DUI.OptionsPanel
    if type(P) == "table" and type(P.Refresh) == "function" and (not P.IsShown or P.IsShown()) then
        pcall(P.Refresh)
    end
end
Backups.Refresh = refresh

-- An export as a table, for comparing only. A window's spot (the bags, the
-- bank) is worked out again at every export from the window's size at that
-- moment, so its center is left out: the point it hangs from says where it is.
local function forCompare(P, t)
    if type(t) ~= "table" or type(t.positions) ~= "table" then return t end
    for _, paths in pairs(type(P.WINDOW_SPOTS) == "table" and P.WINDOW_SPOTS or {}) do
        for _, key in pairs(paths) do
            local v = t.positions[key]
            if type(v) == "table" and type(v.ax) == "number" and type(v.ay) == "number" then
                v[1], v[2] = nil, nil
            end
        end
    end
    return t
end

-- An export text as a table (kept for the session), or nil if it can't be read.
local read = {}
local function tableOf(P, text)
    if type(text) ~= "string" then return nil end
    local t = read[text]
    if t == nil then
        t = forCompare(P, P.Unpack(text, P.PREFIX)) or false
        read[text] = t
    end
    return t or nil
end

-- One profile's export, ready for Store.Record, or nil when there's no such
-- profile or it couldn't be exported.
local function exportOf(P, DB, name)
    local data = DB.Root().profileData
    local p = type(data) == "table" and data[name]
    if type(p) ~= "table" or p.unsaved then return nil end
    local prev = tableOf(P, Store.Text(Store.Head(name)))
    local ok, snap = pcall(P.Snapshot, name)
    if not ok or type(snap) ~= "table" then return nil end
    -- The Edit Mode layout can't always be read (another character's own
    -- layout, or before the game hands its layouts over). Unreadable isn't
    -- gone: the last one known stays with the backup.
    if snap.layout == nil and prev and type(prev.layout) == "string" then snap.layout = prev.layout end
    local text = P.Encode(snap)
    if type(text) ~= "string" then return nil end
    -- Compared as read back from the text, the same way the kept export is.
    local now = forCompare(P, P.Unpack(text, P.PREFIX))
    if type(now) ~= "table" then return nil end
    return { name = name, text = text, now = now, prev = prev }
end

-- Takes a backup: every saved profile as it is now. why: "auto", "manual",
-- or what is about to happen to the profile `about`. Returns the backup, or
-- nil (an automatic one come too early, no profiles, or Daylight UI changed).
function Backups.Take(why, note, about)
    local P, DB = parts()
    if not P then return nil end
    local sv = saved()
    why = why or "auto"
    local at = time()
    if Store.Early(why, at) then return nil end
    local items = {}
    for _, name in ipairs(P.Names()) do
        local item = exportOf(P, DB, name)
        if item then items[#items + 1] = item end
    end
    local backup = Store.Record(why, at, items, note, about)
    if not backup then return nil end
    for _, item in ipairs(items) do
        if not backup.profiles[item.name].same then read[item.text] = item.now end
    end
    Store.PruneAll(at, offset())
    sv.lastCheck = at
    refresh()
    return backup
end

-- The schedule

local started = GetTime and GetTime() or 0

local function tick()
    if ns.off or not Store.sv then return end
    if not Store.Settings().auto then return end
    if InCombatLockdown and InCombatLockdown() then return end
    if GetTime and GetTime() - started < Backups.FIRST_CHECK then return end
    -- Due an hour (the finest step) after the last automatic backup; Take holds an early one back.
    Backups.Take("auto")
end

local frame = CreateFrame("Frame")
frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("PLAYER_LOGIN")
frame:SetScript("OnEvent", function(_, event, name)
    if event == "ADDON_LOADED" and name == ADDON then
        saved()
    elseif event == "PLAYER_LOGIN" then
        started = GetTime()
        local function run()
            local ok, err = pcall(tick)
            if not ok and not Backups.tickError then
                Backups.tickError = true
                say("a backup check failed: %s", tostring(err))
            end
        end
        C_Timer.After(Backups.FIRST_CHECK + 1, run)
        C_Timer.NewTicker(Backups.TICK, run)
    end
end)

-- Before Daylight UI changes a profile

-- What the function that's about to replace a profile is doing.
local reason

local function before(name, why)
    if not Store.sv or not Store.Settings().safety then return end
    pcall(Backups.Take, why, nil, name)
end

local function pack(...) return { n = select("#", ...), ... } end

local function wrapReason(P, fn, why)
    if type(P[fn]) ~= "function" then return end
    me.Wrap(P, fn, function(original, ...)
        local was = reason
        reason = why
        -- The reason is taken back even when Daylight UI's function errors.
        local out = pack(pcall(original, ...))
        reason = was
        if not out[1] then error(out[2], 0) end
        return unpack(out, 2, out.n)
    end)
end

local function hook()
    local P = parts()
    if not P or type(me.Wrap) ~= "function" then return end
    -- Arguments pass through whole: newer Daylight UIs take more than these.
    me.Wrap(P, "Replace", function(original, name, ...)
        before(name, reason or "change")
        return original(name, ...)
    end)
    wrapReason(P, "ImportInto", "import")
    wrapReason(P, "UpdateFromPack", "pack")
    wrapReason(P, "ResetPreset", "reset")
    if type(P.Delete) == "function" then
        me.Wrap(P, "Delete", function(original, name, ...)
            before(name, "delete")
            return original(name, ...)
        end)
    end
    if type(P.Rename) == "function" then
        me.Wrap(P, "Rename", function(original, old, new)
            local ok, why = original(old, new)
            if ok and Store.sv and type(new) == "string" then
                -- Daylight UI tidies the name; find what it became.
                local tidy = strtrim(new)
                local data = DUI.DB.Root().profileData
                if type(data) == "table" and data[tidy] and not data[old] then
                    Store.Rename(old, tidy)
                    refresh()
                end
            end
            return ok, why
        end)
    end
end
hook()

-- Putting a backup back

-- Daylight UI never lets a plugin replace or delete a saved profile (since
-- 2.8.6, API.md "Daylight UI's internals"), so a backup only ever comes back
-- as a new profile: the player switches to it, or deletes the old one, on the
-- Profiles page.

-- Whether a saved profile of that name is there now. A character that hasn't
-- finished the setup guide runs on an unsaved stand-in, which isn't one.
function Backups.Exists(name)
    local _, DB = parts()
    if not DB then return false end
    local data = DB.Root().profileData
    local p = type(data) == "table" and data[name]
    return type(p) == "table" and not p.unsaved
end

-- Whether the name is the stand-in's: making a profile under it would
-- replace the settings in use.
local function standIn(DB, name)
    local data = DB.Root().profileData
    for n, p in pairs(type(data) == "table" and data or {}) do
        if type(p) == "table" and p.unsaved and string.lower(n) == string.lower(name) then return true end
    end
    return false
end

-- One profile of a backup that has since been deleted, made again under its
-- own name. Returns its name, or nil and a reason.
function Backups.BringBack(name, backup)
    local P, DB = parts()
    if not P then return nil, "Daylight UI changed" end
    if Backups.Exists(name) then return nil, string.format("there's a profile called %s already", name) end
    if standIn(DB, name) then return nil, "finish Daylight UI's setup guide first" end
    local shared, why = P.Decode(Store.Text(backup.profiles[name]))
    if not shared then return nil, why or "the backup can't be read" end
    local made, whyNot = P.Create(name, shared)
    if not made then return nil, whyNot end
    say("the profile %s is back, as it was on %s. Choose it on the Profiles page.", made, Backups.When(backup.t))
    refresh()
    return made
end

-- One profile of a backup, as a new profile beside the others, named after it
-- with the backup's time ("Main 14 Dec 21:57"). Returns its name, or nil and a
-- reason.
function Backups.RestoreAs(name, backup)
    local P, DB = parts()
    if not P then return nil, "Daylight UI changed" end
    local shared, why = P.Decode(Store.Text(backup.profiles[name]))
    if not shared then return nil, why or "the backup can't be read" end
    local max = type(P.MAX_NAME) == "number" and P.MAX_NAME or 32
    local stamp = date("%d %b %H:%M", backup.t)
    local made, whyNot
    for i = 1, 20 do
        local tail = " " .. stamp .. (i > 1 and (" " .. i) or "")
        local try = string.sub(name, 1, math.max(1, max - #tail)) .. tail
        if standIn(DB, try) then
            made, whyNot = nil, "finish Daylight UI's setup guide first"
        else
            made, whyNot = P.Create(try, shared)
        end
        if made then break end
    end
    if not made then return nil, whyNot end
    say("made the profile %s. Choose it on the Profiles page.", made)
    refresh()
    return made
end

-- One profile of a backup as export text, in Daylight UI's copy box (or in chat without it).
function Backups.ShowText(name, backup)
    local P = DUI.Profiles
    local title = "Backup of " .. name
    local hint = string.format("The profile %s as it was on %s. Ctrl+C to copy; import it on the Profiles page.", name, Backups.When(backup.t))
    local export = Store.Text(backup.profiles[name]) or ""
    if type(P) == "table" and type(P.ShowText) == "function" then
        local text = type(P.Wrap) == "function" and P.Wrap(export) or export
        if pcall(P.ShowText, title, hint, text) then return end
    end
    say("%s: %s", title, export)
end

-- Words

Backups.WHY = {
    auto = "Automatic", manual = "Manual", import = "Before an import into %s", pack = "Before a pack update of %s",
    reset = "Before a reset of %s", delete = "Before %s was deleted", restore = "Before a restore of %s",
    change = "Before a change to %s",
}

-- Why a backup was taken.
function Backups.WhyText(backup)
    local text = Backups.WHY[backup.why] or tostring(backup.why)
    return (string.gsub(text, "%%s", function() return backup.about or "a profile" end))
end

-- What a backup holds next to the one before it, in a few words.
function Backups.Summary(backup)
    local all, changed, first = Store.Counts(backup)
    local profiles = all == 1 and "1 profile" or (all .. " profiles")
    if first == all then return profiles end
    local moved = changed + first
    if moved == 0 then return profiles .. ", no changes" end
    if moved == 1 then
        for name, e in pairs(backup.profiles) do
            if not e.same then return string.format("%s, %s %s", profiles, name, e.changed and "changed" or "is new") end
        end
    end
    return string.format("%s, %d changed", profiles, moved)
end

function Backups.When(t) return date("%d %b %Y %H:%M", t) end

function Backups.Ago(t)
    local s = math.max(0, time() - t)
    if s < 90 then return "just now" end
    if s < 5400 then return string.format("%d min ago", math.floor(s / 60 + 0.5)) end
    if s < 2 * Store.DAY then return string.format("%d h ago", math.floor(s / 3600 + 0.5)) end
    return string.format("%d days ago", math.floor(s / Store.DAY + 0.5))
end

-- What a backup holds next to the one before it: nothing new, or the parts
-- that changed, as the options window names them.
function Backups.ChangedText(changed, same)
    if same then return "No changes" end
    if type(changed) ~= "table" then return "First backup" end
    local own = { general = "Appearance", positions = "Frame positions", layout = "Edit Mode layout" }
    local out = {}
    for _, key in ipairs(changed) do
        local mod = type(DUI.GetModule) == "function" and DUI:GetModule(key)
        out[#out + 1] = own[key] or (type(mod) == "table" and (mod.label or mod.name)) or key
    end
    table.sort(out)
    if #out > 4 then
        return string.format("%s, %s, %s and %d more", out[1], out[2], out[3], #out - 3)
    end
    return table.concat(out, ", ")
end
