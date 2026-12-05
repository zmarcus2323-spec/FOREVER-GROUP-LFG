-- Forever Group Prioritizer
-- Works inside the game's own Looking For Group window:
--   * re-sorts its list so players who fill the roles you need come first
--     (and, when you're solo, groups that need your role come first)
--   * hides listings that fail your filters
--   * whispers the dungeon name when you click the normal Group Invite button
--
-- It never runs searches itself; it only re-orders the results the window shows.

local ADDON_NAME = ...



---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------
local DEFAULTS = {
    message        = "Hi {first}! Inviting you as {role} for {dungeon}. See you there!",
    messageNoRole  = "Hi {first}! Inviting you for {dungeon}. See you there!",
    messagePlain   = "Hi {first}! Sending you a group invite.",
    includeNote    = true,        -- add your listing's note to the invite whisper
    whisper        = true,        -- whisper when you invite from the LFG window
    dungeon        = "",          -- manual dungeon name, used only if nothing else is known
    autoNeed       = true,        -- work out needed roles from your current group
    myRole         = "AUTO",      -- your own role; AUTO reads it from your listing
    need           = { TANK = true, HEALER = true, DAMAGER = true },
    comp           = { TANK = 1, HEALER = 1, DAMAGER = 3 },
    minLevel       = "",
    maxLevel       = "",
    strictLevel    = false,       -- hide players outside the level range
    onlyNeeded     = true,        -- hide players / groups that don't match a needed role
    hideInvited    = true,
    hideInvitedMin = 10,
    include        = "",
    exclude        = "",
    poach          = true,        -- when leading: also show groups that have a role you need
    alert          = true,        -- sound + message when a new player you need shows up
    alertRoles     = { TANK = true, HEALER = true, DAMAGER = false },  -- which roles trigger it
    contacts       = {},          -- who you've messaged / invited / who replied, per run
    showBadges     = true,
    rowAsk         = true,        -- "Ask tank" buttons on group rows
    askTank        = "Hey {first}! Our {dungeon} group just needs a {role} and we're ready to go. Want to join us? Reply \"inv\" and I'll invite you.",
    askLeader      = "Hey {first}! If your {role} ends up free, our {dungeon} group needs one and is ready to go. Have them whisper me \"inv\".",
    askCooldownMin = 30,          -- don't ask the same person again for this long
    autoInvite     = true,        -- invite people who reply yes to your ask
    listRole       = nil,         -- "TANK" / "HEALER" / "DAMAGER": force your LFG listing role
    asked          = {},
    blacklist      = {},
    invited        = {},
}

local db

local function CopyDefaults(src, dst)
    for k, v in pairs(src) do
        if type(v) == "table" then
            if type(dst[k]) ~= "table" then dst[k] = {} end
            CopyDefaults(v, dst[k])
        elseif dst[k] == nil then
            dst[k] = v
        end
    end
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------
local ROLE_ORDER  = { "TANK", "HEALER", "DAMAGER" }
local ROLE_WEIGHT = { TANK = 3, HEALER = 2, DAMAGER = 1 }
local ROLE_NAME   = { TANK = "Tank", HEALER = "Healer", DAMAGER = "DPS" }

-- The game's own role icon sheet.
local ROLE_TEX = "Interface\\LFGFrame\\UI-LFG-ICON-PORTRAITROLES"
local ROLE_COORDS = {
    TANK    = { 0, 19/64, 22/64, 41/64 },
    HEALER  = { 20/64, 39/64, 1/64, 20/64 },
    DAMAGER = { 20/64, 39/64, 22/64, 41/64 },
}

local function Print(msg)
    DEFAULT_CHAT_FRAME:AddMessage("|cff66ccffFGP:|r " .. tostring(msg))
end

local function Try(func, ...)
    if type(func) ~= "function" then return nil end
    local ok, a, b, c, d = pcall(func, ...)
    if ok then return a, b, c, d end
    return nil
end

local LFG = C_LFGList or {}

-- Run our code without ever letting an error escape into the game's own LFG code.
-- (An error inside a hook stops the window's update half-way, which leaves the spinner stuck.)
local errorsSeen, lastError = 0, nil
local blockedCount, lastBlocked = 0, nil
local paused = false
local function Safe(func, ...)
    if paused then return end
    local ok, err = pcall(func, ...)
    if not ok then
        errorsSeen = errorsSeen + 1
        lastError = tostring(err)
        if errorsSeen == 1 then
            DEFAULT_CHAT_FRAME:AddMessage("|cff66ccffFGP:|r hit an error and skipped sorting this time "
                .. "(the LFG window is unaffected). /fgp debug shows details.")
        end
    end
end

local function Trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function StripRealm(name)
    return (tostring(name or ""):gsub("%-.*$", ""))
end

local function FirstName(name)
    local n = StripRealm(name)
    return n:match("^(%S+)") or n
end

---------------------------------------------------------------------------
-- Contacts: who you've messaged, invited, and who replied (for the row badges)
---------------------------------------------------------------------------
local function ContactKey(name) return StripRealm(name):lower() end

-- A "run" starts when you put up your listing; contacts older than that (or 2h) don't count.
local function RunStart() return math.max(db.runStart or 0, time() - 7200) end

local function GetContact(name)
    if not name or name == "" then return nil end
    local c = db.contacts[ContactKey(name)]
    if c and (c.time or 0) >= RunStart() then return c end
    return nil
end

local function NoteContact(name, field)
    if type(name) ~= "string" or name == "" then return end
    local k = ContactKey(name)
    local c = db.contacts[k]
    if not c or (c.time or 0) < RunStart() then c = {} end   -- new run: start fresh
    c.time = time()
    if field then c[field] = true end
    db.contacts[k] = c
end

local function FirstActivity(info)
    if type(info) ~= "table" then return nil end
    if info.activityID then return info.activityID end
    if type(info.activityIDs) == "table" then return info.activityIDs[1] end
    return nil
end

local function ActivityInfo(activityID)
    if not activityID then return nil, nil end
    local t = Try(LFG.GetActivityInfoTable, activityID)
    if type(t) == "table" and t.fullName then return t.fullName, t end
    return Try(LFG.GetActivityFullName, activityID), nil
end

local function AddRole(dst, r)
    if r == "TANK" or r == "HEALER" or r == "DAMAGER" then dst[r] = true end
end

local function AddRoleFlags(dst, src)
    if type(src) ~= "table" then return end
    if src.tank or src.TANK or src.isTank then dst.TANK = true end
    if src.healer or src.heal or src.HEALER or src.isHealer then dst.HEALER = true end
    if src.dps or src.damage or src.damager or src.DAMAGER or src.isDamage or src.isDPS then dst.DAMAGER = true end
end

local function MyListing()
    return ActivityInfo(FirstActivity(Try(LFG.GetActiveEntryInfo)))
end

local function LevelRange()
    local _, t = MyListing()
    local minL, maxL = tonumber(db.minLevel), tonumber(db.maxLevel)
    if t then
        minL = minL or t.minLevelSuggestion or t.minLevel
        local m = t.maxLevelSuggestion or t.maxLevel
        if m and m > 0 then maxL = maxL or m end
    end
    if minL == 0 then minL = nil end
    return minL, maxL
end

---------------------------------------------------------------------------
-- Your own role: from your group role, your LFG listing, or your class
---------------------------------------------------------------------------
local DPS_ONLY = { MAGE = true, ROGUE = true, HUNTER = true, WARLOCK = true }

local function MyRole()
    if db.myRole ~= "AUTO" then return db.myRole, false end
    local r = UnitGroupRolesAssigned and UnitGroupRolesAssigned("player")
    if r == "TANK" or r == "HEALER" or r == "DAMAGER" then return r, true end
    -- Roles ticked on your Looking For Group listing (scarcest wins).
    local roles = Try(LFG.GetRoles)
    if type(roles) == "table" then
        local flags = {}
        AddRoleFlags(flags, roles)
        for _, role in ipairs(ROLE_ORDER) do
            if flags[role] then return role, true end
        end
    end
    local _, class = UnitClass("player")
    if DPS_ONLY[class] then return "DAMAGER", true end
    return "DAMAGER", false   -- unknown: set it with the Me button
end

---------------------------------------------------------------------------
-- Force the role on your own Looking For Group listing
---------------------------------------------------------------------------
local function ApplyListRole(verbose)
    local r = db.listRole
    if not r then return end
    local roles = { tank = r == "TANK", healer = r == "HEALER", dps = r == "DAMAGER" }
    local current = Try(LFG.GetRoles)
    if type(current) == "table" then
        local have = {}
        AddRoleFlags(have, current)
        if (have.TANK or false) == roles.tank and (have.HEALER or false) == roles.healer
            and (have.DAMAGER or false) == roles.dps then
            if verbose then Print("Your LFG role is already " .. ROLE_NAME[r] .. ".") end
            return
        end
    end
    local ok = false
    if type(LFG.SetRoles) == "function" then
        ok = pcall(LFG.SetRoles, roles)
    end
    if not ok and type(SetLFGRoles) == "function" then
        ok = pcall(SetLFGRoles, false, roles.tank, roles.healer, roles.dps)
    end
    if verbose then
        Print(ok and ("LFG role set to " .. ROLE_NAME[r] .. ".")
            or "Couldn't set the LFG role automatically here. Tick it in the listing tab once and tell me.")
    end
end

---------------------------------------------------------------------------
-- Role watcher: logs every change to your LFG role (what triggered it, who did it)
-- and, if you set /fgp role healer, switches it straight back.
---------------------------------------------------------------------------
local function CurrentRoleText()
    local r = Try(LFG.GetRoles)
    if type(r) ~= "table" then
        local a = UnitGroupRolesAssigned and UnitGroupRolesAssigned("player")
        return a and ROLE_NAME[a] or "?"
    end
    local f = {}
    AddRoleFlags(f, r)
    local parts = {}
    for _, role in ipairs(ROLE_ORDER) do if f[role] then parts[#parts + 1] = ROLE_NAME[role] end end
    return #parts > 0 and table.concat(parts, "+") or "none"
end

local lastRoleSeen
local roleFixes
local roleWatch = CreateFrame("Frame")
for _, e in ipairs({ "LFG_LIST_ROLE_UPDATE", "ROLE_CHANGED_INFORM", "PLAYER_ROLES_ASSIGNED",
    "ACTIVE_TALENT_GROUP_CHANGED", "PLAYER_TALENT_UPDATE", "GROUP_ROSTER_UPDATE",
    "LFG_LIST_ACTIVE_ENTRY_UPDATE", "PLAYER_ENTERING_WORLD" }) do
    pcall(roleWatch.RegisterEvent, roleWatch, e)
end
roleWatch:SetScript("OnEvent", function(_, event, a1, a2, a3, a4)
    if not db then return end
    -- ROLE_CHANGED_INFORM: changedName, fromName, oldRole, newRole
    local who
    if event == "ROLE_CHANGED_INFORM" and a1 and UnitIsUnit and UnitIsUnit(a1, "player") then
        who = a2
    end
    C_Timer.After(0.2, function()
        Safe(function()
            local now = CurrentRoleText()
            if lastRoleSeen and now ~= lastRoleSeen then
                db.roleLog = db.roleLog or {}
                table.insert(db.roleLog, 1, {
                    t = date("%H:%M:%S"), from = lastRoleSeen, to = now, event = event, who = who,
                })
                while #db.roleLog > 15 do table.remove(db.roleLog) end
                if db.listRole and ROLE_NAME[db.listRole] ~= now and not db.autoRoleBlocked then
                    -- Never fight the game: at most 2 switch-backs per 2 minutes.
                    roleFixes = roleFixes or {}
                    local t = GetTime()
                    while roleFixes[1] and t - roleFixes[1] > 120 do table.remove(roleFixes, 1) end
                    if #roleFixes >= 2 then
                        db.listRole = nil
                        Print("Your role keeps being changed back, so I've stopped forcing it (to avoid a tug-of-war "
                            .. "that can break the LFG window). /fgp rolelog shows what's changing it.")
                    else
                        roleFixes[#roleFixes + 1] = t
                        Print(("Your LFG role changed to %s (%s%s). Switching back to %s."):format(
                            now, event, who and (" by " .. who) or "", ROLE_NAME[db.listRole]))
                        C_Timer.After(0.5, function() Safe(ApplyListRole) end)
                    end
                end
            end
            lastRoleSeen = now
        end)
    end)
end)

---------------------------------------------------------------------------
-- Roles your group still needs
---------------------------------------------------------------------------
local function NeededRoles()
    local need = {}
    if not db.autoNeed then
        for _, r in ipairs(ROLE_ORDER) do need[r] = db.need[r] and true or false end
        return need
    end
    local have = { TANK = 0, HEALER = 0, DAMAGER = 0 }
    local me = MyRole()
    have[me] = have[me] + 1
    local unknown = 0
    local count = (GetNumSubgroupMembers and GetNumSubgroupMembers()) or 0
    for i = 1, count do
        local unit = "party" .. i
        local role = UnitGroupRolesAssigned and UnitGroupRolesAssigned(unit)
        if not have[role or ""] then
            local rec = db.invited[GetUnitName(unit, true) or ""]
                or db.invited[GetUnitName(unit, false) or ""]
            role = rec and rec.role
        end
        if role and have[role] then have[role] = have[role] + 1 else unknown = unknown + 1 end
    end
    have.DAMAGER = have.DAMAGER + unknown       -- unknown members count as DPS
    for _, r in ipairs(ROLE_ORDER) do need[r] = have[r] < (db.comp[r] or 0) end
    return need
end

---------------------------------------------------------------------------
-- Reading one listing
---------------------------------------------------------------------------
-- Is this listing yours (or led by someone in your group)?
local function IsMine(name)
    if not name then return false end
    local n = StripRealm(name)
    if n == StripRealm(GetUnitName("player", false) or "") then return true end
    local count = (GetNumSubgroupMembers and GetNumSubgroupMembers()) or 0
    for i = 1, count do
        if n == StripRealm(GetUnitName("party" .. i, false) or "") then return true end
    end
    return false
end

local function ReadListing(resultID)
    local info = Try(LFG.GetSearchResultInfo, resultID)
    if type(info) ~= "table" then return nil end
    local p = {
        id         = resultID,
        name       = info.leaderName,
        numMembers = info.numMembers or 1,
        age        = info.age or 0,
        friend     = ((info.numBNetFriends or 0) + (info.numCharFriends or 0)) > 0,
        guild      = (info.numGuildMates or 0) > 0,
        activity   = ActivityInfo(FirstActivity(info)),
        delisted   = info.isDelisted,
        roles      = {},
    }
    if type(info.comment) == "string" then p.comment = info.comment end

    for _, src in ipairs({
        Try(LFG.GetSearchResultPlayerInfo, resultID, 1) or false,
        Try(LFG.GetSearchResultLeaderInfo, resultID) or false,
    }) do
        if type(src) == "table" then
            p.name  = p.name or src.name
            p.level = p.level or src.level
            p.class = p.class or src.classFilename
            p.className = p.className or src.className
            p.zone  = p.zone or src.areaName
            AddRole(p.roles, src.assignedRole)
            AddRoleFlags(p.roles, src.lfgRoles)
            AddRoleFlags(p.roles, src)
        end
    end
    if not next(p.roles) or not p.class then
        local role, class = Try(LFG.GetSearchResultMemberInfo, resultID, 1)
        AddRole(p.roles, role)
        p.class = p.class or class
    end

    local counts = Try(LFG.GetSearchResultMemberCounts, resultID)
    if type(counts) == "table" then
        p.counts = counts
        if p.numMembers == 1 and not next(p.roles) then
            if (counts.TANK or 0) > 0 then p.roles.TANK = true end
            if (counts.HEALER or 0) > 0 then p.roles.HEALER = true end
            if (counts.DAMAGER or 0) > 0 then p.roles.DAMAGER = true end
        end
    end
    return p
end

-- Name of the group member who has this role, if the game tells addons.
local function MemberWithRole(resultID, numMembers, role)
    for i = 1, numMembers or 0 do
        local pi = Try(LFG.GetSearchResultPlayerInfo, resultID, i)
        if type(pi) == "table" and pi.name then
            local roles = {}
            AddRole(roles, pi.assignedRole)
            AddRoleFlags(roles, pi.lfgRoles)
            if roles[role] then return pi.name end
        end
    end
    return nil
end

local function CommentHas(comment, word)
    if not comment or word == "" then return nil end
    local ok, found = pcall(string.find, string.lower(comment), string.lower(word), 1, true)
    if not ok then return nil end
    return found ~= nil
end

---------------------------------------------------------------------------
-- Scoring. Returns score (higher first) and best role, or nil to hide.
---------------------------------------------------------------------------
local function Score(p, ctx)
    if p.name and db.blacklist[StripRealm(p.name)] then return nil end
    if db.hideInvited and p.name then
        local rec = db.invited[StripRealm(p.name)]
        if rec and (time() - (rec.time or 0)) < db.hideInvitedMin * 60 then return nil end
    end
    if CommentHas(p.comment, Trim(db.exclude)) == true then return nil end
    if Trim(db.include) ~= "" and CommentHas(p.comment, Trim(db.include)) == false then return nil end

    local score, best = 0, nil

    if p.numMembers > 1 then
        -- A group: rank it by whether it still has a slot for YOUR role.
        if ctx.solo and p.counts then
            local open = (db.comp[ctx.me] or 0) - (p.counts[ctx.me] or 0)
            if open > 0 then
                score = score + 1000 * ROLE_WEIGHT[ctx.me]
            elseif db.onlyNeeded then
                return nil
            end
        elseif ctx.leading then
            -- Poach mode: groups that have someone in a role you need.
            local hit
            if db.poach and p.counts then
                for _, r in ipairs(ROLE_ORDER) do
                    if ctx.need[r] and (p.counts[r] or 0) > 0 then hit = r break end
                end
            end
            if hit then
                score = score + 1000 * ROLE_WEIGHT[hit]
                p.poachRole = hit
                p.poachName = MemberWithRole(p.id, p.numMembers, hit)
            elseif db.onlyNeeded then
                return nil
            end
        end
    else
        -- A solo player: rank by the scarcest needed role they can fill.
        local fills = 0
        for _, r in ipairs(ROLE_ORDER) do
            if ctx.need[r] and p.roles[r] then
                fills = fills + 1
                best = best or r
            end
        end
        if best then
            score = score + 1000 * ROLE_WEIGHT[best] + 50 * (fills - 1)
        elseif db.onlyNeeded and ctx.leading then
            return nil
        end
        if not best then
            for _, r in ipairs(ROLE_ORDER) do if p.roles[r] then best = r break end end
        end
    end

    if p.level and (ctx.minL or ctx.maxL) then
        local inRange = (not ctx.minL or p.level >= ctx.minL) and (not ctx.maxL or p.level <= ctx.maxL)
        if inRange then score = score + 200
        elseif db.strictLevel then return nil
        else score = score - 300 end
    end

    if p.friend or p.guild then score = score + 150 end
    if p.delisted then score = score - 5000 end
    local contact = GetContact(p.name)
    if contact and contact.declined then score = score - 2000 end   -- said no this run: sink them
    score = score - math.min(p.age / 60, 60)
    return score, best
end

---------------------------------------------------------------------------
-- Scoring cache (shared by both sorting methods)
---------------------------------------------------------------------------
local lastByName = {}   -- name -> listing, for the invite whisper
local scoreCache, ctxCache, ctxTime = {}, nil, 0
local stats = { hookCalls = 0, boxSorts = 0, withRoles = 0, scored = 0 }
local currentMatches, alerted = {}, {}
local poachTargets = {}
local groupAsk = {}     -- leader key -> { leader, member, role, class, t } for the row "Ask" buttons
local UpdateAskButton   -- defined with the bar

-- Sound + on-screen message when a player you need appears in the results.
local function AlertNewMatches()
    if not db.alert then wipe(currentMatches) return end
    local new = {}
    for name, m in pairs(currentMatches) do
        if not alerted[name] or GetTime() - alerted[name] > 900 then
            alerted[name] = GetTime()
            local className = m.className
                or (m.class and LOCALIZED_CLASS_NAMES_MALE and LOCALIZED_CLASS_NAMES_MALE[m.class]) or ""
            local color = m.class and RAID_CLASS_COLORS and RAID_CLASS_COLORS[m.class]
            local who = color and ("|c" .. (color.colorStr or "ffffffff") .. name .. "|r") or name
            local desc = Trim(className .. " " .. ROLE_NAME[m.role]) .. (m.level and (", " .. m.level) or "")
            new[#new + 1] = who .. " (" .. desc .. ")"
        end
    end
    wipe(currentMatches)
    if #new == 0 then return end
    local text = "LFG: " .. table.concat(new, ", ")
    PlaySound(SOUNDKIT and SOUNDKIT.READY_CHECK or 8960, "Master")
    if RaidNotice_AddMessage and RaidWarningFrame then
        RaidNotice_AddMessage(RaidWarningFrame, text, ChatTypeInfo and ChatTypeInfo["RAID_WARNING"] or { r = 1, g = 0.8, b = 0 })
    end
    if FlashClientIcon then FlashClientIcon() end
    Print(text)
end

local function Context()
    if ctxCache and GetTime() - ctxTime < 1 then return ctxCache end
    local me = MyRole()
    ctxCache = {
        need    = NeededRoles(),
        me      = me,
        -- Building a group = you're in a group OR you have your own listing up.
        -- Only when you're solo with no listing do groups-to-join come first.
        leading = IsInGroup() or (Try(LFG.GetActiveEntryInfo) ~= nil),
    }
    ctxCache.solo = not ctxCache.leading
    ctxCache.minL, ctxCache.maxL = LevelRange()
    ctxTime = GetTime()
    return ctxCache
end

local function Invalidate()
    wipe(scoreCache)
    wipe(poachTargets)
    ctxCache = nil
end

-- Returns score (or nil = hidden) and whether it's a group, for a result ID. Cached.
local function ScoreFor(id)
    local c = scoreCache[id]
    if c then
        if c.askKey and groupAsk[c.askKey] then groupAsk[c.askKey].t = GetTime() end
        return c.score, c.isGroup, c.mine
    end
    local p = ReadListing(id)
    local score, isGroup, mine = -9999, false, false
    local askKey
    if p then
        isGroup = p.numMembers > 1
        mine = IsMine(p.name)
        local ctx = Context()
        if mine then
            score = 1000000                  -- always keep your own listing, at the top
        else
            local s, best = Score(p, ctx)
            score = s
            p.bestRole = best
            if isGroup and ctx.leading and p.counts and p.name then
                for _, r in ipairs(ROLE_ORDER) do
                    if ctx.need[r] and (p.counts[r] or 0) > 0 then
                        askKey = ContactKey(p.name)
                        groupAsk[askKey] = {
                            leader = p.name, member = MemberWithRole(p.id, p.numMembers, r),
                            role = r, t = GetTime(),
                        }
                        break
                    end
                end
            end
            if s and p.poachRole and p.name then
                poachTargets[#poachTargets + 1] = {
                    leader = p.name, tank = p.poachName, role = p.poachRole, score = s,
                }
            end
            -- A solo player who fills a needed role: candidate for the alert.
            if s and not isGroup and best and ctx.need[best] and ctx.leading and p.name then
                if db.alertRoles[best] then
                    currentMatches[StripRealm(p.name)] = { role = best, class = p.class, className = p.className, level = p.level }
                end
            end
        end
        if p.name then lastByName[StripRealm(p.name):lower()] = p end
        stats.scored = stats.scored + 1
        if next(p.roles) then stats.withRoles = stats.withRoles + 1 end
    end
    scoreCache[id] = { score = score, isGroup = isGroup, mine = mine, askKey = askKey }
    return score, isGroup, mine
end

-- Which block comes first: players when you lead a group, groups when you're solo.
local function SectionRank(isGroup, mine)
    if mine then return -1 end
    local leading = Context().leading
    if leading then return isGroup and 1 or 0 end
    return isGroup and 0 or 1
end

---------------------------------------------------------------------------
-- Method 1: hook the window's sort function and re-order its result list
---------------------------------------------------------------------------
local hookedSort

local function SortResults(results)
    if not db or type(results) ~= "table" then return end
    stats.hookCalls = stats.hookCalls + 1
    Invalidate()
    local keep = {}
    for i, id in ipairs(results) do
        local score, isGroup, mine = ScoreFor(id)
        if score then
            keep[#keep + 1] = { id = id, score = score, order = i, section = SectionRank(isGroup, mine) }
        end
    end
    -- Keep groups and players in separate blocks, then best score first.
    table.sort(keep, function(a, b)
        if a.section ~= b.section then return a.section < b.section end
        if a.score ~= b.score then return a.score > b.score end
        return a.order < b.order
    end)
    for i = #results, 1, -1 do results[i] = nil end
    for i, k in ipairs(keep) do results[i] = k.id end
    AlertNewMatches()
    if UpdateAskButton then UpdateAskButton() end
end

local SORT_FUNCS = {
    "LFGBrowseUtil_SortSearchResults",
    "LFGListUtil_SortSearchResults",
    "LFGBrowseFrame_SortSearchResults",
}

local function HookSort()
    if hookedSort then return end
    for _, fn in ipairs(SORT_FUNCS) do
        if type(_G[fn]) == "function" then
            hooksecurefunc(fn, function(results) Safe(SortResults, results) end)
            hookedSort = fn
            return
        end
    end
end

---------------------------------------------------------------------------
-- Method 2: sort the list rows directly (the window's ScrollBox)
---------------------------------------------------------------------------
local hookedBoxes, boxes = {}, {}

local function ResultIDOf(item)
    local d = item
    if type(item) == "table" and type(item.GetData) == "function" then d = item:GetData() end
    if type(d) == "number" then return d end
    if type(d) ~= "table" then return nil end
    return d.resultID or d.searchResultID or d.lfgResultID or d.lfgListSearchResultID or d.id
end

local CompareRaw
local function Compare(a, b)
    local ok, r = pcall(CompareRaw, a, b)
    return ok and r or false
end
CompareRaw = function(a, b)
    local ia, ib = ResultIDOf(a), ResultIDOf(b)
    if not ia or not ib then return false end
    local sa, ga, ma = ScoreFor(ia)
    local sb, gb, mb = ScoreFor(ib)
    local ra, rb = SectionRank(ga, ma), SectionRank(gb, mb)
    if ra ~= rb then return ra < rb end
    sa, sb = sa or -20000, sb or -20000
    if sa ~= sb then return sa > sb end
    return ia < ib
end

-- Apply our order to a data provider: flat list, or a tree with section headers.
local function ApplyToProvider(dp)
    if type(dp) ~= "table" then return false end
    if type(dp.GetRootNode) == "function" then
        local root = dp:GetRootNode()
        if not root or type(root.GetNodes) ~= "function" then return false end
        local nodes = root:GetNodes() or {}
        local headers = false
        for _, n in ipairs(nodes) do
            if not ResultIDOf(n) then headers = true break end
        end
        if headers then
            for _, n in ipairs(nodes) do
                if type(n.SetSortComparator) == "function" and n.GetNodes and #(n:GetNodes() or {}) > 0 then
                    n:SetSortComparator(Compare, false)
                    if type(n.Sort) == "function" then pcall(n.Sort, n) end
                end
            end
        elseif type(root.SetSortComparator) == "function" then
            root:SetSortComparator(Compare, false)
            if type(root.Sort) == "function" then pcall(root.Sort, root) end
        end
        if type(dp.Invalidate) == "function" then pcall(dp.Invalidate, dp) end
        stats.boxSorts = stats.boxSorts + 1
        return true
    elseif type(dp.SetSortComparator) == "function" then
        dp:SetSortComparator(Compare)
        if type(dp.Sort) == "function" then pcall(dp.Sort, dp) end
        stats.boxSorts = stats.boxSorts + 1
        return true
    end
    return false
end

local function FindScrollBoxes(f, depth, out)
    if type(f) ~= "table" or depth > 6 or type(f.GetChildren) ~= "function" then return end
    if type(f.SetDataProvider) == "function" and type(f.GetDataProvider) == "function" then
        out[#out + 1] = f
    end
    for _, child in ipairs({ f:GetChildren() }) do FindScrollBoxes(child, depth + 1, out) end
end

local function HookScrollBoxes(host)
    local found = {}
    FindScrollBoxes(host, 0, found)
    for _, box in ipairs(found) do
        if not hookedBoxes[box] then
            hookedBoxes[box] = true
            boxes[#boxes + 1] = box
            hooksecurefunc(box, "SetDataProvider", function(self, dp) Safe(function()
                Invalidate()
                ApplyToProvider(dp)
                AlertNewMatches()
                if UpdateAskButton then UpdateAskButton() end
            end) end)
            Safe(ApplyToProvider, box:GetDataProvider())
        end
    end
end

-- Find the window's own refresh button and click it (used by the key binding).
local function FindRefreshButton(f, depth)
    if type(f) ~= "table" or depth > 6 or type(f.GetChildren) ~= "function" then return nil end
    for key, v in pairs(f) do
        if type(key) == "string" and key:find("Refresh") and type(v) == "table"
            and v.GetObjectType and v:GetObjectType() == "Button" then
            return v
        end
    end
    for _, child in ipairs({ f:GetChildren() }) do
        local name = child.GetName and child:GetName()
        if name and name:find("Refresh") and child:GetObjectType() == "Button" then return child end
        local b = FindRefreshButton(child, depth + 1)
        if b then return b end
    end
    return nil
end

-- Print a macro that clicks the refresh button. A macro click counts as YOUR click,
-- so the game allows the search; clicking it from addon code would get blocked.
---------------------------------------------------------------------------
-- Secure refresh: let the GAME click Blizzard's refresh button for you.
-- A SecureActionButton with type "click" performs the click as your own action,
-- so the search is allowed and nothing gets tainted.
---------------------------------------------------------------------------
local refreshBtn
local secureButtons = {}

local function FindRefresh()
    if refreshBtn then return refreshBtn end
    for _, fname in ipairs({ "LFGParentFrame", "LFGBrowseFrame", "LFGListFrame", "PVEFrame" }) do
        local f = _G[fname]
        if type(f) == "table" then
            local btn = FindRefreshButton(f, 0)
            if btn then refreshBtn = btn return btn end
        end
    end
    return nil
end

-- Point every secure button at the refresh button (only allowed out of combat).
local function SetRefreshTarget()
    if InCombatLockdown() then return end
    local target = FindRefresh()
    if not target then return end
    for _, sb in ipairs(secureButtons) do sb:SetAttribute("clickbutton", target) end
end

local overlays = {}

-- Place each secure overlay exactly over its control (measured on screen).
-- Only possible out of combat and once the bar has been laid out.
local function LayoutSecure()
    if InCombatLockdown() then return end
    for _, sb in ipairs(overlays) do
        local c, parent = sb.control, sb:GetParent()
        local right = c.label or c
        local l, t, b = c:GetLeft(), c:GetTop(), c:GetBottom()
        local r = right:GetRight()
        local pl, pt = parent:GetLeft(), parent:GetTop()
        if l and t and b and r and pl and pt then
            local cs, ps = c:GetEffectiveScale(), parent:GetEffectiveScale()
            local k = cs / ps
            sb:ClearAllPoints()
            sb:SetPoint("TOPLEFT", parent, "TOPLEFT", l * k - pl, t * k - pt)
            sb:SetSize(math.max(1, (r - l) * k), math.max(1, (t - b) * k))
        end
    end
end

local function UseKeyDown()
    return GetCVarBool and GetCVarBool("ActionButtonUseKeyDown") and true or false
end

local function NewSecureButton(name, parent)
    local sb = CreateFrame("Button", name, parent, "SecureActionButtonTemplate")
    sb:RegisterForClicks("AnyUp", "AnyDown")
    sb:SetAttribute("type", "click")
    secureButtons[#secureButtons + 1] = sb
    return sb
end

-- Cover one of our controls with an invisible secure button: clicking it runs the
-- control's normal action AND refreshes the list, so the new sort shows right away.
local function AddSecureRefresh(control, isCheck)
    -- Secure buttons may only be anchored to their parent frame, never to labels or
    -- other controls, so they're placed by measured position in LayoutSecure().
    local sb = NewSecureButton(nil, control:GetParent())
    sb:SetSize(1, 1)
    sb.control = control
    overlays[#overlays + 1] = sb
    sb:SetFrameLevel(control:GetFrameLevel() + 5)
    sb:SetScript("PostClick", function(_, _, down)
        if down ~= nil and down ~= UseKeyDown() then return end   -- run once per click
        if isCheck then control:SetChecked(not control:GetChecked()) end
        local f = control:GetScript("OnClick")
        if f then f(control) end
    end)
    sb:SetScript("OnEnter", function()
        local f = control:GetScript("OnEnter")
        if f then f(control) end
    end)
    sb:SetScript("OnLeave", function()
        local f = control:GetScript("OnLeave")
        if f then f(control) end
    end)
    return sb
end

-- A named secure button for key bindings and macros: /click FGPRefreshButton
local keyRefresh = NewSecureButton("FGPRefreshButton", UIParent)
_G["BINDING_NAME_CLICK FGPRefreshButton:LeftButton"] = "Refresh Group Finder (Forever Group Prioritizer)"

local function RefreshMacroHelp()
    Print("Bind a key in Options > Key Bindings > AddOns > 'Refresh Group Finder', "
        .. "or make a macro with:  /click FGPRefreshButton")
    if not FindRefresh() then Print("(Open the Looking For Group window once first so it can find the refresh button.)") end
end

-- Settings changed: forget cached scores. The new order shows on the next refresh.
-- (Forcing the window to redraw from addon code is what got searches blocked.)
local refreshHintShown = false
local function Resort(redraw)
    Invalidate()
    if redraw and not refreshHintShown and not FindRefresh() then
        refreshHintShown = true
        Print("Settings apply when the list refreshes (click the refresh arrow).")
    end
end

---------------------------------------------------------------------------
-- Whisper when you invite someone from the LFG list
---------------------------------------------------------------------------
local lastWhisper = {}

local function BuildMessage(p, role, dungeon)
    local repl = {
        name    = StripRealm(p.name),
        first   = FirstName(p.name),
        role    = ROLE_NAME[role] or "a group member",
        dungeon = dungeon or "a dungeon",
        level   = p.level and tostring(p.level) or "",
    }
    return (db.message:gsub("{(%w+)}", function(k) return repl[k] or ("{" .. k .. "}") end))
end

local function SendWhisper(msg, target)
    if C_ChatInfo and C_ChatInfo.SendChatMessage then
        C_ChatInfo.SendChatMessage(msg, "WHISPER", nil, target)
    else
        SendChatMessage(msg, "WHISPER", nil, target)
    end
end

local function Fill(template, repl)
    return (template:gsub("{(%w+)}", function(k) return repl[k] or ("{" .. k .. "}") end))
end

-- Whisper someone you just invited. Called once per successful invite.
local OnInviteRaw
local function OnInvite(target)
    NoteContact(target, "invited")
    return OnInviteRaw(target)
end
-- The note on YOUR listing (e.g. "Hand of Justice reserved"), if there is one.
local function MyListingNote()
    local e = Try(LFG.GetActiveEntryInfo)
    if type(e) ~= "table" then return nil end
    local c = e.comment or e.description
    if type(c) ~= "string" then return nil end
    local ok, note = pcall(Trim, c)
    if ok and note and note ~= "" then return note end
    return nil
end

OnInviteRaw = function(target)
    if not db or not db.whisper or type(target) ~= "string" or target == "" then return end
    local key = StripRealm(target):lower()
    if lastWhisper[key] and GetTime() - lastWhisper[key] < 10 then return end   -- no doubles
    lastWhisper[key] = GetTime()

    local p = lastByName[key]                       -- from the LFG list, if we saw them there
    local asked = db.asked and db.asked[StripRealm(target)]
    local role = (p and p.bestRole) or (asked and asked.role)
    local dungeon = MyListing() or (p and p.activity) or (Trim(db.dungeon) ~= "" and Trim(db.dungeon)) or nil
    db.invited[StripRealm(target)] = { time = time(), role = role, dungeon = dungeon }

    local repl = {
        name = StripRealm(target), first = FirstName(target),
        role = ROLE_NAME[role] or "", dungeon = dungeon or "",
        level = p and p.level and tostring(p.level) or "",
    }
    local note = db.includeNote and MyListingNote() or nil
    repl.note = note or ""
    local msg
    if role and dungeon then
        msg = Fill(db.message, repl)                               -- "Inviting you as Tank for DM West"
    elseif dungeon then
        msg = Fill(db.messageNoRole, repl)                         -- "Inviting you for DM West"
    else
        msg = Fill(db.messagePlain, repl)                          -- "Sending you a group invite"
    end
    -- Add the listing note at the end, unless the template already placed it with {note}.
    local usedPlaceholder = (db.message .. db.messageNoRole .. db.messagePlain):find("{note}", 1, true)
    if note and not usedPlaceholder then
        msg = msg .. " " .. note
    end
    msg = Trim(msg:gsub("%s+", " "))
    if #msg > 255 then msg = msg:sub(1, 252) .. "..." end      -- whisper length limit
    SendWhisper(msg, target)
end

-- Every successful invite prints "You have invited X to join your group." Watch for it.
local INVITE_PATTERN
do
    local fmt = ERR_INVITE_PLAYER_S or "You have invited %s to join your group."
    INVITE_PATTERN = "^" .. fmt:gsub("([%%%(%)%.%+%-%*%?%[%]%^%$])", "%%%1"):gsub("%%%%s", "(.+)") .. "$"
end

local function OnSystemMessage(msg)
    if type(msg) ~= "string" then return end
    local name = msg:match(INVITE_PATTERN)
    if name then
        name = name:gsub("|H.-|h%[?(.-)%]?|h", "%1")   -- strip player links if present
        OnInvite(name)
    end
end

local function HookInvites()
    -- Nothing to hook: invites are detected from the system message instead,
    -- which covers the Group Invite button, /invite, right-click menus and auto-invites.
end

---------------------------------------------------------------------------
-- Asking tanks in other groups (one click per message) + auto-invite on reply
---------------------------------------------------------------------------
local lastLeaderAsk = 0

local function InvitePlayer(target)
    if C_PartyInfo and C_PartyInfo.InviteUnit then
        C_PartyInfo.InviteUnit(target)
    elseif InviteUnit then
        InviteUnit(target)
    end
end

local function RecentlyAsked(name)
    local rec = name and db.asked[StripRealm(name)]
    return rec and (time() - (rec.time or 0)) < db.askCooldownMin * 60
end

-- The best poach target you haven't asked recently.
local function NextAskTarget()
    table.sort(poachTargets, function(a, b) return a.score > b.score end)
    local count, first = 0, nil
    for _, t in ipairs(poachTargets) do
        local to = t.tank or t.leader
        if not RecentlyAsked(to) then
            count = count + 1
            first = first or t
        end
    end
    return first, count
end

local function AskMessage(t)
    local to = t.tank or t.leader
    local template = t.tank and db.askTank or db.askLeader
    local repl = {
        first   = FirstName(to),
        name    = StripRealm(to),
        role    = ROLE_NAME[t.role] or "tank",
        dungeon = MyListing() or (Trim(db.dungeon) ~= "" and Trim(db.dungeon)) or "dungeon",
    }
    return to, (template:gsub("{(%w+)}", function(k) return repl[k] or ("{" .. k .. "}") end))
end

-- Ask one specific group's tank (or its leader, if the tank's name isn't visible).
local function AskGroup(g)
    local t = { tank = g.member, leader = g.leader, role = g.role }
    local to, msg = AskMessage(t)
    SendWhisper(msg, to)
    db.asked[StripRealm(to)] = { time = time(), direct = g.member ~= nil, role = g.role }
    if not g.member then lastLeaderAsk = time() end
    Print(("Asked %s%s."):format(StripRealm(to), g.member and "" or " (group leader: their " .. ROLE_NAME[g.role] .. "'s name isn't visible)"))
end

local function AskNext()
    local t = NextAskTarget()
    if not t then
        Print("Nobody new to ask. Tick 'Groups with a role I need' in the gear panel, then refresh.")
        return
    end
    local to, msg = AskMessage(t)
    SendWhisper(msg, to)
    db.asked[StripRealm(to)] = { time = time(), direct = t.tank ~= nil, role = t.role }
    if not t.tank then lastLeaderAsk = time() end
    Print(("Asked %s%s."):format(StripRealm(to), t.tank and "" or " (group leader: tank's name isn't visible)"))
    if UpdateAskButton then UpdateAskButton() end
end

local YES = { y = 1, ya = 1, ye = 1, yes = 1, yea = 1, yeah = 1, yep = 1, yup = 1, sure = 1, ok = 1, okay = 1,
    k = 1, inv = 1, invite = 1, down = 1, omw = 1, ["1"] = 1 }
local NO = { no = 1, nah = 1, nope = 1, sorry = 1, cant = 1, ["can't"] = 1, busy = 1, later = 1 }

local function OnWhisper(msg, sender)
    if type(msg) == "string" and type(sender) == "string" then
        local c = GetContact(sender)
        if c then                                   -- someone you contacted this run replied
            c.replied = true
            c.time = time()
            for word in msg:lower():gmatch("[%w']+") do
                if NO[word] then c.declined = true end
            end
        end
    end
    if not db.autoInvite or type(msg) ~= "string" or type(sender) ~= "string" then return end
    local key = StripRealm(sender)
    local lower = msg:lower()
    local yes, no = false, false
    for word in lower:gmatch("[%w']+") do
        if YES[word] then yes = true end
        if NO[word] then no = true end
    end
    if not yes or no then return end

    local rec = db.asked[key]
    local askedDirect = rec and rec.direct and (time() - rec.time) < db.askCooldownMin * 60
    -- After asking a leader, accept a clear "inv" from their tank for 15 minutes.
    local fromLeaderAsk = not rec and (time() - lastLeaderAsk) < 900 and lower:find("inv")
    if not askedDirect and not fromLeaderAsk then return end

    if IsInGroup() and not UnitIsGroupLeader("player") then return end
    if GetNumGroupMembers() >= 5 then return end
    local role = (rec and rec.role) or "TANK"
    if not NeededRoles()[role] then return end

    db.invited[key] = { time = time(), role = role, dungeon = MyListing() }
    InvitePlayer(sender)
    Print("Auto-invited " .. key .. " (replied to your ask).")
end

---------------------------------------------------------------------------
-- Control bar attached under the Looking For Group window
---------------------------------------------------------------------------
local bar, panel
local roleButtons = {}

local function SetRoleIcon(tex, role)
    tex:SetTexture(ROLE_TEX)
    tex:SetTexCoord(unpack(ROLE_COORDS[role]))
end

local function UpdateBar()
    if not bar then return end
    local need = NeededRoles()
    for _, r in ipairs(ROLE_ORDER) do
        local b = roleButtons[r]
        b.icon:SetDesaturated(not need[r])
        b.icon:SetAlpha(need[r] and 1 or 0.35)
    end
    local me, sure = MyRole()
    SetRoleIcon(bar.me.icon, me)
    if db.myRole == "AUTO" then
        bar.me.tag:SetText(sure and "A" or "?")
    else
        bar.me.tag:SetText("")
    end
    bar.auto:SetChecked(db.autoNeed)
    bar.only:SetChecked(db.onlyNeeded)
    bar.strict:SetChecked(db.strictLevel)
    if UpdateAskButton then UpdateAskButton() end
end

-- A setting changed (you clicked something): re-sort and redraw the list now.
local function Changed()
    Safe(UpdateBar)
    Resort(true)
end

-- Something happened in the game (group / listing / role changed): update quietly,
-- at most twice a second, and never force the window to redraw mid-search.
local quietPending = false
local function QuietUpdate()
    if quietPending then return end
    quietPending = true
    C_Timer.After(0.5, function()
        quietPending = false
        Safe(UpdateBar)
        Resort(false)
    end)
end

local function Tip(frame, text)
    frame:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText(text, 1, 1, 1, 1, true)
        GameTooltip:Show()
    end)
    frame:SetScript("OnLeave", GameTooltip_Hide)
end

local function Check(parent, label, tip, get, set)
    local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    cb:SetSize(20, 20)
    local fs = cb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    fs:SetPoint("LEFT", cb, "RIGHT", 0, 0)
    fs:SetText(label)
    cb.label = fs
    cb:SetChecked(get())
    cb:SetScript("OnClick", function(self) set(self:GetChecked() and true or false) Changed() end)
    if tip then Tip(cb, tip) end
    return cb
end

local function Edit(parent, label, width, key, x, y)
    local fs = parent:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    fs:SetPoint("TOPLEFT", x, y)
    fs:SetText(label)
    local eb = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    eb:SetAutoFocus(false)
    eb:SetSize(width, 18)
    eb:SetPoint("LEFT", fs, "RIGHT", 8, 0)
    eb:SetText(db[key] or "")
    local function save(self) db[key] = self:GetText() or "" Changed() end
    eb:SetScript("OnEnterPressed", function(self) save(self) self:ClearFocus() end)
    eb:SetScript("OnEscapePressed", function(self) self:SetText(db[key] or "") self:ClearFocus() end)
    eb:SetScript("OnEditFocusLost", save)
    return eb
end

local function BuildPanel(host)
    panel = CreateFrame("Frame", nil, bar, BackdropTemplateMixin and "BackdropTemplate" or nil)
    panel:SetPoint("TOPLEFT", bar, "BOTTOMLEFT", 0, 2)
    panel:SetPoint("TOPRIGHT", bar, "BOTTOMRIGHT", 0, 2)
    panel:SetHeight(180)
    if panel.SetBackdrop then
        panel:SetBackdrop({
            bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background-Dark",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
            tile = true, tileSize = 16, edgeSize = 12,
            insets = { left = 3, right = 3, top = 3, bottom = 3 },
        })
    end
    panel:Hide()

    local msg = Edit(panel, "Whisper:", 300, "message", 10, -12)
    msg:SetMaxLetters(255)
    Tip(msg, "Placeholders: {first} {name} {role} {dungeon} {level} {note}")

    local w = Check(panel, "Send", "Whisper everyone you invite (Group Invite button, /invite, right-click, auto-invite). "
        .. "Includes their role and the dungeon when known.",
        function() return db.whisper end, function(v) db.whisper = v end)
    w:SetPoint("LEFT", msg, "RIGHT", 6, 0)
    local nt = Check(panel, "+ note", "Add your listing's note to the invite whisper, "
        .. "e.g. 'Hand of Justice reserved'. Or put {note} in the text yourself.",
        function() return db.includeNote end, function(v) db.includeNote = v end)
    nt:SetPoint("LEFT", w.label, "RIGHT", 8, 0)

    Edit(panel, "Lvl", 28, "minLevel", 10, -38)
    Edit(panel, "to", 28, "maxLevel", 90, -38)
    Edit(panel, "Note has:", 60, "include", 160, -38)
    Edit(panel, "not:", 60, "exclude", 300, -38)

    local hide = Check(panel, "Hide players I invited (" .. db.hideInvitedMin .. " min)", nil,
        function() return db.hideInvited end, function(v) db.hideInvited = v end)
    hide:SetPoint("TOPLEFT", 6, -58)

    local poach = Check(panel, "Groups with a role I need", "When you lead a group, also list groups that "
        .. "have someone in a role you need (e.g. a tank), so you can message them.",
        function() return db.poach end, function(v) db.poach = v end)
    poach:SetPoint("LEFT", hide.label, "RIGHT", 14, 0)
    AddSecureRefresh(hide, true)
    AddSecureRefresh(poach, true)

    local alert = Check(panel, "Alert", "Sound and on-screen message when a new player you need appears. "
        .. "New listings only show up after the window refreshes: bind "
        .. "'Refresh Group Finder' (Key Bindings > AddOns) to refresh in one press.",
        function() return db.alert end, function(v) db.alert = v end)
    alert:SetPoint("LEFT", poach.label, "RIGHT", 14, 0)

    local dun = Edit(panel, "Dungeon if not listed:", 140, "dungeon", 10, -86)

    local askT = Edit(panel, "Ask tank:", 330, "askTank", 10, -110)
    askT:SetMaxLetters(255)
    Tip(askT, "Sent to a tank in another group when you click Ask. {first} {role} {dungeon}")
    local askL = Edit(panel, "Ask leader:", 320, "askLeader", 10, -134)

    local alertLbl = panel:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    alertLbl:SetPoint("TOPLEFT", 10, -160)
    alertLbl:SetText("Alert me for:")
    local prevA = alertLbl
    for _, r in ipairs(ROLE_ORDER) do
        local cb = Check(panel, ROLE_NAME[r], "Play the alert when a new " .. ROLE_NAME[r] .. " you need lists.",
            function() return db.alertRoles[r] end, function(v) db.alertRoles[r] = v end)
        cb:SetPoint("LEFT", prevA, "RIGHT", 8, 0)
        prevA = cb.label
    end
    askL:SetMaxLetters(255)
    Tip(askL, "Used when the tank's name isn't visible, so the message goes to the group leader.")

    local auto = Check(panel, "Auto-invite yes", "Invite people who reply yes / inv / sure to your Ask "
        .. "(only while you still need that role and lead the group).",
        function() return db.autoInvite end, function(v) db.autoInvite = v end)
    auto:SetPoint("LEFT", dun, "RIGHT", 14, 0)
    Tip(dun, "Used in the whisper only when you have no listing and the player's listing has no dungeon.")
end

---------------------------------------------------------------------------
-- Row badges: "Messaged 5m", "Invited", "Said no" next to people you contacted.
-- Reads which names are on screen and lays our own labels over the rows; the
-- game's rows themselves are never changed.
---------------------------------------------------------------------------
local badgeHost, badgePool, badgeBoxes, lastBoxScan = nil, {}, {}, 0

local function StripCodes(t)
    return (t:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("|T.-|t", ""))
end

local function GetBadge(i)
    local b = badgePool[i]
    if not b then
        b = CreateFrame("Frame", nil, badgeHost)
        b:SetSize(96, 16)
        b.bg = b:CreateTexture(nil, "BACKGROUND")
        b.bg:SetAllPoints()
        b.bg:SetColorTexture(0, 0, 0, 0.65)
        b.text = b:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        b.text:SetPoint("CENTER")
        badgePool[i] = b
    end
    return b
end

local function BadgeText(c)
    local mins = math.floor((time() - (c.time or time())) / 60)
    local ago = mins < 1 and "now" or (mins .. "m ago")
    if c.declined then return "|cffff6060Said no|r " .. ago end
    if c.invited then return "|cff7fd88fInvited|r " .. ago end
    if c.replied then return "|cffffd100Replied|r " .. ago end
    return "|cff9fc4ffMessaged|r " .. ago
end

local function RowTexts(row, out)
    for _, r in ipairs({ row:GetRegions() }) do
        if r:GetObjectType() == "FontString" then
            local t = r:GetText()
            if t then out[#out + 1] = StripCodes(t) end
        end
    end
    for _, child in ipairs({ row:GetChildren() }) do
        for _, r in ipairs({ child:GetRegions() }) do
            if r:GetObjectType() == "FontString" then
                local t = r:GetText()
                if t then out[#out + 1] = StripCodes(t) end
            end
        end
    end
end

local askPool = {}

local function GetAskButton(i)
    local b = askPool[i]
    if not b then
        b = CreateFrame("Button", nil, badgeHost, "UIPanelButtonTemplate")
        b:SetSize(92, 20)
        b:SetScript("OnClick", function(self)
            if self.group then
                AskGroup(self.group)
                self:SetEnabled(false)
                self:SetText("Asked")
            end
        end)
        b:SetScript("OnEnter", function(self)
            local g = self.group
            if not g then return end
            GameTooltip:SetOwner(self, "ANCHOR_LEFT")
            local to, msg = AskMessage({ tank = g.member, leader = g.leader, role = g.role })
            GameTooltip:SetText("Steal " .. ROLE_NAME[g.role] .. ": message " .. StripRealm(to), 1, 1, 1)
            if not g.member then
                GameTooltip:AddLine("Their " .. ROLE_NAME[g.role] .. "'s name isn't visible, so this goes to the leader.", 1, 0.8, 0.3, true)
            end
            GameTooltip:AddLine(msg, 0.9, 0.9, 0.9, true)
            GameTooltip:Show()
        end)
        b:SetScript("OnLeave", GameTooltip_Hide)
        askPool[i] = b
    end
    return b
end

local badgeStats = { rows = 0, asks = 0, badges = 0 }

-- Climb from the frame that holds a name to the whole row: the first ancestor that is
-- most of the window's width.
local function RowOf(f, host)
    local hw = host:GetWidth() or 0
    local cur = f
    for _ = 1, 8 do
        if not cur or cur == host then return nil end
        local w = cur:GetWidth() or 0
        if w >= hw * 0.6 then return cur end
        cur = cur:GetParent()
    end
    return nil
end

local function UpdateBadges()
    for _, b in ipairs(badgePool) do b:Hide() end
    for _, b in ipairs(askPool) do b:Hide() end
    if paused or not db or not bar or not bar.host or not bar.host:IsVisible() then return end
    local host = bar.host
    local hostTop, hostBottom = host:GetTop(), host:GetBottom()
    if not hostTop or not hostBottom then return end
    local leading = Context().leading
    local used, askUsed = 0, 0
    local done = {}
    badgeStats.rows, badgeStats.asks, badgeStats.badges = 0, 0, 0

    local function consider(fs, owner)
        local t = fs:GetText()
        if not t or t == "" then return end
        t = StripCodes(t)
        local key = ContactKey(t)
        local c = db.showBadges and GetContact(t) or nil
        local g = (leading and db.rowAsk) and groupAsk[key] or nil
        if g and GetTime() - g.t > 600 then g = nil end
        if not c and not g then return end
        local row = RowOf(owner, host)
        if not row or done[row] then return end
        local rt, rb = row:GetTop(), row:GetBottom()
        -- skip rows scrolled out of the list area (header ~60px, buttons ~40px)
        if not rt or not rb or rt > hostTop - 50 or rb < hostBottom + 35 then return end
        done[row] = true
        badgeStats.rows = badgeStats.rows + 1
        if c then
            used = used + 1
            badgeStats.badges = badgeStats.badges + 1
            local bd = GetBadge(used)
            bd:ClearAllPoints()
            bd:SetPoint("TOPRIGHT", row, "TOPRIGHT", -8, -6)
            bd.text:SetText(BadgeText(c))
            bd:SetWidth(bd.text:GetStringWidth() + 12)
            bd:Show()
        end
        if g then
            askUsed = askUsed + 1
            badgeStats.asks = badgeStats.asks + 1
            local ab = GetAskButton(askUsed)
            ab.group = g
            ab:ClearAllPoints()
            ab:SetPoint("BOTTOMRIGHT", row, "BOTTOMRIGHT", -8, 6)
            local asked = RecentlyAsked(g.member or g.leader)
            ab:SetText(asked and "Asked" or ("Steal " .. ROLE_NAME[g.role]))
            ab:SetEnabled(not asked)
            ab:Show()
        end
    end

    local function walk(f, depth)
        if depth > 14 or not f:IsVisible() then return end
        for _, r in ipairs({ f:GetRegions() }) do
            if r:GetObjectType() == "FontString" and r:IsVisible() then consider(r, f) end
        end
        for _, child in ipairs({ f:GetChildren() }) do walk(child, depth + 1) end
    end
    walk(host, 0)
end

local function InitBadges(host)
    badgeHost = CreateFrame("Frame", nil, UIParent)
    -- A layer above every normal window, so the game raising the LFG window can't cover our buttons.
    badgeHost:SetFrameStrata("FULLSCREEN_DIALOG")
    badgeHost:SetFrameLevel(10)
    badgeHost:SetSize(1, 1)
    badgeHost:SetPoint("TOPLEFT", UIParent, "TOPLEFT")
    local elapsed = 0
    badgeHost:SetScript("OnUpdate", function(_, dt)
        elapsed = elapsed + dt
        if elapsed < 0.3 then return end
        elapsed = 0
        Safe(UpdateBadges)
    end)
end

local function BuildBar(host)
    -- Parented to UIParent (not the LFG window) so none of our code runs inside the window's own Show.
    bar = CreateFrame("Frame", "ForeverGroupPrioritizerBar", UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
    bar:SetFrameStrata(host:GetFrameStrata())
    bar:SetFrameLevel(host:GetFrameLevel() + 10)
    host:HookScript("OnShow", function()
        if InCombatLockdown() then bar.syncAfterCombat = true return end
        bar:Show()
        C_Timer.After(0, function() SetRefreshTarget() LayoutSecure() end)
    end)
    host:HookScript("OnHide", function()
        if InCombatLockdown() then bar.syncAfterCombat = true return end
        bar:Hide()
    end)
    bar.host = host
    bar:SetPoint("TOPLEFT", host, "BOTTOMLEFT", 4, 4)
    bar:SetPoint("TOPRIGHT", host, "BOTTOMRIGHT", -4, 4)
    bar:SetHeight(30)
    if bar.SetBackdrop then
        bar:SetBackdrop({
            bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background-Dark",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
            tile = true, tileSize = 16, edgeSize = 12,
            insets = { left = 3, right = 3, top = 3, bottom = 3 },
        })
    end

    local label = bar:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    label:SetPoint("LEFT", 10, 0)
    label:SetText("Need:")

    local prev = label
    for _, r in ipairs(ROLE_ORDER) do
        local b = CreateFrame("Button", nil, bar)
        b:SetSize(20, 20)
        b:SetPoint("LEFT", prev, "RIGHT", 4, 0)
        b.icon = b:CreateTexture(nil, "ARTWORK")
        b.icon:SetAllPoints()
        SetRoleIcon(b.icon, r)
        b:SetScript("OnClick", function()
            if db.autoNeed then
                Print("Turn off Auto to pick roles yourself.")
                return
            end
            db.need[r] = not db.need[r]
            Changed()
        end)
        Tip(b, ROLE_NAME[r] .. ": lit = needed. Players who can fill a needed role are listed first.")
        roleButtons[r] = b
        AddSecureRefresh(b, false)
        prev = b
    end

    bar.auto = Check(bar, "Auto", "Work out needed roles from your group (1 tank, 1 healer, 3 DPS). "
        .. "Uses assigned roles, or the role you invited someone as.",
        function() return db.autoNeed end, function(v) db.autoNeed = v end)
    bar.auto:SetPoint("LEFT", prev, "RIGHT", 6, 0)

    local meLabel = bar:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    meLabel:SetPoint("LEFT", bar.auto.label, "RIGHT", 10, 0)
    meLabel:SetText("Me:")
    local me = CreateFrame("Button", nil, bar)
    me:SetSize(20, 20)
    me:SetPoint("LEFT", meLabel, "RIGHT", 4, 0)
    me.icon = me:CreateTexture(nil, "ARTWORK")
    me.icon:SetAllPoints()
    me.tag = me:CreateFontString(nil, "OVERLAY", "NumberFontNormalSmall")
    me.tag:SetPoint("BOTTOMRIGHT", 3, -2)
    me:SetScript("OnClick", function()
        local nextRole = { AUTO = "TANK", TANK = "HEALER", HEALER = "DAMAGER", DAMAGER = "AUTO" }
        db.myRole = nextRole[db.myRole] or "AUTO"
        Changed()
    end)
    Tip(me, "Your role. A = read from your listing, ? = couldn't tell. Click to set Tank, Healer, DPS or back to Auto. "
        .. "When you're solo, groups with an open slot for it are listed first.")
    bar.me = me
    AddSecureRefresh(me, false)

    bar.only = Check(bar, "Needed only", "On: when you lead a group, only players who fill a needed role are shown "
        .. "(other groups are hidden). When solo, only groups with a slot for your role are shown. "
        .. "Off: everyone is shown, best matches first.",
        function() return db.onlyNeeded end, function(v) db.onlyNeeded = v end)
    bar.only:SetPoint("LEFT", me, "RIGHT", 8, 0)

    bar.strict = Check(bar, "Level fit", "Hide players outside the dungeon's suggested level range.",
        function() return db.strictLevel end, function(v) db.strictLevel = v end)
    bar.strict:SetPoint("LEFT", bar.only.label, "RIGHT", 6, 0)
    AddSecureRefresh(bar.auto, true)
    AddSecureRefresh(bar.only, true)
    AddSecureRefresh(bar.strict, true)

    local gear = CreateFrame("Button", nil, bar)
    gear:SetSize(18, 18)
    gear:SetPoint("RIGHT", -8, 0)
    gear:SetNormalTexture("Interface\\Buttons\\UI-OptionsButton")
    gear:SetHighlightTexture("Interface\\Buttons\\UI-OptionsButton", "ADD")
    gear:SetScript("OnClick", function()
        if InCombatLockdown() then Print("Options open after combat.") return end
        panel:SetShown(not panel:IsShown())
        C_Timer.After(0, LayoutSecure)
    end)

    local ask = CreateFrame("Button", nil, bar, "UIPanelButtonTemplate")
    ask:SetSize(58, 20)
    ask:SetPoint("RIGHT", gear, "LEFT", -6, 0)
    ask:SetScript("OnClick", AskNext)
    ask:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        local t, n = NextAskTarget()
        if t then
            local to, msg = AskMessage(t)
            GameTooltip:SetText(("Ask %s (%d left)"):format(StripRealm(to), n), 1, 1, 1)
            if not t.tank then
                GameTooltip:AddLine("Their tank's name isn't visible, so this goes to the group leader.", 1, 0.8, 0.3, true)
            end
            GameTooltip:AddLine(msg, 0.9, 0.9, 0.9, true)
            GameTooltip:AddLine("One click sends one whisper. Each person is asked once per "
                .. db.askCooldownMin .. " min.", 0.5, 0.5, 0.5, true)
        else
            GameTooltip:SetText("No groups with a role you need right now.", 1, 1, 1, 1, true)
        end
        GameTooltip:Show()
    end)
    ask:SetScript("OnLeave", GameTooltip_Hide)
    bar.ask = ask

    UpdateAskButton = function()
        if not bar or not bar.ask then return end
        local show = db.poach and (IsInGroup() or Try(LFG.GetActiveEntryInfo) ~= nil)
        bar.ask:SetShown(show)
        if not show then return end
        local _, n = NextAskTarget()
        bar.ask:SetText("Ask " .. n)
        bar.ask:SetEnabled(n > 0)
    end
    Tip(gear, "More options: whisper text, level range, note filters.")

    BuildPanel(host)
    bar:SetScript("OnShow", function()
        C_Timer.After(0, function() Safe(function() Invalidate() UpdateBar() end) end)
    end)
    bar:SetShown(host:IsShown())
    C_Timer.After(0, function() SetRefreshTarget() LayoutSecure() end)
    InitBadges(host)
    UpdateBar()
end

local HOST_FRAMES = { "LFGParentFrame", "LFGBrowseFrame", "LFGListFrame", "PVEFrame", "GroupFinderFrame" }

local function AttachBar()
    if bar then return end
    for _, fname in ipairs(HOST_FRAMES) do
        local f = _G[fname]
        if type(f) == "table" and f.GetObjectType then
            BuildBar(f)
            return
        end
    end
end

---------------------------------------------------------------------------
-- Debug
---------------------------------------------------------------------------
local function Dump(label, v)
    if type(v) ~= "table" then Print(label .. " = " .. tostring(v)) return end
    local parts = {}
    for k, val in pairs(v) do
        if type(val) == "table" then
            local sub = {}
            for k2, v2 in pairs(val) do sub[#sub + 1] = tostring(k2) .. "=" .. tostring(v2) end
            parts[#parts + 1] = tostring(k) .. "={" .. table.concat(sub, ",") .. "}"
        else
            parts[#parts + 1] = tostring(k) .. "=" .. tostring(val)
        end
    end
    Print(label .. ": " .. table.concat(parts, "  "))
end

local function Debug()
    Print("Errors caught: " .. errorsSeen .. (lastError and (" | last: " .. lastError) or ""))
    Print("Blocked actions blamed on this addon: " .. blockedCount .. (lastBlocked and (" | last: " .. lastBlocked) or ""))
    Print("Paused: " .. tostring(paused))
    local ga = 0
    for _ in pairs(groupAsk) do ga = ga + 1 end
    Print(("Row overlay: %d groups with a needed role known, %d rows matched, %d Steal buttons, %d badges"):format(
        ga, badgeStats.rows, badgeStats.asks, badgeStats.badges))
    Print("Sort hook: " .. tostring(hookedSort or "NONE FOUND") .. " (ran " .. stats.hookCalls .. "x)")
    Print("List boxes hooked: " .. #boxes .. " (sorted " .. stats.boxSorts .. "x)")
    Print(("Listings scored: %d, with roles read: %d"):format(stats.scored, stats.withRoles))
    local me, sure = MyRole()
    local need = NeededRoles()
    Print(("Me: %s (%s) | Need: tank=%s healer=%s dps=%s"):format(me, sure and "detected" or "guess",
        tostring(need.TANK), tostring(need.HEALER), tostring(need.DAMAGER)))
    Dump("GetRoles", Try(LFG.GetRoles))
    for _, box in ipairs(boxes) do
        local dp = box:GetDataProvider()
        if type(dp) == "table" then
            local first
            if dp.GetRootNode then
                local root = dp:GetRootNode()
                local n = root and root.GetNodes and root:GetNodes()[1]
                Dump("Tree node 1", n and n.GetData and n:GetData())
                local kids = n and n.GetNodes and n:GetNodes()
                if kids and kids[1] then first = kids[1].GetData and kids[1]:GetData() end
            elseif dp.Find then
                first = dp:Find(1)
            end
            Dump("Row data", first)
        end
    end
    for _, fname in ipairs(HOST_FRAMES) do
        if _G[fname] then Print("Frame found: " .. fname) end
    end
    local found = {}
    for k, v in pairs(_G) do
        if type(k) == "string" and type(v) == "function"
            and (k:find("^LFGBrowse") or k:find("SearchResult") or k:find("^LFGList")) then
            found[#found + 1] = k
        end
    end
    table.sort(found)
    Print("LFG functions: " .. table.concat(found, ", "))
    local a, b = Try(LFG.GetSearchResults)
    local ids = type(b) == "table" and b or (type(a) == "table" and a) or {}
    Print("Search results: " .. #ids)
    -- show one solo player and one group
    local shownSolo, shownGroup
    for _, id in ipairs(ids) do
        local info = Try(LFG.GetSearchResultInfo, id)
        local n = type(info) == "table" and info.numMembers or 1
        if (n == 1 and not shownSolo) or (n > 1 and not shownGroup) then
            if n == 1 then shownSolo = true else shownGroup = true end
            Dump("Info", info)
            Dump("PlayerInfo", Try(LFG.GetSearchResultPlayerInfo, id, 1))
            Dump("LeaderInfo", Try(LFG.GetSearchResultLeaderInfo, id))
            Dump("MemberCounts", Try(LFG.GetSearchResultMemberCounts, id))
        end
        if shownSolo and shownGroup then break end
    end
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("GROUP_ROSTER_UPDATE")
pcall(ev.RegisterEvent, ev, "LFG_LIST_ACTIVE_ENTRY_UPDATE")
pcall(ev.RegisterEvent, ev, "LFG_LIST_ROLE_UPDATE")
pcall(ev.RegisterEvent, ev, "PLAYER_ROLES_ASSIGNED")
pcall(ev.RegisterEvent, ev, "PLAYER_TALENT_UPDATE")
pcall(ev.RegisterEvent, ev, "ACTIVE_TALENT_GROUP_CHANGED")
ev:RegisterEvent("CHAT_MSG_WHISPER")
ev:RegisterEvent("CHAT_MSG_WHISPER_INFORM")
ev:RegisterEvent("CHAT_MSG_SYSTEM")
ev:RegisterEvent("PLAYER_REGEN_ENABLED")
ev:RegisterEvent("PLAYER_LOGOUT")
pcall(ev.RegisterEvent, ev, "ADDON_ACTION_BLOCKED")
pcall(ev.RegisterEvent, ev, "ADDON_ACTION_FORBIDDEN")

ev:SetScript("OnEvent", function(_, event, arg1, arg2)
    if event == "CHAT_MSG_WHISPER" then
        if db then OnWhisper(arg1, arg2) end
        return
    end
    if event == "CHAT_MSG_WHISPER_INFORM" then          -- a whisper YOU sent
        if db then NoteContact(arg2, "messaged") end
        return
    end
    if event == "LFG_LIST_ACTIVE_ENTRY_UPDATE" and db then
        local has = Try(LFG.GetActiveEntryInfo) ~= nil
        if has and not db.hadEntry then db.runStart = time() end   -- new listing = new run
        db.hadEntry = has
    end
    if event == "CHAT_MSG_SYSTEM" then
        if db then OnSystemMessage(arg1) end
        return
    end
    if event == "ADDON_LOADED" and arg1 == ADDON_NAME then
        FGP_DB = FGP_DB or {}
        db = FGP_DB
        CopyDefaults(DEFAULTS, db)
        if not db.v2 then db.myRole = "AUTO" db.v2 = true end
        if not db.v3 then db.onlyNeeded = true db.v3 = true end
        if not db.v4 then db.poach = true db.v4 = true end   -- show groups with a tank (for the row Ask buttons)
        local now = time()
        for name, rec in pairs(db.invited) do
            if type(rec) ~= "table" or now - (rec.time or 0) > 86400 then db.invited[name] = nil end
        end
        for name, rec in pairs(db.contacts) do
            if type(rec) ~= "table" or now - (rec.time or 0) > 86400 then db.contacts[name] = nil end
        end
        for name, rec in pairs(db.asked) do
            if type(rec) ~= "table" or now - (rec.time or 0) > 86400 then db.asked[name] = nil end
        end
        HookInvites()
    end
    if not db then return end
    if event == "ADDON_ACTION_BLOCKED" or event == "ADDON_ACTION_FORBIDDEN" then
        if arg1 == ADDON_NAME then
            blockedCount = blockedCount + 1
            lastBlocked = tostring(arg2)
            if lastBlocked:find("Role") and not db.autoRoleBlocked then
                db.autoRoleBlocked = true
                Print("The game doesn't let addons set your LFG role, so auto-role is off. Tick Healer in the listing tab.")
            end
        end
        return
    end
    if event == "PLAYER_LOGOUT" then
        if db and db.charKey then
            db.chars[db.charKey] = { myRole = db.myRole, listRole = db.listRole }
        end
        return
    end
    if event == "PLAYER_REGEN_ENABLED" then
        if bar and bar.syncAfterCombat then
            bar.syncAfterCombat = nil
            bar:SetShown(bar.host:IsShown())
        end
        SetRefreshTarget()
        LayoutSecure()
        return
    end
    if event == "PLAYER_TALENT_UPDATE" or event == "ACTIVE_TALENT_GROUP_CHANGED" then
        C_Timer.After(2, function() if not db.autoRoleBlocked then Safe(ApplyListRole) end end)
        return
    end
    if event == "PLAYER_LOGIN" then
        -- Role settings belong to each character, not the whole account.
        local key = (UnitName("player") or "?") .. "-" .. (GetRealmName() or "?")
        db.chars = db.chars or {}
        if not db.v5 then                 -- old account-wide role lock: don't apply it to every character
            db.v5 = true
            if db.listRole then
                Print("Role lock is now per character. Type /fgp role healer again on your healer.")
            end
            db.listRole, db.myRole = nil, "AUTO"
        end
        local c = db.chars[key] or {}
        db.myRole = c.myRole or "AUTO"
        db.listRole = c.listRole
        db.charKey = key
        C_Timer.After(5, function() if not db.autoRoleBlocked then Safe(ApplyListRole) end end)
    end
    if event == "ADDON_LOADED" or event == "PLAYER_LOGIN" then
        HookSort()      -- the Group Finder may load on demand
        AttachBar()
    else
        QuietUpdate()   -- group or listing changed: needs may have changed
    end
end)

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------
SLASH_FOREVERGROUPPRIORITIZER1 = "/fgp"
SlashCmdList.FOREVERGROUPPRIORITIZER = function(input)
    local cmd, rest = (input or ""):match("^%s*(%S*)%s*(.-)%s*$")
    cmd = (cmd or ""):lower()
    if cmd == "debug" then
        Debug()
    elseif cmd == "comp" then
        local t, h, d = rest:match("(%d+)%s+(%d+)%s+(%d+)")
        if t then db.comp.TANK, db.comp.HEALER, db.comp.DAMAGER = tonumber(t), tonumber(h), tonumber(d) end
        Print(("Target group: %d tank, %d healer, %d DPS"):format(db.comp.TANK, db.comp.HEALER, db.comp.DAMAGER))
        Changed()
    elseif cmd == "block" and rest ~= "" then
        db.blacklist[StripRealm(rest)] = true
        Print(rest .. " hidden from the list.")
        Changed()
    elseif cmd == "unblock" then
        db.blacklist[StripRealm(rest)] = nil
        Print(rest .. " removed from blacklist.")
        Changed()
    elseif cmd == "rolelog" then
        if not db.roleLog or #db.roleLog == 0 then
            Print("No role changes recorded yet. Current role: " .. CurrentRoleText())
        else
            Print("Recent LFG role changes (newest first):")
            for _, e in ipairs(db.roleLog) do
                Print(("  %s  %s -> %s  [%s%s]"):format(e.t, e.from, e.to, e.event, e.who and (", by " .. e.who) or ""))
            end
        end
    elseif cmd == "newrun" then
        db.runStart = time()
        Print("Started a new run: contact badges cleared.")
    elseif cmd == "askbuttons" then
        db.rowAsk = not db.rowAsk
        Print("'Ask tank' buttons on group rows " .. (db.rowAsk and "on" or "off") .. ".")
    elseif cmd == "badges" then
        db.showBadges = not db.showBadges
        Print("Contact badges " .. (db.showBadges and "on" or "off") .. ".")
    elseif cmd == "pause" then
        paused = not paused
        Print(paused and "Paused: the LFG window works exactly as without the addon. /fgp pause again to resume."
            or "Resumed.")
        if not paused then Changed() end
    elseif cmd == "role" then
        local map = { tank = "TANK", healer = "HEALER", heal = "HEALER", dps = "DAMAGER", damage = "DAMAGER" }
        local r = map[rest:lower()]
        if rest:lower() == "off" then
            db.listRole = nil
            Print("LFG role is no longer forced.")
        elseif r then
            db.listRole = r
            db.autoRoleBlocked = nil
            ApplyListRole(true)
            Changed()
        else
            Print("Usage: /fgp role healer | tank | dps | off  (now: " .. (db.listRole and ROLE_NAME[db.listRole] or "off") .. ")")
        end
    elseif cmd == "testwhisper" then
        local n = rest ~= "" and rest or "Testy McTest"
        Print("Pretending you invited " .. n .. " (no whisper is actually sent):")
        local saved = SendWhisper
        SendWhisper = function(m, t) Print("  to " .. t .. ": " .. m) end
        lastWhisper[StripRealm(n):lower()] = nil
        OnSystemMessage((ERR_INVITE_PLAYER_S or "You have invited %s to join your group."):format(n))
        SendWhisper = saved
    elseif cmd == "ask" then
        AskNext()
    elseif cmd == "refresh" or cmd == "macro" then
        RefreshMacroHelp()
    elseif cmd == "reset" then
        wipe(db.invited)
        Print("Invite history cleared.")
        Changed()
    else
        Print("Controls are on the bar under the Looking For Group window.")
        Print("/fgp comp <tanks> <healers> <dps> - target group, default 1 1 3")
        Print("/fgp block <name> / unblock <name> - hide or show a player")
        Print("/fgp reset - clear invite history")
        Print("/fgp ask - ask the next tank in another group (same as the Ask button)")
        Print("/fgp role healer - always list yourself as Healer (or tank / dps / off)")
        Print("/fgp rolelog - show what changed your LFG role, and when")
        Print("/fgp pause - turn sorting off/on (to check whether the addon is involved)")
        Print("/fgp newrun - clear the 'Messaged / Invited / Said no' badges  |  /fgp badges - show/hide them")
        Print("/fgp macro - how to refresh the LFG list with one key")
        Print("/fgp debug - show what the Group Finder gives addons")
    end
end
