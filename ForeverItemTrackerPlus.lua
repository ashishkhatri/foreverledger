-- Forever Item Tracker PLUS: what each of your characters holds, and the last auction house price,
-- added to item and gold tooltips. Nothing else.

local ADDON = ...
local PREFIX = "|cff33ff99Forever Item Tracker PLUS|r: "
local STALE = 12 * 3600        -- scan age shown in red after this many seconds
local Hist = {}                -- price history (functions defined with the ledger)
Hist.ns = select(2, ...)       -- (RecipeSources.lua fills in where recipes come from)
local SERVER_COOLDOWN = 15 * 60 -- the server ignores full scans closer together than this

local DB, me, realm, priceKey
local bankOpen, ahOpen, scanning, awaiting, ticker
local merchantOpen, selling

local LOCS = { "bags", "bank", "mail", "equip" }
-- Flat white icons, tinted here: |Tpath:h:w:x:y:texW:texH:left:right:top:bottom:r:g:b|t
local function Tex(file, r, g, b)
    return string.format("|TInterface\\AddOns\\%s\\media\\%s:14:14:0:0:64:64:0:64:0:64:%d:%d:%d|t",
        ADDON, file, r, g, b)
end
local ICON = {
    bags  = Tex("bag",   230, 200, 140),
    bank  = Tex("bank",  200, 200, 210),
    mail  = Tex("mail",  150, 190, 230),
    equip = Tex("equip", 160, 210, 150),
}

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------
local function Msg(fmt, ...) print(PREFIX .. string.format(fmt, ...)) end

local Coin = GetCoinTextureString
    or (C_CurrencyInfo and C_CurrencyInfo.GetCoinTextureString)
    or function(c)
        return string.format("%dg %ds %dc", math.floor(c / 10000), math.floor(c % 10000 / 100), c % 100)
    end

-- Forever moved some globals into C_ namespaces; use whichever exists.
local ItemInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

local function LinkID(link) return link and tonumber(link:match("item:(%d+)")) end

local function Ago(s)
    if s < 60 then return "just now" end
    if s < 3600 then return string.format("%dm ago", math.floor(s / 60)) end
    if s < 86400 then return string.format("%dh %dm ago", math.floor(s / 3600), math.floor(s % 3600 / 60)) end
    return string.format("%dd %dh ago", math.floor(s / 86400), math.floor(s % 86400 / 3600))
end

local function Me()
    local c = DB.chars[me]
    if not c then
        c = { bags = {}, bank = {}, mail = {}, equip = {}, gold = 0 }
        DB.chars[me] = c
    end
    return c
end

local function ColoredName(c)
    local name = c.name or "?"
    local col = RAID_CLASS_COLORS and c.class and RAID_CLASS_COLORS[c.class]
    if col then
        name = string.format("|cff%02x%02x%02x%s|r", col.r * 255, col.g * 255, col.b * 255, name)
    end
    if c.realm ~= realm then name = name .. "|cff808080-" .. (c.realm or "?") .. "|r" end
    return name
end

local function SortedChars()
    local list = {}
    for k in pairs(DB.chars) do list[#list + 1] = k end
    table.sort(list, function(a, b)
        if a == me then return true elseif b == me then return false end
        return a < b
    end)
    return list
end

---------------------------------------------------------------------------
-- Inventory scanning
---------------------------------------------------------------------------
local CC = C_Container
local NumSlots = (CC and CC.GetContainerNumSlots) or GetContainerNumSlots

local function SlotItem(bag, slot)
    if CC and CC.GetContainerItemInfo then
        local info = CC.GetContainerItemInfo(bag, slot)
        if info then return info.itemID or LinkID(info.hyperlink), info.stackCount end
    else
        local _, count, _, _, _, _, link, _, _, id = GetContainerItemInfo(bag, slot)
        if link then return id or LinkID(link), count end
    end
end

-- Build the container lists from whatever the client defines, so extra slots
-- such as profession bags (Herb Pouch etc.) are included, not just bags 1-4.
local BAGS, BANK = {}, {}
do
    local seen = {}
    local function add(list, id)
        if type(id) == "number" and not seen[id] then
            seen[id] = true
            list[#list + 1] = id
        end
    end
    if Enum and Enum.BagIndex then
        for name, id in pairs(Enum.BagIndex) do
            add(name:lower():find("bank") and BANK or BAGS, id)
        end
    end
    local equipped = NUM_TOTAL_EQUIPPED_BAG_SLOTS or NUM_BAG_SLOTS or 4
    for i = 0, equipped do add(BAGS, i) end
    add(BAGS, KEYRING_CONTAINER)
    add(BANK, BANK_CONTAINER or -1)
    for i = equipped + 1, equipped + (NUM_BANKBAGSLOTS or 6) do add(BANK, i) end
    table.sort(BAGS)
    table.sort(BANK)
end

local BagInvID = (CC and CC.ContainerIDToInventoryID) or ContainerIDToInventoryID

local function Count(bags)
    local t = {}
    for _, bag in ipairs(bags) do
        -- the bag item itself, sitting in a bag slot (e.g. a Herb Pouch)
        if bag > 0 and BagInvID then
            local ok, inv = pcall(BagInvID, bag)
            local id = ok and inv and GetInventoryItemID("player", inv)
            if id then t[id] = (t[id] or 0) + 1 end
        end
        local ok, slots = pcall(NumSlots, bag)
        for slot = 1, (ok and slots or 0) do
            local id, n = SlotItem(bag, slot)
            if id then t[id] = (t[id] or 0) + (n or 1) end
        end
    end
    return t
end

local function ScanBags()
    local c = Me()
    c.bags = Count(BAGS)
    if bankOpen then c.bank = Count(BANK) end
end

local pending
local function QueueBags()
    if pending then return end
    pending = true
    C_Timer.After(0.3, function() pending = false; ScanBags() end)
end

---------------------------------------------------------------------------
-- Bank: move items that already exist on the other side
---------------------------------------------------------------------------
local UseItem = (CC and CC.UseContainerItem) or UseContainerItem
local function SlotLocked(bag, slot)
    if CC and CC.GetContainerItemInfo then
        local info = CC.GetContainerItemInfo(bag, slot)
        return info and info.isLocked
    end
    return select(3, GetContainerItemInfo(bag, slot))
end

-- Item IDs in a set of containers (contents only, not the bags themselves).
local function IDsIn(bags)
    local t = {}
    for _, bag in ipairs(bags) do
        local ok, slots = pcall(NumSlots, bag)
        for slot = 1, (ok and slots or 0) do
            local id = SlotItem(bag, slot)
            if id then t[id] = true end
        end
    end
    return t
end

local moving
local bankButtons
local function SetBankButtonsEnabled(on)
    if not bankButtons then return end
    for _, b in ipairs(bankButtons) do b:SetEnabled(on) end
end

-- Move items from the `from` containers to the other side. With onlyID, every
-- stack of that one item moves; otherwise every item whose ID the `to` side
-- already holds. The game moves an item to the other side when you "use" it
-- while the bank is open; one stack every 0.1s keeps the server from
-- rejecting moves.
local function MoveItems(from, to, verb, onlyID)
    if not bankOpen then Msg("open your bank first.") return end
    if moving then Msg("already moving items.") return end
    local want = not onlyID and IDsIn(to)
    local queue = {}
    for _, bag in ipairs(from) do
        if bag ~= KEYRING_CONTAINER then
            local ok, slots = pcall(NumSlots, bag)
            for slot = 1, (ok and slots or 0) do
                local id = SlotItem(bag, slot)
                if id and (id == onlyID or (want and want[id])) then
                    queue[#queue + 1] = { bag, slot, id }
                end
            end
        end
    end
    if #queue == 0 then
        if not onlyID then Msg("nothing to %s.", verb) end
        return
    end

    moving = true
    SetBankButtonsEnabled(false)
    local i = 1
    local ticker
    local function finish()
        if ticker then ticker:Cancel() end
        -- give the last moves a moment to land, then count what stayed behind
        C_Timer.After(0.6, function()
            moving = false
            SetBankButtonsEnabled(true)
            local stuck = 0
            for _, q in ipairs(queue) do
                if SlotItem(q[1], q[2]) == q[3] then stuck = stuck + 1 end
            end
            local moved = #queue - stuck
            local what = string.format("%d stack%s", moved, moved == 1 and "" or "s")
            if onlyID then
                local link = ItemInfo and select(2, ItemInfo(onlyID))
                if link then what = what .. " of " .. link end
            end
            Msg("%s %s%s", verb == "deposit" and "deposited" or "withdrew", what,
                stuck > 0 and string.format("; %d didn't fit.", stuck) or ".")
            QueueBags()
        end)
    end
    ticker = C_Timer.NewTicker(0.1, function()
        if not bankOpen then finish() return end
        local q = queue[i]
        if not q then finish() return end
        local bag, slot, id = q[1], q[2], q[3]
        if SlotLocked(bag, slot) then return end -- try this slot again next tick
        if SlotItem(bag, slot) == id then UseItem(bag, slot) end
        i = i + 1
    end)
end

-- Ctrl+click an item while the bank is open: every stack of it moves to the
-- other side. Bag and bank item buttons both route modified clicks through
-- HandleModifiedItemClick, so one hook covers both.
local BANKSET = {}
for _, id in ipairs(BANK) do BANKSET[id] = true end

local function ClickedBag(itemLocation)
    if itemLocation and itemLocation.IsBagAndSlot and itemLocation:IsBagAndSlot() then
        return (itemLocation:GetBagAndSlot())
    end
    local focus = (GetMouseFoci and GetMouseFoci()[1]) or (GetMouseFocus and GetMouseFocus())
    if not focus then return nil end
    if focus.GetBagID then return focus:GetBagID() end
    local parent = focus:GetParent()
    if not parent then return nil end
    if parent == BankFrame or parent == BankSlotsFrame then return BANK_CONTAINER or -1 end
    return parent.GetID and parent:GetID()
end

-- Ctrl+right-click an item in your bags at a vendor: every stack of it in
-- your bags is sold, one stack at a time, then the total is printed.
local function SellAll(id)
    if selling then return end
    local _, link, _, _, _, _, _, _, _, _, price = ItemInfo(id)
    if not price or price <= 0 then
        Msg("%s can't be sold to a vendor.", link or "that item")
        return
    end
    local queue = {}
    for _, bag in ipairs(BAGS) do
        local ok, slots = pcall(NumSlots, bag)
        for slot = 1, (ok and slots or 0) do
            if SlotItem(bag, slot) == id then queue[#queue + 1] = { bag, slot } end
        end
    end
    if #queue == 0 then return end
    selling = true
    local before = GetMoney()
    local i = 1
    local sellTicker
    local function finish()
        if sellTicker then sellTicker:Cancel() end
        -- sales land a moment after each click, so count only once the bags
        -- have settled: nothing locked and no change for half a second (or
        -- 4 seconds at most)
        local waited, lastLeft, still = 0, -1, 0
        local function report()
            local left, busy = 0, false
            for _, q in ipairs(queue) do
                if SlotItem(q[1], q[2]) == id then
                    left = left + 1
                    if SlotLocked(q[1], q[2]) then busy = true end
                end
            end
            still = (left == lastLeft and not busy) and still + 0.25 or 0
            lastLeft = left
            waited = waited + 0.25
            if left > 0 and still < 0.5 and waited < 4 then
                C_Timer.After(0.25, report)
                return
            end
            selling = false
            local sold = #queue - left
            local gained = GetMoney() - before
            Msg("sold %d stack%s of %s%s%s", sold, sold == 1 and "" or "s", link or "it",
                gained > 0 and (" for " .. Coin(gained)) or "",
                left > 0 and string.format("; %d not sold.", left) or ".")
            QueueBags()
        end
        C_Timer.After(0.25, report)
    end
    sellTicker = C_Timer.NewTicker(0.15, function()
        if not merchantOpen then finish() return end
        local q = queue[i]
        if not q then finish() return end
        if SlotLocked(q[1], q[2]) then return end    -- try again next tick
        if SlotItem(q[1], q[2]) == id then UseItem(q[1], q[2]) end
        i = i + 1
    end)
end

local function OnModifiedItemClick(link, itemLocation)
    if merchantOpen and IsControlKeyDown() and not IsShiftKeyDown() and not IsAltKeyDown()
        and GetMouseButtonClicked and GetMouseButtonClicked() == "RightButton" then
        local id = LinkID(link)
        local bag = id and ClickedBag(itemLocation)
        if bag and not BANKSET[bag] then
            if DressUpFrame and DressUpFrame:IsShown() and HideUIPanel then HideUIPanel(DressUpFrame) end
            SellAll(id)
        end
        return
    end
    if not bankOpen or not IsControlKeyDown() or IsShiftKeyDown() or IsAltKeyDown() then return end
    local id = LinkID(link)
    local bag = id and ClickedBag(itemLocation)
    if not bag then return end
    if DressUpFrame and DressUpFrame:IsShown() and HideUIPanel then HideUIPanel(DressUpFrame) end
    if BANKSET[bag] then
        MoveItems(BANK, BAGS, "withdraw", id)
    else
        MoveItems(BAGS, BANK, "deposit", id)
    end
end

-- Two buttons under the bank window, each with a picture of what it does:
-- bag -> bank (deposit) and bank -> bag (withdraw).
local function CreateBankButtons()
    local parent = BankFrame
    if not parent or bankButtons then return end
    local function Button(file, label, tip, onClick)
        local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
        b:SetSize(150, 26)
        b:SetText(string.format("|TInterface\\AddOns\\%s\\media\\%s:16:32:0:0:128:64:0:128:0:64|t  %s",
            ADDON, file, label))
        b:SetScript("OnClick", onClick)
        b:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
            GameTooltip:SetText(label, 1, 1, 1)
            GameTooltip:AddLine(tip, nil, nil, nil, true)
            GameTooltip:AddLine("Tip: Ctrl+click a single item to move every stack of just that item.", 0.6, 0.6, 0.6, true)
            GameTooltip:Show()
        end)
        b:SetScript("OnLeave", GameTooltip_Hide)
        return b
    end
    local dep = Button("deposit", "Deposit",
        "Move every item in your bags that your bank already has into the bank.",
        function() MoveItems(BAGS, BANK, "deposit") end)
    local wd = Button("withdraw", "Withdraw",
        "Move every item in your bank that your bags already have into your bags.",
        function() MoveItems(BANK, BAGS, "withdraw") end)
    dep:SetPoint("TOPRIGHT", parent, "BOTTOM", -3, -4)
    wd:SetPoint("TOPLEFT", parent, "BOTTOM", 3, -4)
    bankButtons = { dep, wd }
    SetBankButtonsEnabled(not moving)
end

local function ScanEquip()
    local t = {}
    for slot = 1, 19 do
        local id = GetInventoryItemID("player", slot)
        if id then t[id] = (t[id] or 0) + 1 end
    end
    Me().equip = t
end

local function ScanMail()
    local t = {}
    for i = 1, (GetInboxNumItems() or 0) do
        for a = 1, (ATTACHMENTS_MAX_RECEIVE or 12) do
            local id = LinkID(GetInboxItemLink(i, a))
            if id then
                local _, _, _, n = GetInboxItem(i, a)
                t[id] = (t[id] or 0) + ((type(n) == "number" and n > 0) and n or 1)
            end
        end
    end
    Me().mail = t
end

---------------------------------------------------------------------------
-- Auction house scanning
---------------------------------------------------------------------------
local function Prices()
    local p = DB.prices[priceKey]
    if not p then p = { items = {} }; DB.prices[priceKey] = p end
    return p
end

local function Accessors()
    if QueryAuctionItems then
        return function() return GetNumAuctionItems("list") end,
               function(i) return GetAuctionItemInfo("list", i) end
    end
    return C_AuctionHouse.GetNumReplicateItems,
           function(i) return C_AuctionHouse.GetReplicateItemInfo(i - 1) end
end

-- Progress indicator: one line of text and a thin bar just above the top edge
-- of the auction house window. It hides with the window.
local BAR_W = 220
local bar, waitTicker, scanStart

local function ProgressUI()
    if bar then return bar end
    local parent = AuctionHouseFrame or AuctionFrame
    if not parent then return nil end
    bar = CreateFrame("Frame", nil, parent)
    bar:SetSize(BAR_W, 20)
    bar:SetPoint("BOTTOM", parent, "TOP", 0, 6)
    bar.text = bar:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    bar.text:SetPoint("TOP")
    local track = bar:CreateTexture(nil, "BACKGROUND")
    track:SetColorTexture(1, 1, 1, 0.12)
    track:SetPoint("BOTTOMLEFT")
    track:SetPoint("BOTTOMRIGHT")
    track:SetHeight(3)
    bar.fill = bar:CreateTexture(nil, "ARTWORK")
    bar.fill:SetColorTexture(0.2, 1, 0.6, 0.9)
    bar.fill:SetPoint("BOTTOMLEFT")
    bar.fill:SetHeight(3)
    bar:Hide()
    return bar
end

-- frac: 0..1 fills the bar, nil hides the fill. hideAfter: seconds, or nil to stay.

local function ShowProgress(text, frac, hideAfter)
    local b = ProgressUI()
    if not b then return end
    b.text:SetText(text)
    if frac then
        b.fill:SetWidth(math.max(0.001, BAR_W * math.min(frac, 1)))
        b.fill:Show()
    else
        b.fill:Hide()
    end
    b:Show()
    b.token = (b.token or 0) + 1
    if hideAfter then
        local token = b.token
        C_Timer.After(hideAfter, function() if b.token == token then b:Hide() end end)
    end
end

local function StopWaiting()
    if waitTicker then waitTicker:Cancel(); waitTicker = nil end
end

local function Elapsed() return math.floor(GetTime() - (scanStart or GetTime()) + 0.5) end

local Comma = BreakUpLargeNumbers or tostring

-- Scan log: every step of the last scans, for /fitp scanlog
local scanLog = {}
local function Log(fmt, ...)
    local t = date("%H:%M:%S") .. (scanStart and string.format(" +%.0fs", GetTime() - scanStart) or "")
    local text = string.format(fmt, ...)
    -- the same message again: count it instead of adding a line
    local prev = scanLog[#scanLog]
    if prev and scanLog.lastText == text then
        scanLog.repeats = (scanLog.repeats or 1) + 1
        scanLog[#scanLog] = scanLog.lastLine .. string.format("  (x%d)", scanLog.repeats)
        return
    end
    scanLog.lastText, scanLog.repeats = text, 1
    scanLog.lastLine = t .. "  " .. text
    scanLog[#scanLog + 1] = scanLog.lastLine
    if #scanLog > 80 then table.remove(scanLog, 1) end
end

local function Process()
    StopWaiting()
    local getN, getInfo = Accessors()
    local n = getN() or 0
    Log("reading results: %d auctions", n)
    if n == 0 then
        scanning = false
        Msg("the scan came back empty.")
        ShowProgress("Scan came back empty", nil, 5)
        return
    end
    local items, byName, i, missing = {}, {}, 1, 0
    local function step()
        -- stop if the AH closed or a normal search replaced the results
        if not ahOpen or (getN() or 0) ~= n then
            Log("interrupted at %d/%d: AH open=%s, count now %s", i, n, tostring(ahOpen), tostring(getN()))
            scanning = false
            Msg("the scan was interrupted.")
            ShowProgress("Scan interrupted", nil, 5)
            return
        end
        ShowProgress(string.format("Scanning: reading auctions  %d%%", math.floor((i - 1) / n * 100)), (i - 1) / n)
        local last = math.min(i + 2499, n)
        for j = i, last do
            local iname, _, count, _, _, _, _, _, _, buyout, _, _, _, _, _, _, id, hasAll = getInfo(j)
            if hasAll == false then missing = missing + 1 end
            if iname and id and iname ~= "" then
                DB.itemNames[iname] = id
                if buyout and buyout > 0 then
                    local e = math.floor(buyout / math.max(count or 1, 1))
                    if not byName[iname] or e < byName[iname] then byName[iname] = e end
                end
            end
            if id and buyout and buyout > 0 then
                local each = math.floor(buyout / math.max(count or 1, 1))
                if not items[id] or each < items[id] then items[id] = each end
            end
        end
        i = last + 1
        if i <= n then
            C_Timer.After(0, step)
        else
            local p = Prices()
            p.items, p.byName, p.time = items, byName, time()
            Hist.Record(p, items, p.time)
            scanning = false
            local k = 0
            for _ in pairs(items) do k = k + 1 end
            Msg("scanned %d auctions (%d items).", n, k)
            Log("complete: %d auctions, %d items; %d entries lacked item info (each one asks the server)", n, k, missing)
            ShowProgress(string.format("Scan complete: %s auctions in %ds", Comma(n), Elapsed()), 1, 5)
        end
    end
    step()
end

local SCAN_TIMEOUT = 300
local OnScanDataRef                         -- set once OnScanData is defined below

local function TryScan(manual)
    if not ahOpen then return end
    if scanning then
        if manual then Msg("already scanning.") end
        return
    end
    local function why(text) if manual then Log("not started: %s", text) end end
    local p = Prices()
    -- the server quietly ignores a full scan asked for within 15 minutes of
    -- the last request (finished or not), and the auction house can then stay
    -- stuck until relog, so never ask sooner. p.asked survives reloads.
    local sinceAsk = p.asked and time() - p.asked
    if not manual then
        return                                  -- no automatic scans any more: Full Scan only
    elseif sinceAsk and sinceAsk < SERVER_COOLDOWN then
        local wait = math.ceil((SERVER_COOLDOWN - sinceAsk) / 60)
        Msg("the server allows one full scan every 15 minutes; try again in %d min.", wait)
        why("within the server's 15 minute cooldown")
        return
    end
    -- for a moment after the auction house opens (and while a search is in
    -- flight) it isn't taking requests, and a scan asked for then is dropped
    -- (it's busy like that a lot, briefly: so wait for it, up to 10 seconds,
    -- and then scan)
    if C_AuctionHouse and C_AuctionHouse.IsThrottledMessageSystemReady
        and not C_AuctionHouse.IsThrottledMessageSystemReady() then
        if manual and not Hist.scanWait then
            Hist.scanWait = GetTime()
            why("auction house busy; waiting to scan")
            C_Timer.NewTicker(0.2, function(t)
                local ready = C_AuctionHouse.IsThrottledMessageSystemReady()
                local gone = not (AuctionHouseFrame and AuctionHouseFrame:IsShown())
                if ready or gone or GetTime() - Hist.scanWait > 10 then
                    t:Cancel()
                    Hist.scanWait = nil
                    if gone then return end
                    if ready then TryScan(true) else
                        Msg("the auction house is busy; click Full Scan again in a moment.")
                    end
                end
            end)
        end
        return
    end
    local prevAsked = p.asked
    if QueryAuctionItems then
        local _, canAll = CanSendAuctionQuery()
        if not canAll then
            if manual then Msg("the server allows one full scan every 15 minutes; try again shortly.") end
            why("server says no full scan allowed yet")
            return
        end
        scanning, awaiting = true, true
        scanStart = GetTime()
        Log("asked the server (old API, QueryAuctionItems getAll)%s", manual and ", manual" or "")
        p.asked = time()
        QueryAuctionItems("", nil, nil, 0, false, nil, true, false, nil)
    elseif C_AuctionHouse and C_AuctionHouse.ReplicateItems then
        scanning, awaiting = true, true
        scanStart = GetTime()
        Log("asked the server (C_AuctionHouse.ReplicateItems)%s; items already there: %s",
            manual and ", manual" or "", tostring(C_AuctionHouse.GetNumReplicateItems()))
        p.asked = time()
        C_AuctionHouse.ReplicateItems()
    else
        why("no scan API found")
        return
    end
    Msg("scanning the auction house...")
    ShowProgress("Scanning: waiting for server  0s")
    StopWaiting()
    -- Don't rely only on the server's "results ready" event: watch the count
    -- of auctions received, and once it's stopped growing for 4 seconds,
    -- read them anyway.
    local getN = Accessors()
    local lastN, steady, sinceCheck = getN() or 0, 0, 0
    local startN = lastN
    waitTicker = C_Timer.NewTicker(0.25, function()
        local n = getN() or 0
        ShowProgress(n > startN and string.format("Scanning: receiving  %s auctions  %ds", Comma(n), Elapsed())
            or string.format("Scanning: waiting for server  %ds", Elapsed()))
        sinceCheck = sinceCheck + 0.25
        if sinceCheck < 1 then return end
        sinceCheck = 0
        -- nothing at all after 30 seconds: the server ignored the request.
        -- Stop, and don't count it toward the 15 minute wait.
        if awaiting and n == startN and Elapsed() >= 30 then
            awaiting, scanning = false, false
            p.asked = prevAsked
            StopWaiting()
            Msg("the server didn't respond to the scan; you can scan again now.")
            Log("no data after 30s: the server ignored the request")
            ShowProgress("Server didn't respond; you can scan again now", nil, 5)
            return
        end
        if n ~= lastN then
            Log("receiving: %d auctions so far", n)
            lastN, steady = n, 0
        elseif n > startN then
            steady = steady + 1
            if steady >= 4 and awaiting then
                Log("count steady at %d for 4s with no results event: reading them", n)
                OnScanDataRef("count steady")
            end
        end
    end)
    -- A big auction house can take the server a few minutes to send. Asking
    -- again restarts its work, so wait up to 5 minutes before giving up.
    local token = scanStart
    C_Timer.After(SCAN_TIMEOUT, function()
        if awaiting and scanStart == token then
            awaiting, scanning = false, false
            StopWaiting()
            Msg("the scan didn't finish within %d minutes.", SCAN_TIMEOUT / 60)
            Log("timed out after %ds with no results event", SCAN_TIMEOUT)
            ShowProgress("Scan didn't finish", nil, 5)
        end
    end)
end

local function OnScanData(event)
    local getN = Accessors()
    Log("%s: waiting=%s, %s auctions", event or "results event", tostring(awaiting), tostring(getN and getN()))
    if not awaiting then return end
    awaiting = false
    C_Timer.After(1, Process)
end
OnScanDataRef = OnScanData

---------------------------------------------------------------------------
-- Disenchanting: what an armor or weapon piece is worth on average when
-- disenchanted, from the Classic disenchant tables (by item level, quality,
-- and armor vs weapon) and the materials' prices from the last AH scan.
---------------------------------------------------------------------------
local M = {
    STRANGE = 10940, SOUL = 11083, VISION = 11137, DREAM = 11176, ILLUSION = 16204,
    LMAGIC = 10938, GMAGIC = 10939, LASTRAL = 10998, GASTRAL = 11082, LMYSTIC = 11134,
    GMYSTIC = 11135, LNETHER = 11174, GNETHER = 11175, LETERNAL = 16202, GETERNAL = 16203,
    SGLIMMER = 10978, LGLIMMER = 11084, SGLOW = 11138, LGLOW = 11139, SRADIANT = 11177,
    LRADIANT = 11178, SBRILLIANT = 14343, LBRILLIANT = 14344, NEXUS = 20725,
}
-- uncommon: up to item level, { dust, min, max }, { essence, min, max }, shard
local DE_UNCOMMON = {
    { 15, { M.STRANGE, 1, 2 }, { M.LMAGIC, 1, 2 } },
    { 20, { M.STRANGE, 2, 3 }, { M.GMAGIC, 1, 2 }, M.SGLIMMER },
    { 25, { M.STRANGE, 4, 6 }, { M.LASTRAL, 1, 2 }, M.SGLIMMER },
    { 30, { M.SOUL, 1, 2 }, { M.GASTRAL, 1, 2 }, M.LGLIMMER },
    { 35, { M.SOUL, 2, 5 }, { M.LMYSTIC, 1, 2 }, M.SGLOW },
    { 40, { M.VISION, 1, 2 }, { M.GMYSTIC, 1, 2 }, M.LGLOW },
    { 45, { M.VISION, 2, 5 }, { M.LNETHER, 1, 2 }, M.SRADIANT },
    { 50, { M.DREAM, 1, 2 }, { M.GNETHER, 1, 2 }, M.LRADIANT },
    { 55, { M.DREAM, 2, 5 }, { M.LETERNAL, 1, 2 }, M.SBRILLIANT },
    { 60, { M.ILLUSION, 1, 2 }, { M.GETERNAL, 1, 2 }, M.LBRILLIANT },
    { 999, { M.ILLUSION, 2, 5 }, { M.GETERNAL, 2, 3 }, M.LBRILLIANT },
}
-- rare and epic: up to item level, list of { material, chance, min, max }
local DE_RARE = {
    { 25, { { M.SGLIMMER, 1, 1, 1 } } }, { 30, { { M.LGLIMMER, 1, 1, 1 } } },
    { 35, { { M.SGLOW, 1, 1, 1 } } },    { 40, { { M.LGLOW, 1, 1, 1 } } },
    { 45, { { M.SRADIANT, 1, 1, 1 } } }, { 50, { { M.LRADIANT, 1, 1, 1 } } },
    { 55, { { M.SBRILLIANT, 1, 1, 1 } } },
    { 999, { { M.LBRILLIANT, 0.995, 1, 1 }, { M.NEXUS, 0.005, 1, 1 } } },
}
local DE_EPIC = {
    { 45, { { M.SRADIANT, 1, 2, 4 } } }, { 50, { { M.LRADIANT, 1, 2, 4 } } },
    { 55, { { M.SBRILLIANT, 1, 2, 4 } } }, { 999, { { M.NEXUS, 1, 1, 1 } } },   -- 56+: one Nexus Crystal
}

local function DisenchantOutcomes(id)
    local _, _, quality, level, _, _, _, _, _, _, _, classID = ItemInfo(id)
    if not (quality and level) or (classID ~= 2 and classID ~= 4) then return nil end
    local function pick(t) for _, row in ipairs(t) do if level <= row[1] then return row end end end
    if quality == 2 then
        local row = pick(DE_UNCOMMON)
        local weapon = classID == 2
        local dustP, essP = weapon and 0.20 or 0.75, weapon and 0.75 or 0.20
        if not row[4] then dustP, essP = weapon and 0.20 or 0.80, weapon and 0.80 or 0.20 end
        local out = { { row[2][1], dustP, row[2][2], row[2][3] }, { row[3][1], essP, row[3][2], row[3][3] } }
        if row[4] then out[3] = { row[4], 0.05, 1, 1 } end
        return out
    elseif quality == 3 and level >= 11 then
        return pick(DE_RARE)[2]
    elseif quality == 4 and level >= 40 then
        return pick(DE_EPIC)[2]
    end
end

-- average value of disenchanting one, and whether some material had no price
local function DisenchantValue(id, p)
    local outs = DisenchantOutcomes(id)
    if not outs then return nil end
    local v, partial, any = 0, false, false
    for _, o in ipairs(outs) do
        local price = p.items[o[1]]
        if price then
            v = v + o[2] * (o[3] + o[4]) / 2 * price
            any = true
        else
            partial = true
        end
    end
    if not any then return nil, true end
    return math.floor(v + 0.5), partial
end

local ItemCost                              -- crafting cost of an item (defined with the professions code)
local AddCrateLine                          -- Waylaid Crates (defined below)
local AddWritLine                           -- Craftsman's Writs (defined below)
local AddRecipeLine                         -- cost to craft, on recipe items (defined below)

local function AddDisenchantLine(tt, id)
    local p = DB.prices[priceKey]
    if not (p and p.time) then return end
    local ok, v, partial = pcall(DisenchantValue, id, p)
    if not ok then return end
    -- labelled with the scan's age, like the AH line (red once it's stale)
    local age = time() - p.time
    local label = "Disenchant " .. (age > STALE and "|cffff3333" or "|cff808080") .. Ago(age) .. "|r"
    if v then
        tt:AddDoubleLine(label, Coin(v) .. (partial and "|cff808080 +?|r" or ""), 1, .82, 0, 1, 1, 1)
    elseif partial then
        tt:AddDoubleLine(label, "|cff808080materials not on the AH|r", 1, .82, 0, 1, 1, 1)
    end
end

---------------------------------------------------------------------------
-- Tooltips
---------------------------------------------------------------------------
-- the game's "Sell Price" line, moved down here just above the AH price
-- (only once the game's own line has been taken over, so it's never shown twice)
local sellMoved = false
-- vendor price for ONE of the item (the game's own line is for the whole stack)
local function VendorEach(tt, id)
    local each = ItemInfo and select(11, ItemInfo(id))
    if each then return each end
    -- item info not loaded yet: the game's stack price, divided by the stack
    local price = tt.fitpSellPrice
    if not price or price == 0 then return price end
    local owner = tt.GetOwner and tt:GetOwner()
    local ok, bag, slot = pcall(function() return owner:GetBagID(), owner:GetID() end)
    if ok and bag and slot and C_Container and C_Container.GetContainerItemInfo then
        local info = C_Container.GetContainerItemInfo(bag, slot)
        if info and info.stackCount and info.stackCount > 1 then
            return math.floor(price / info.stackCount + 0.5)
        end
    end
    return price
end
local function AddVendorLine(tt, id)
    if not sellMoved then return end
    local price = VendorEach(tt, id)
    if price and price > 0 then
        tt:AddDoubleLine("Vendor |cff808080each|r", Coin(price), 1, .82, 0, 1, 1, 1)
    end
end

-- where the hovered item is sitting, when that's one of your own slots:
-- "bags" or "bank" for a bag / bank slot, "equip" for a character slot
local function HoverLocation(tt)
    local owner = tt.GetOwner and tt:GetOwner()
    if not owner then return nil end
    local ok, bag = pcall(function() return owner.GetBagID and owner:GetBagID() end)
    if ok and bag then return BANKSET[bag] and "bank" or "bags" end
    local name = owner.GetName and owner:GetName()
    if name and name:match("^Character.+Slot$") then return "equip" end
    return nil
end

local function AddItemLines(tt, id)
    local started, total, rows = false, 0, 0
    local list = {}
    for _, k in ipairs(SortedChars()) do
        local c = DB.chars[k]
        local parts, sum, where = {}, 0, {}
        for _, loc in ipairs(LOCS) do
            local n = c[loc] and c[loc][id]
            if n and n > 0 then
                parts[#parts + 1] = ICON[loc] .. " " .. n
                sum = sum + n
                where[#where + 1] = loc
            end
        end
        if sum > 0 then list[#list + 1] = { c = c, parts = parts, sum = sum, where = where } end
    end
    -- nothing new to say: only you have it, all of it in the very place you're
    -- looking at (e.g. your one Peacebloom, hovered in your bags)
    local hidden = false
    if #list == 1 and list[1].c == Me() and #list[1].where == 1 then
        local here = HoverLocation(tt)
        hidden = here ~= nil and here == list[1].where[1]
    end
    if not hidden then
        for _, row in ipairs(list) do
            if not started then tt:AddLine(" "); started = true end
            tt:AddDoubleLine(ColoredName(row.c), table.concat(row.parts, "   "), 1, 1, 1, 1, 1, 1)
            total, rows = total + row.sum, rows + 1
        end
    end

    local bind = ItemInfo and select(14, ItemInfo(id))
    if bind == 1 or bind == 4 then -- bind on pickup / quest items can't be sold, but can be disenchanted
        local vendor = sellMoved and VendorEach(tt, id)
        local de = DisenchantOutcomes(id) and DB.prices[priceKey]
        if (vendor and vendor > 0) or de then
            tt:AddLine(" ")                        -- a gap before the prices
            AddVendorLine(tt, id)
            if de then AddDisenchantLine(tt, id) end
        end
        AddRecipeLine(tt, id)          -- bind-on-pickup recipes still cost something to use
        return
    end
    tt:AddLine(" ")                                -- a gap before the prices
    AddVendorLine(tt, id)
    local p = DB.prices[priceKey]
    if p and p.time then
        local age = time() - math.max(p.time, p.seen and p.seen[id] or 0)
        local label = "AH |cff808080each|r ".. (age > STALE and "|cffff3333" or "|cff808080") .. Ago(age) .. "|r"
        local v = p.items[id]
        tt:AddDoubleLine(label, v and Coin(v) or "|cff808080none listed|r", 1, .82, 0, 1, 1, 1)
        Hist.Mini(tt, id)
        AddDisenchantLine(tt, id)
        AddCrateLine(tt, id)
        AddWritLine(tt, id)
        AddRecipeLine(tt, id)
    else
        tt:AddDoubleLine("AH", "|cff808080no scan yet|r", 1, .82, 0, 1, 1, 1)
    end
end

---------------------------------------------------------------------------
-- Waylaid Crates: each takes ONE of several fills (e.g. 20 Peacebloom or
-- 10 Briarthorn). The tooltip shows the cheapest one at the last AH scan's
-- prices, or what it costs to craft if you can make it for less.
-- (Crate contents from foreverdiff.com; fill items by ID, double-checked by
-- name in game where the item is known.)
---------------------------------------------------------------------------
local CRATES = {
    [248685] = { { 20, 10940, "Strange Dust" }, { 4, 10939, "Greater Magic Essence" }, { 6, 10978, "Small Glimmering Shard" }, { 2, 11084, "Large Glimmering Shard" } },
    [248702] = { { 2, 4231, "Cured Light Hide" }, { 20, 2996, "Bolt of Linen Cloth" } },
    [248682] = { { 20, 2447, "Peacebloom" }, { 20, 765, "Silverleaf" }, { 10, 2449, "Earthroot" }, { 10, 785, "Mageroyal" }, { 10, 2450, "Briarthorn" } },
    [248703] = { { 20, 2840, "Copper Bar" }, { 20, 3576, "Tin Bar" }, { 10, 2841, "Bronze Bar" } },
    [248683] = { { 20, 2770, "Copper Ore" }, { 20, 2771, "Tin Ore" } },
    [248704] = { { 16, 4359, "Handful of Copper Bolts" }, { 16, 4361, "Copper Tube" }, { 4, 4363, "Copper Modulator" } },
    [248684] = { { 40, 2589, "Linen Cloth" }, { 20, 2318, "Light Leather" } },
    [248689] = { { 20, 11083, "Soul Dust" }, { 4, 11082, "Greater Astral Essence" }, { 6, 11138, "Small Glowing Shard" }, { 2, 11139, "Large Glowing Shard" } },
    [248705] = { { 6, 2997, "Bolt of Woolen Cloth" }, { 10, 4305, "Bolt of Silk Cloth" }, { 2, 4233, "Cured Medium Hide" } },
    [248686] = { { 10, 3820, "Stranglekelp" }, { 10, 2453, "Bruiseweed" }, { 10, 3355, "Wild Steelbloom" }, { 10, 3369, "Grave Moss" }, { 10, 3356, "Kingsblood" } },
    [248706] = { { 10, 2842, "Silver Bar" }, { 20, 3575, "Iron Bar" } },
    [248687] = { { 10, 2775, "Silver Ore" }, { 20, 2772, "Iron Ore" } },
    [248707] = { { 8, 4371, "Bronze Tube" }, { 7, 4375, "Whirring Bronze Gizmo" }, { 4, 4382, "Bronze Framework" }, { 45, 10558, "Gold Power Core" } },
    [248688] = { { 20, 2592, "Wool Cloth" }, { 40, 4306, "Silk Cloth" }, { 20, 2319, "Medium Leather" } },
    [248690] = { { 20, 3357, "Liferoot" }, { 10, 3818, "Fadeleaf" }, { 10, 3821, "Goldthorn" }, { 10, 3358, "Khadgar's Whisker" } },
    [248694] = { { 20, 11137, "Vision Dust" }, { 4, 11135, "Greater Mystic Essence" }, { 6, 11177, "Small Radiant Shard" }, { 2, 11178, "Large Radiant Shard" } },
    [248708] = { { 8, 4339, "Bolt of Mageweave" }, { 2, 4236, "Cured Heavy Hide" } },
    [248709] = { { 20, 3860, "Mithril Bar" }, { 15, 3859, "Steel Bar" }, { 10, 3577, "Gold Bar" } },
    [248692] = { { 10, 2776, "Gold Ore" }, { 20, 3858, "Mithril Ore" } },
    [248710] = { { 8, 4387, "Iron Strut" }, { 5, 10559, "Mithril Tube" }, { 12, 10560, "Unstable Trigger" }, { 5, 10561, "Mithril Casing" } },
    [248693] = { { 40, 4338, "Mageweave Cloth" }, { 20, 4234, "Heavy Leather" } },
    [248691] = { { 10, 3819, "Wintersbite" }, { 10, 4625, "Firebloom" }, { 20, 8831, "Purple Lotus" }, { 10, 8836, "Arthas' Tears" } },
    [248699] = { { 20, 11176, "Dream Dust" }, { 4, 11175, "Greater Nether Essence" }, { 6, 14343, "Small Brilliant Shard" }, { 2, 14344, "Large Brilliant Shard" } },
    [248711] = { { 8, 14048, "Bolt of Runecloth" }, { 2, 8172, "Cured Thick Hide" } },
    [248712] = { { 2, 11371, "Dark Iron Bar" }, { 10, 6037, "Truesilver Bar" }, { 20, 12359, "Thorium Bar" } },
    [248697] = { { 10, 7911, "Truesilver Ore" }, { 20, 10620, "Thorium Ore" }, { 20, 11370, "Dark Iron Ore" } },
    [248713] = { { 5, 15994, "Thorium Widget" }, { 5, 18631, "Truesilver Transformer" }, { 2, 16000, "Thorium Tube" } },
    [248698] = { { 40, 14047, "Runecloth" }, { 20, 4304, "Thick Leather" }, { 20, 8170, "Rugged Leather" } },
    [248695] = { { 10, 13464, "Golden Sansam" }, { 20, 8838, "Sungrass" }, { 10, 8839, "Blindweed" }, { 10, 8845, "Ghost Mushroom" }, { 10, 8846, "Gromsblood" } },
    [248696] = { { 20, 13463, "Dreamfoil" }, { 20, 13465, "Mountain Silversage" }, { 20, 13466, "Plaguebloom" }, { 20, 13467, "Icecap" } },
}

-- the item ID for a fill, checked against its name when the game knows it
local function FillID(f)
    local id, name = f[2], f[3]
    local known = C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(id)
    if known == name then return id end
    local lookup = GetItemInfo or (C_Item and C_Item.GetItemInfo)
    if lookup then                              -- our ID is off or unknown: look it up by name
        local ok, _, link = pcall(lookup, name)
        local byName = ok and LinkID(link)
        if byName then return byName end
    end
    return id
end

-- Merchant's Favor each crate rewards
CRATES.FAVOR = {
    ["Artisan Fabrics"] = 40, ["Artisan Ingots"] = 40, ["Artisan Parts"] = 40,
    ["Expert Fabrics"] = 30, ["Expert Ingots"] = 30, ["Expert Parts"] = 30,
    ["Journeyman Fabrics"] = 20, ["Journeyman Ingots"] = 20, ["Journeyman Parts"] = 20,
    ["Apprentice Fabrics"] = 10, ["Apprentice Ingots"] = 10, ["Apprentice Parts"] = 10,
    ["Earthly Artisan Herbs"] = 20, ["Flowering Artisan Herbs"] = 20, ["Artisan Ore"] = 20,
    ["Artisan Textiles"] = 20, ["Artisan Curiosities"] = 20,
    ["Earthly Expert Herbs"] = 15, ["Flowering Expert Herbs"] = 15, ["Expert Ore"] = 15,
    ["Expert Textiles"] = 15, ["Expert Curiosities"] = 15,
    ["Journeyman Herbs"] = 10, ["Journeyman Ore"] = 10, ["Journeyman Textiles"] = 10,
    ["Journeyman Curiosities"] = 10,
    ["Apprentice Herbs"] = 5, ["Apprentice Ore"] = 5, ["Apprentice Textiles"] = 5,
    ["Apprentice Curiosities"] = 5,
}

AddCrateLine = function(tt, id)
    local fills = CRATES[id]
    if not fills then return end
    local p = DB.prices[priceKey]
    if not (p and p.time) then return end
    local best, bestFill, bestCrafted
    for _, f in ipairs(fills) do
        local fid = FillID(f)
        local each, crafted = p.items[fid], false
        if Me().crafts and Me().crafts[fid] then          -- you can make it: is that cheaper?
            local ok, c = pcall(ItemCost, fid, p, {}, {}, 0, {}, f[1])
            if ok and c and (not each or c < each) then each, crafted = c, true end
        end
        if each then
            local total = each * f[1]
            if not best or total < best then best, bestFill, bestCrafted = total, f, crafted end
        end
    end
    local age = time() - p.time
    local label = "Cheapest fill " .. (age > STALE and "|cffff3333" or "|cff808080") .. Ago(age) .. "|r"
    if best then
        tt:AddDoubleLine(label, Coin(math.floor(best + 0.5)), 1, .82, 0, 1, 1, 1)
        tt:AddDoubleLine("   " .. bestFill[1] .. " x " .. bestFill[3]
            .. (bestCrafted and " |cff808080(made yourself)|r" or ""), " ", 1, 1, 1, 1, 1, 1)
        -- what each Merchant's Favor the crate rewards costs you
        local cname = (C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(id)) or ItemInfo(id)
        local favor = cname and CRATES.FAVOR[cname:gsub("^Waylaid Crate: ", "")]
        if favor then
            -- the crate itself plus the cheapest fill
            local crate = p.items[id]
            tt:AddDoubleLine("Cost per Merchant's Favor |cff808080(" .. favor .. ")|r",
                Coin(math.floor(((crate or 0) + best) / favor + 0.5))
                    .. (crate and "" or " |cff808080+ crate|r"), 1, .82, 0, 1, 1, 1)
            if crate then
                tt:AddDoubleLine("   crate " .. Coin(crate) .. " + fill " .. Coin(math.floor(best + 0.5)),
                    " ", 0.6, 0.6, 0.6, 1, 1, 1)
            else
                tt:AddDoubleLine("   |cff808080crate not on the AH: fill only|r", " ", 1, 1, 1, 1, 1, 1)
            end
        end
    else
        tt:AddDoubleLine(label, "|cff808080none of its fills are on the AH|r", 1, .82, 0, 1, 1, 1)
    end
end

---------------------------------------------------------------------------
-- Craftsman's Writs. WoW Forever's writs ("Craftsman's Writ: Heavy Leather
-- Ball") are world drops that each ask for one of an item. The tooltip shows
-- its price at the last AH scan, and what it costs to make yourself if you
-- know the recipe. The original Light's Hope writs ("Craftsman's Writ -
-- Dense Weightstone") ask for set amounts.
---------------------------------------------------------------------------
local OLD_WRITS = {
    ["Potion of Petrification"] = 1, ["Greater Arcane Protection Potion"] = 15,
    ["Major Healing Potion"] = 20, ["Major Mana Potion"] = 10, ["Dense Weightstone"] = 120,
    ["Huge Thorium Battleaxe"] = 3, ["Imperial Plate Chest"] = 3, ["Volcanic Hammer"] = 3,
    ["Radiant Circlet"] = 3, ["Thorium Grenade"] = 20, ["Thorium Tube"] = 14,
    ["Gnomish Battle Chicken"] = 4, ["Goblin Sapper Charge"] = 20, ["Lightning Eel"] = 30,
    ["Plated Armorfish"] = 30, ["Stonescale Eel"] = 40, ["Rugged Armor Kit"] = 25,
    ["Runic Leather Pants"] = 4, ["Wicked Leather Belt"] = 10, ["Wicked Leather Headband"] = 10,
    ["Brightcloth Pants"] = 6, ["Runecloth Bag"] = 8, ["Runecloth Boots"] = 8, ["Runecloth Robe"] = 8,
}

-- what a writ asks for, and how many
local function WritWants(writName)
    if not writName then return end
    local want = writName:match("^Craftsman's Writ: (.+)$")
    if want then return want, 1 end
    want = writName:match("^Craftsman's Writ %- (.+)$")
    if want and OLD_WRITS[want] then return want, OLD_WRITS[want] end
end

-- Names for the items in your saved prices, so a writ (which only names its
-- item) can find the price. Item names load from the server in the
-- background, so this runs twice: once at login and again a minute later.
local function LearnPricedNames()
    local p = DB.prices[priceKey]
    if not (p and p.items and C_Item and C_Item.GetItemNameByID) then return end
    local ids = {}
    for id in pairs(p.items) do ids[#ids + 1] = id end
    local i = 1
    local function step()
        for j = i, math.min(i + 199, #ids) do
            local n = C_Item.GetItemNameByID(ids[j])
            if n then DB.itemNames[n] = ids[j] end
        end
        i = i + 200
        if i <= #ids then C_Timer.After(0, step) end
    end
    step()
end

-- the item ID for a name: from the game if it knows it, else from a scan or your recipes
local function IDForName(name)
    local lookup = GetItemInfo or (C_Item and C_Item.GetItemInfo)
    if lookup then
        local ok, _, link = pcall(lookup, name)
        local id = ok and LinkID(link)
        if id then DB.itemNames[name] = id; return id end
    end
    return DB.itemNames[name]
end

---------------------------------------------------------------------------
-- Recipe items (patterns, plans, manuals...): the cost to craft what they
-- teach, one line per reagent, read from the reagents the tooltip lists
-- ("Silk Cloth (2)"). Prices from the last AH scan; a reagent you can make
-- yourself costs whichever is cheaper.
---------------------------------------------------------------------------
local RECIPE_CLASS = Enum and Enum.ItemClass and Enum.ItemClass.Recipe or 9

-- the reagents the tooltip lists, as { name, count } (nil if none found)
local AddCraftCost
local function TooltipReagents(tt)
    local name = tt.GetName and tt:GetName()
    if not name then return end
    local afterTeach = false
    for i = 1, tt:NumLines() do
        local fs = _G[name .. "TextLeft" .. i]
        local text = fs and fs:GetText()
        if text then
            text = text:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("|n", "\n")
            if text:find("[Tt]eaches you") then
                afterTeach = true
            elseif (afterTeach and not text:find("^Requires")) or text:find("^Reagents:") then
                local list, ok = {}, true
                text = text:gsub("^Reagents:%s*", "")
                for part in text:gmatch("[^,]+") do
                    part = part:gsub("^%s+", ""):gsub("%s+$", ""):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
                    local n, c = part:match("^(.-)%s*%((%d+)%)$")
                    if n and n ~= "" then list[#list + 1] = { n, tonumber(c) }
                    else n = part:match("^(.-)$"); if n and n ~= "" and not part:find("%(") then
                        list[#list + 1] = { n, 1 } else ok = false end end
                end
                if ok and #list > 0 then return list end
                return                     -- only the line right after "Teaches you"
            end
        end
    end
end

AddCraftCost = function(tt, reagents)
    local p = DB.prices[priceKey]
    if not (p and p.time) then
        tt:AddDoubleLine("Cost to craft", "|cff808080scan the AH first|r", 1, .82, 0, 1, 1, 1)
        return
    end
    local rows, total, missing = {}, 0, false
    for _, r in ipairs(reagents) do
        local name, n = r[1], r[2]
        local rid = IDForName(name)
        local each = p.byName and p.byName[name] or (rid and p.items[rid])
        if rid and Me().crafts and Me().crafts[rid] then
            local ok, made = pcall(ItemCost, rid, p, {}, {}, 0, {}, n)
            if ok and made and (not each or made < each) then each = made end
        end
        rows[#rows + 1] = { name, n, each }
        if each then total = total + each * n else missing = true end
    end
    local age = time() - p.time
    local ageText = (age > STALE and "|cffff3333" or "|cff808080") .. Ago(age) .. "|r"
    tt:AddDoubleLine("Cost to craft " .. ageText,
        Coin(math.floor(total + 0.5)) .. (missing and " |cff808080+|r" or ""), 1, .82, 0, 1, 1, 1)
    for _, r in ipairs(rows) do
        tt:AddDoubleLine("   " .. r[2] .. " x " .. r[1],
            r[3] and Coin(math.floor(r[3] * r[2] + 0.5)) or "|cff808080no price|r", 1, 1, 1, 1, 1, 1)
    end
end

AddRecipeLine = function(tt, id)
    local classID = C_Item and C_Item.GetItemInfoInstant and select(6, C_Item.GetItemInfoInstant(id))
    if classID ~= RECIPE_CLASS then return end
    local reagents = TooltipReagents(tt)
    if reagents then AddCraftCost(tt, reagents) end
end

-- trainer windows: hovering a recipe to learn shows its reagents too
local function HookTrainerTooltip()
    if GameTooltip.fitpTrainer or not GameTooltip.SetTrainerService then return end
    GameTooltip.fitpTrainer = true
    GameTooltip:HookScript("OnTooltipCleared", function(self) self.fitpCraft = nil end)
    -- The game builds and rebuilds a trainer tooltip in steps (and again once
    -- the recipe's items have loaded), so add the cost after every build
    -- while it's a trainer recipe's tooltip, plus a few checks in case the
    -- reagents line comes in on its own.
    local function Add(tt)
        if not DB or tt.fitpCraft or tt:GetOwner() ~= tt.fitpTrainerOwner then return end
        local reagents = TooltipReagents(tt)
        if not reagents then return false end
        tt.fitpCraft = true
        tt:AddLine(" ")
        AddCraftCost(tt, reagents)
        tt:Show()
        return true
    end
    local function Try(tt, owner, tries)
        if tt:GetOwner() ~= owner or not tt:IsShown() then return end
        if Add(tt) == false and tries > 0 then
            C_Timer.After(0.1, function() Try(tt, owner, tries - 1) end)
        end
    end
    hooksecurefunc(GameTooltip, "SetTrainerService", function(tt)
        tt.fitpTrainerOwner = tt:GetOwner()
        Try(tt, tt.fitpTrainerOwner, 10)
    end)
    if TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall and TooltipDataProcessor.AllTypes then
        TooltipDataProcessor.AddTooltipPostCall(TooltipDataProcessor.AllTypes, function(tt)
            if tt == GameTooltip and tt.fitpTrainerOwner then Add(tt) end
        end)
    end
end

AddWritLine = function(tt, id)
    local name = C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(id)
    if not name then name = tt.GetItem and tt:GetItem() end
    local want, n = WritWants(name)
    if not want then return end
    local p = DB.prices[priceKey]
    tt:AddDoubleLine("Writ: " .. (n > 1 and (n .. " x ") or "") .. want, " ", 1, .82, 0, 1, 1, 1)
    if not (p and p.time) then return end
    local fid = IDForName(want)
    local age = time() - p.time
    local ageText = (age > STALE and "|cffff3333" or "|cff808080") .. Ago(age) .. "|r"
    local mult = n
    -- the price by the item's name (saved by the scan), else by its ID
    local each = (p.byName and p.byName[want]) or (fid and p.items[fid])
    tt:AddDoubleLine("   Buy on AH " .. ageText,
        each and Coin(math.floor(each * mult + 0.5))
            or "|cff808080not on the AH|r", 1, 1, 1, 1, 1, 1)
    if fid and Me().crafts and Me().crafts[fid] then
        local ok, c = pcall(ItemCost, fid, p, {}, {}, 0, {}, mult)
        tt:AddDoubleLine("   Make yourself",
            ok and c and Coin(math.floor(c * mult + 0.5)) or "|cff808080reagents not on the AH|r", 1, 1, 1, 1, 1, 1)
    end
end

local function OnItemTooltip(tt, data)
    if not DB or tt.fitpDone then return end
    if tt ~= GameTooltip and tt ~= ItemRefTooltip then return end
    -- a recipe's tooltip has the item it makes inside it, and the game runs
    -- this for that inner item too: only count the item actually hovered
    if type(data) == "table" and data.id and tt.GetPrimaryTooltipData then
        local primary = tt:GetPrimaryTooltipData()
        if primary and primary.id and primary.id ~= data.id then return end
    end
    local _, link = tt:GetItem()
    local id = LinkID(link)
    if type(data) == "table" and data.id and data.id ~= id then id = data.id end
    if not id then return end
    tt.fitpDone = true
    AddItemLines(tt, id)
    tt:Show()
end

local function HookTooltips()
    local useProcessor = TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall
        and Enum and Enum.TooltipDataType and Enum.TooltipDataType.Item
    if useProcessor then
        TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, OnItemTooltip)
        -- the game's "Sell Price" line (for the whole stack): skip drawing it
        -- there; the price for one is shown above the AH price instead
        local sellType = Enum.TooltipDataLineType and Enum.TooltipDataLineType.SellPrice
        if sellType and TooltipDataProcessor.AddLinePreCall then
            TooltipDataProcessor.AddLinePreCall(sellType, function(tt, lineData)
                if tt ~= GameTooltip and tt ~= ItemRefTooltip then return end
                tt.fitpSellPrice = lineData and lineData.price or 0
                return true                       -- handled: the game doesn't add its own line
            end)
            sellMoved = true
        end
    end
    for _, tt in ipairs({ GameTooltip, ItemRefTooltip }) do
        tt:HookScript("OnTooltipCleared", function(self) self.fitpDone = nil; self.fitpSellPrice = nil end)
        if not useProcessor then tt:HookScript("OnTooltipSetItem", OnItemTooltip) end
    end
end

local function AddGoldLines(tt)
    tt:AddLine(" ")
    local total = 0
    for _, k in ipairs(SortedChars()) do
        local c = DB.chars[k]
        if (c.gold or 0) > 0 then
            tt:AddDoubleLine(ColoredName(c), Coin(c.gold), 1, 1, 1, 1, 1, 1)
            total = total + c.gold
        end
    end
    tt:AddDoubleLine("Total", Coin(total), .6, .6, .6, 1, 1, 1)
end

local function HookGold(frame)
    if not frame or frame.fitpHooked then return end
    frame.fitpHooked = true
    frame:HookScript("OnEnter", function(self)
        if not GameTooltip:IsOwned(self) then
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetText("Gold", 1, .82, 0)
        end
        AddGoldLines(GameTooltip)
        GameTooltip:Show()
    end)
    frame:HookScript("OnLeave", function(self)
        if GameTooltip:IsOwned(self) then GameTooltip:Hide() end
    end)
end

-- Hook a money display: the frame itself (if it takes the mouse) and its
-- gold/silver/copper buttons, found by name, by key, or by scanning children.
local function HookMoneyFrame(mf)
    if not mf then return end
    if mf.IsMouseEnabled and mf:IsMouseEnabled() then HookGold(mf) end
    local name = mf.GetName and mf:GetName()
    for _, s in ipairs({ "Gold", "Silver", "Copper" }) do
        HookGold(mf[s .. "Button"] or (name and _G[name .. s .. "Button"]))
    end
    for _, child in ipairs({ mf:GetChildren() }) do
        if child.IsObjectType and child:IsObjectType("Button") then HookGold(child) end
    end
end

local function HookAllMoney()
    HookGold(MainMenuBarBackpackButton)
    HookMoneyFrame(ContainerFrame1MoneyFrame)
    local cb = ContainerFrameCombinedBags
    if cb then
        HookMoneyFrame(cb.MoneyFrame or _G["ContainerFrameCombinedBagsMoneyFrame"])
        if not cb.fitpHooked then
            cb.fitpHooked = true
            -- some parts are built on first open, so hook again when it shows
            cb:HookScript("OnShow", function(self)
                HookMoneyFrame(self.MoneyFrame or _G["ContainerFrameCombinedBagsMoneyFrame"])
            end)
        end
    end
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local H = {}

---------------------------------------------------------------------------
-- Crafting cost on the professions window: the selected recipe's reagents
-- at the last AH scan's prices, what the result sells for, and the profit.
-- Works with the trade skill window and the enchanting (craft) window.
---------------------------------------------------------------------------
local AH_CUT = 0.05                        -- the auction house keeps 5% of a sale

local function CostLine(parent, point, rel, relPoint, x, y)
    local f = CreateFrame("Frame", nil, parent)
    f:SetSize(10, 14)
    f:SetPoint(point, rel, relPoint, x, y)
    f:EnableMouse(true)
    f.text = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    f.text:SetPoint("LEFT")
    f:SetScript("OnEnter", function(self)
        if not self.rows then return end
        GameTooltip:SetOwner(self, "ANCHOR_TOPLEFT")
        GameTooltip:AddLine("Crafting cost")
        for _, r in ipairs(self.rows) do
            GameTooltip:AddDoubleLine(r[1], r[2], 1, 1, 1, 1, 1, 1)
        end
        GameTooltip:Show()
    end)
    f:SetScript("OnLeave", GameTooltip_Hide)
    return f
end

-- What one of an item costs you: if this character can make it, the cost of
-- its own reagents (all the way down), otherwise its AH price.
-- Returns cost (or nil), and adds names to missing / crafted.
-- need: how many you need. A transmute has a cooldown, so it only counts
-- when you need just one.
ItemCost = function(id, p, missing, crafted, depth, seen, need)
    need = need or 1
    local recipe = Me().crafts and Me().crafts[id]
    if recipe and need > 1 then
        local rname = (C_Spell and C_Spell.GetSpellName and C_Spell.GetSpellName(recipe))
            or (GetSpellInfo and GetSpellInfo(recipe))
        if type(rname) == "string" and rname:find("^Transmute") then recipe = nil end
    end
    if recipe and depth < 4 and not seen[id] and C_TradeSkillUI and C_TradeSkillUI.GetRecipeSchematic then
        local ok, sch = pcall(C_TradeSkillUI.GetRecipeSchematic, recipe, false)
        if ok and sch and sch.reagentSlotSchematics then
            seen[id] = true
            local basic = Enum and Enum.CraftingReagentType and Enum.CraftingReagentType.Basic or 1
            local sum, subMissing = 0, {}
            local made = ((sch.quantityMin or 1) + (sch.quantityMax or sch.quantityMin or 1)) / 2
            for _, slot in ipairs(sch.reagentSlotSchematics) do
                if (slot.reagentType == basic or slot.required) and slot.reagents and slot.reagents[1] then
                    local rid = slot.reagents[1].itemID
                    local subNeed = math.ceil(need / math.max(made, 1)) * (slot.quantityRequired or 1)
                    local c = ItemCost(rid, p, subMissing, crafted, depth + 1, seen, subNeed)
                    if c then sum = sum + c * (slot.quantityRequired or 1) end
                end
            end
            seen[id] = nil
            local craft = sum / math.max(made, 1)
            -- make it only when that's cheaper than buying it (and every reagent has a price)
            local buy = p.items[id]
            if buy and (#subMissing > 0 or craft >= buy) then return buy end
            for _, m in ipairs(subMissing) do missing[#missing + 1] = m end
            local name = (C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(id)) or ItemInfo(id) or "?"
            crafted[#crafted + 1] = name
            return craft
        end
    end
    local v = p.items[id]
    if v then return v end
    missing[#missing + 1] = (C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(id)) or ItemInfo(id) or "?"
    return nil
end

-- api: numReagents(i), reagentInfo(i, r) -> name, tex, need, have, reagentLink(i, r), itemLink(i), numMade(i)
local function ShowCost(line, index, api)
    local function set(text, rows)
        line.text:SetText(text)
        line:SetWidth(math.max(10, line.text:GetStringWidth()))
        line.rows = rows
        if GameTooltip:IsOwned(line) then line:GetScript("OnEnter")(line) end
    end
    if not index or index == 0 then set("", nil) return end
    local p = DB.prices[priceKey]
    if not (p and p.time) then
        set("|cffffd100Crafting cost|r  |cff808080scan the auction house first|r", nil)
        return
    end
    local GRAY = "|cff808080"
    local rows, total, anyMissing = {}, 0, false
    -- how old these prices are: the stalest of the ones used, each from the
    -- full scan or a later search, whichever saw it last
    local seen = p.seen or {}
    local oldest = time()
    local function Used(id)
        if id then oldest = math.min(oldest, math.max(p.time, seen[id] or 0)) end
    end
    for r = 1, api.numReagents(index) or 0 do
        local name, _, need = api.reagentInfo(index, r)
        need = need or 1
        local id = LinkID(api.reagentLink(index, r))
        Used(id)
        local missing, crafted = {}, {}
        local each = id and ItemCost(id, p, missing, crafted, 0, {}, need)
        local label = need .. " x " .. (name or "?")
        if #crafted > 0 then label = label .. GRAY .. "  made yourself|r" end
        if each then
            total = total + each * need
            local right = Coin(math.floor(each * need + 0.5))
            if #missing > 0 then right = right .. GRAY .. " +?|r" end
            rows[#rows + 1] = { label, right }
            if #missing > 0 then
                anyMissing = true
                rows[#rows + 1] = { GRAY .. "    not on the AH: " .. table.concat(missing, ", ") .. "|r", "" }
            end
        else
            anyMissing = true
            rows[#rows + 1] = { label, GRAY .. "not on the AH|r" }
        end
    end
    total = math.floor(total + 0.5)
    rows[#rows + 1] = { "|cffffd100Total|r", Coin(total) .. (anyMissing and (GRAY .. " +?|r") or "") }
    -- what it sells for, after the AH's cut
    local made = api.itemLink and LinkID(api.itemLink(index))
    local value = made and p.items[made]
    Used(made)
    local headline
    if value then
        local lo, hi = 1, 1
        if api.numMade then lo, hi = api.numMade(index) end
        local count = ((lo or 1) + (hi or lo or 1)) / 2
        local net = math.floor(value * count * (1 - AH_CUT))
        local profit = net - total
        rows[#rows + 1] = { " ", " " }
        rows[#rows + 1] = { "Sells for (after 5% AH cut)", Coin(net) }
        local shown = profit >= 0 and ("|cff33ff33+" .. Coin(profit) .. "|r") or ("|cffff3333-" .. Coin(-profit) .. "|r")
        rows[#rows + 1] = { "Profit", shown }
        headline = "|cffffd100Profit|r  " .. shown .. (anyMissing and (GRAY .. " ?|r") or "")
    end
    local age = time() - oldest
    local ago = (age > STALE and "|cffff3333" or GRAY) .. Ago(age) .. "|r"
    rows[#rows + 1] = { " ", " " }
    rows[#rows + 1] = { GRAY .. "Prices seen on the AH|r", ago }
    headline = headline or ("|cffffd100Crafting cost|r  " .. Coin(total) .. (anyMissing and (GRAY .. " +?|r") or ""))
    set(headline .. "   " .. GRAY .. "scan|r " .. ago, rows)
end

local tradeLine, craftLine
local TRADE_API = {
    numReagents = function(i) return GetTradeSkillNumReagents(i) end,
    reagentInfo = function(i, r) return GetTradeSkillReagentInfo(i, r) end,
    reagentLink = function(i, r) return GetTradeSkillReagentItemLink(i, r) end,
    itemLink = function(i) return GetTradeSkillItemLink(i) end,
    numMade = function(i) return GetTradeSkillNumMade(i) end,
}
local CRAFT_API = {
    numReagents = function(i) return GetCraftNumReagents(i) end,
    reagentInfo = function(i, r) return GetCraftReagentInfo(i, r) end,
    reagentLink = function(i, r) return GetCraftReagentItemLink(i, r) end,
    itemLink = function(i) return GetCraftItemLink and GetCraftItemLink(i) end,
}

local function RefreshTrade()
    if tradeLine and TradeSkillFrame and TradeSkillFrame:IsShown() and GetTradeSkillSelectionIndex then
        pcall(ShowCost, tradeLine, GetTradeSkillSelectionIndex(), TRADE_API)
    end
end
local function RefreshCraft()
    if craftLine and CraftFrame and CraftFrame:IsShown() and GetCraftSelectionIndex then
        pcall(ShowCost, craftLine, GetCraftSelectionIndex(), CRAFT_API)
    end
end

local function HookProfessions()
    if TradeSkillFrame and not tradeLine and GetTradeSkillReagentInfo then
        -- under the reagents, inside the scrolling recipe details
        local rel = _G.TradeSkillReagent7 or _G.TradeSkillDetailScrollFrame
        tradeLine = CostLine(_G.TradeSkillDetailScrollChildFrame or TradeSkillFrame, "TOPLEFT", rel, "BOTTOMLEFT", 4, -6)
        if TradeSkillFrame_SetSelection then hooksecurefunc("TradeSkillFrame_SetSelection", RefreshTrade) end
        TradeSkillFrame:HookScript("OnShow", RefreshTrade)
    end
    if CraftFrame and not craftLine and GetCraftReagentInfo then
        local rel = _G.CraftReagent7 or _G.CraftDetailScrollFrame
        craftLine = CostLine(_G.CraftDetailScrollChildFrame or CraftFrame, "TOPLEFT", rel, "BOTTOMLEFT", 4, -6)
        if CraftFrame_SetSelection then hooksecurefunc("CraftFrame_SetSelection", RefreshCraft) end
        CraftFrame:HookScript("OnShow", RefreshCraft)
    end
end

-- The newer professions window (what WoW Forever uses): the recipe's
-- "schematic" lists its reagent slots and what it makes.
local modernLine, modernRecipe
local MODERN_API = {}
local function Schematic(recipeID)
    local ok, sch = pcall(C_TradeSkillUI.GetRecipeSchematic, recipeID, false)
    return ok and sch or nil
end
local function BasicSlots(sch)
    local basic = Enum and Enum.CraftingReagentType and Enum.CraftingReagentType.Basic or 1
    local slots = {}
    for _, slot in ipairs(sch and sch.reagentSlotSchematics or {}) do
        if (slot.reagentType == basic or slot.required) and slot.reagents and slot.reagents[1] then
            slots[#slots + 1] = slot
        end
    end
    return slots
end
MODERN_API.numReagents = function(recipeID) return #BasicSlots(Schematic(recipeID)) end
MODERN_API.reagentInfo = function(recipeID, r)
    local slot = BasicSlots(Schematic(recipeID))[r]
    local id = slot and slot.reagents[1].itemID
    local name = id and ((C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(id)) or ItemInfo(id))
    return name, nil, slot and slot.quantityRequired or 1
end
MODERN_API.reagentLink = function(recipeID, r)
    local slot = BasicSlots(Schematic(recipeID))[r]
    local id = slot and slot.reagents[1].itemID
    return id and ("item:" .. id) or nil
end
MODERN_API.itemLink = function(recipeID)
    local sch = Schematic(recipeID)
    return sch and sch.outputItemID and ("item:" .. sch.outputItemID) or nil
end
MODERN_API.numMade = function(recipeID)
    local sch = Schematic(recipeID)
    return sch and sch.quantityMin or 1, sch and sch.quantityMax or 1
end

local function LearnCrafts()
    if not (C_TradeSkillUI and C_TradeSkillUI.GetAllRecipeIDs) then return end
    local ok, ids = pcall(C_TradeSkillUI.GetAllRecipeIDs)
    if not ok or type(ids) ~= "table" then return end
    local crafts = Me().crafts or {}
    Me().crafts = crafts
    for _, rid in ipairs(ids) do
        local okI, info = pcall(C_TradeSkillUI.GetRecipeInfo, rid)
        if okI and info and info.learned then
            local sch = Schematic(rid)
            if sch and sch.outputItemID then
                crafts[sch.outputItemID] = rid
                local n = C_Item.GetItemNameByID and C_Item.GetItemNameByID(sch.outputItemID)
                if n then DB.itemNames[n] = sch.outputItemID end
            end
        end
    end
end

local function RefreshModern()
    if modernLine and modernRecipe and ProfessionsFrame and ProfessionsFrame:IsShown() then
        pcall(ShowCost, modernLine, modernRecipe, MODERN_API)
    end
end

-- Expected profit of one craft of a recipe (nil if the result has no AH
-- price), and whether some reagent had no price (so the real profit is lower).
local function RecipeCost(recipeID)
    local p = DB.prices[priceKey]
    if not (p and p.time) then return nil end
    local total, missing, crafted, any = 0, {}, {}, false
    for r = 1, MODERN_API.numReagents(recipeID) do
        local _, _, need = MODERN_API.reagentInfo(recipeID, r)
        local id = LinkID(MODERN_API.reagentLink(recipeID, r))
        local each = id and ItemCost(id, p, missing, crafted, 0, {}, need)
        if each then total = total + each * (need or 1); any = true else missing[#missing + 1] = "?" end
    end
    if not any then return nil end
    return math.floor(total + 0.5), #missing > 0
end

local function RecipeProfit(recipeID)
    local p = DB.prices[priceKey]
    if not (p and p.time) then return nil end
    local sch = Schematic(recipeID)
    if not (sch and sch.outputItemID) then return nil end
    local value = p.items[sch.outputItemID]
    if not value then return nil end
    local total, missing, crafted = 0, {}, {}
    for r = 1, MODERN_API.numReagents(recipeID) do
        local _, _, need = MODERN_API.reagentInfo(recipeID, r)
        local id = LinkID(MODERN_API.reagentLink(recipeID, r))
        local each = id and ItemCost(id, p, missing, crafted, 0, {}, need)
        if each then total = total + each * (need or 1) else missing[#missing + 1] = "?" end
    end
    local count = ((sch.quantityMin or 1) + (sch.quantityMax or sch.quantityMin or 1)) / 2
    return math.floor(value * count * (1 - AH_CUT) - total + 0.5), #missing > 0
end

-- short money for the narrow list, with the coin icons: 1(g)20(s), 35(s), 80(c)
local GOLD = "|TInterface\\MoneyFrame\\UI-GoldIcon:0:0:1:0|t"
local SILVER = "|TInterface\\MoneyFrame\\UI-SilverIcon:0:0:1:0|t"
local COPPER = "|TInterface\\MoneyFrame\\UI-CopperIcon:0:0:1:0|t"
local function ShortMoney(c)
    local g, sv, cp = math.floor(c / 10000), math.floor(c / 100) % 100, c % 100
    if g > 0 then return g .. GOLD .. (g < 10 and sv > 0 and (" " .. sv .. SILVER) or "") end
    if sv > 0 then return sv .. SILVER end
    return cp .. COPPER
end

local profitCache = {}
local function ProfitText(recipeID)
    local cached = profitCache[recipeID]
    if cached ~= nil then return cached or nil end
    local ok, cost, partial = pcall(RecipeCost, recipeID)
    local text = false
    if ok and cost then
        text = ShortMoney(cost) .. (partial and "|cff808080+?|r" or "")
    end
    profitCache[recipeID] = text
    return text or nil
end

-- shorten a row's name only if name + count + cost would overlap
local function FitLabel(row)
    local label, count = row.Label, row.Count
    if not (label and row.fitpGameWidth) then return end
    local rl, ll, rw = row:GetLeft(), label:GetLeft(), row:GetWidth()
    if not (rl and ll and rw and rw > 0) then
        if not row.fitpRetry then                 -- not laid out yet: try again next frame
            row.fitpRetry = true
            C_Timer.After(0, function() row.fitpRetry = false; FitLabel(row) end)
        end
        return
    end
    local countW = 0
    if count and count:IsShown() and (count:GetText() or "") ~= "" then
        countW = (count:GetStringWidth() or 0) + 4
    end
    local costW = row.fitpCostW or 0
    local room = rw - (ll - rl) - countW - (costW > 0 and costW + 12 or 6)
    local target = math.max(20, math.min(row.fitpGameWidth, room))
    row.fitpSizing = true
    label:SetWidth(target)
    row.fitpSizing = false
end

-- put each recipe's crafting cost at the right edge of its row in the recipe list
local function TagRow(row)
    local data = row.GetElementData and row:GetElementData()
    local node = data and data.GetData and data:GetData()
    local info = node and node.recipeInfo
    if not row.fitpProfit then
        -- a small hover area around the number (clicks still go to the row)
        local hover = CreateFrame("Frame", nil, row)
        hover:SetPoint("RIGHT", row, "RIGHT", -6, 0)
        hover:SetHeight(14)
        if hover.SetMouseClickEnabled then
            hover:SetMouseMotionEnabled(true)
            hover:SetMouseClickEnabled(false)
        end
        hover:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetText("Cost")
            GameTooltip:Show()
        end)
        hover:SetScript("OnLeave", GameTooltip_Hide)
        row.fitpProfit = hover:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        row.fitpProfit:SetPoint("RIGHT")
        row.fitpHover = hover
    end
    row.fitpProfit:SetText(info and info.recipeID and ProfitText(info.recipeID) or "")
    -- hovering a recipe you haven't learned: how to learn it
    if not row.fitpSource then
        row.fitpSource = true
        row:HookScript("OnEnter", function(self)
            local d = self.GetElementData and self:GetElementData()
            local n = d and d.GetData and d:GetData()
            local ri = n and n.recipeInfo
            if not (ri and ri.recipeID and ri.learned == false) then return end
            if not GameTooltip:IsOwned(self) then
                GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                GameTooltip:SetText(ri.name or "Recipe")
            end
            Hist.AddSource(GameTooltip, ri.recipeID)
            GameTooltip:Show()
        end)
    end
    local costW = row.fitpProfit:GetStringWidth() or 0
    row.fitpHover:SetWidth(math.max(1, costW))
    -- Make room for the cost. Each row is: name, then "[21]" (how many you
    -- can make). Only when name + count + cost don't all fit is the name
    -- shortened, and only by as much as needed.
    local label, count = row.Label, row.Count
    row.fitpCostW = costW
    if label and not row.fitpHooked then
        row.fitpHooked = true
        row.fitpGameWidth = label:GetWidth()          -- what the game chose before we hooked in
        hooksecurefunc(label, "SetWidth", function(_, w)
            if row.fitpSizing or not w then return end
            row.fitpGameWidth = w
            FitLabel(row)
        end)
    end
    FitLabel(row)
    -- if the count is pinned to the row's right edge (not after the name),
    -- put the cost just left of it instead of on top of it
    if count and count.GetPoint then
        local _, rel = count:GetPoint(1)
        row.fitpHover:ClearAllPoints()
        if rel and rel ~= label then
            row.fitpHover:SetPoint("RIGHT", count, "LEFT", -4, 0)
        else
            row.fitpHover:SetPoint("RIGHT", row, "RIGHT", -6, 0)
        end
    end
end

local function TagList(scrollBox)
    if scrollBox and scrollBox.ForEachFrame then
        pcall(scrollBox.ForEachFrame, scrollBox, function(row) pcall(TagRow, row) end)
    end
end

local function HookModernProfessions()
    local form = ProfessionsFrame and ProfessionsFrame.CraftingPage and ProfessionsFrame.CraftingPage.SchematicForm
    if not form or modernLine or not (C_TradeSkillUI and C_TradeSkillUI.GetRecipeSchematic) then return end
    -- under the reagents, above the "Track Recipe" box
    modernLine = CostLine(form, "BOTTOMLEFT", form, "BOTTOMLEFT", 28, 46)
    hooksecurefunc(form, "Init", function(_, recipeInfo)
        modernRecipe = recipeInfo and recipeInfo.recipeID
        if not form.fitpLearned then form.fitpLearned = true; pcall(LearnCrafts) end
        RefreshModern()
    end)
    ProfessionsFrame:HookScript("OnShow", function() form.fitpLearned = nil; wipe(profitCache) end)
    local list = ProfessionsFrame.CraftingPage.RecipeList
    local box = list and list.ScrollBox
    if box then
        if ScrollUtil and ScrollUtil.AddAcquiredFrameCallback then
            ScrollUtil.AddAcquiredFrameCallback(box, function(_, row) pcall(TagRow, row) end, list, true)
        end
        if box.Update then hooksecurefunc(box, "Update", function() TagList(box) end) end
        if box.FullUpdate then hooksecurefunc(box, "FullUpdate", function() TagList(box) end) end
    end
    ProfessionsFrame:HookScript("OnShow", RefreshModern)

    -- The game won't let an addon change the list's learned/unlearned
    -- filter, so recipes you haven't learned get a window of their own,
    -- beside the profession window, opened from a button in it.
    if not (list and C_TradeSkillUI.GetAllRecipeIDs and C_TradeSkillUI.GetRecipeInfo) then return end
    -- (in the window's title bar, left of its close button)
    local btn = CreateFrame("Button", nil, ProfessionsFrame, "UIPanelButtonTemplate")
    btn:SetSize(150, 20)
    local close = ProfessionsFrame.CloseButton
    if close then btn:SetPoint("RIGHT", close, "LEFT", -6, 0)
    else btn:SetPoint("TOPRIGHT", ProfessionsFrame, "TOPRIGHT", -34, -2) end
    btn:SetFrameLevel((close or ProfessionsFrame):GetFrameLevel() + 2)
    local panel = CreateFrame("Frame", "ForeverItemTrackerPlusUnlearned", ProfessionsFrame, "BasicFrameTemplateWithInset")
    panel:SetSize(380, 560)
    panel:SetPoint("TOPLEFT", ProfessionsFrame, "TOPRIGHT", 46, 0)   -- (past the profession tabs on its right edge)
    panel:SetPoint("BOTTOMLEFT", ProfessionsFrame, "BOTTOMRIGHT", 46, 0)
    panel:EnableMouse(true)
    panel:Hide()
    local title = panel.TitleText or panel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    if not panel.TitleText then title:SetPoint("TOP", 0, -5) end
    local none = panel:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    none:SetPoint("CENTER")
    local recipes, offset, rows = {}, 0, {}
    local ROW = 34
    local function Visible() return math.max(1, math.floor((panel:GetHeight() - 40) / ROW)) end
    local function Fill()
        local n = Visible()
        offset = math.max(0, math.min(offset, #recipes - n))
        for i = 1, math.max(n, #rows) do
            local r = rows[i]
            if not r and i <= n then
                r = CreateFrame("Button", nil, panel)
                r:SetHeight(ROW)
                r:SetPoint("TOPLEFT", 10, -30 - (i - 1) * ROW)
                r:SetPoint("RIGHT", panel, "RIGHT", -10, 0)
                r:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
                r.icon = r:CreateTexture(nil, "ARTWORK")
                r.icon:SetSize(26, 26); r.icon:SetPoint("LEFT", 2, 0)
                r.text = r:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
                r.text:SetPoint("TOPLEFT", r.icon, "TOPRIGHT", 6, -1)
                r.text:SetPoint("RIGHT", r, "RIGHT", -2, 0)
                r.text:SetJustifyH("LEFT"); r.text:SetWordWrap(false)
                r.sub = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
                r.sub:SetPoint("BOTTOMLEFT", r.icon, "BOTTOMRIGHT", 6, 1)
                r.sub:SetPoint("RIGHT", r, "RIGHT", -2, 0)
                r.sub:SetJustifyH("LEFT"); r.sub:SetWordWrap(false)
                r:SetScript("OnEnter", function(self)
                    local ri = self.info
                    if not ri then return end
                    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                    GameTooltip:SetText(ri.name or "Recipe")
                    Hist.AddSource(GameTooltip, ri.recipeID)
                    GameTooltip:Show()
                end)
                r:SetScript("OnLeave", GameTooltip_Hide)
                rows[i] = r
            end
            if r then
                local ri = i <= n and recipes[offset + i]
                r.info = ri or nil
                if ri then
                    r.icon:SetTexture(ri.icon)
                    r.text:SetText(ri.name or ("recipe " .. ri.recipeID))
                    r.sub:SetText(Hist.SourceSummary(ri.recipeID))
                    r:Show()
                else
                    r:Hide()
                end
            end
        end
        none:SetShown(#recipes == 0)
    end
    local function Load()
        wipe(recipes)
        for _, rid in ipairs(C_TradeSkillUI.GetAllRecipeIDs() or {}) do
            local ri = C_TradeSkillUI.GetRecipeInfo(rid)
            if ri and ri.learned == false then recipes[#recipes + 1] = ri end
        end
        table.sort(recipes, function(x, y) return (x.name or "") < (y.name or "") end)
        btn:SetText((panel:IsShown() and "Hide unlearned" or "Unlearned") .. " (" .. #recipes .. ")")
        title:SetText("Unlearned recipes (" .. #recipes .. ")")
        none:SetText("You've learned every recipe.")
        if panel:IsShown() then Fill() end
    end
    panel:EnableMouseWheel(true)
    panel:SetScript("OnMouseWheel", function(_, delta) offset = offset - delta * 3; Fill() end)
    panel:SetScript("OnSizeChanged", function() if panel:IsShown() then Fill() end end)
    btn:SetScript("OnClick", function()
        panel:SetShown(not panel:IsShown())
        offset = 0
        Load()
    end)
    panel:HookScript("OnHide", Load)
    -- closed again whenever the profession window closes
    ProfessionsFrame:HookScript("OnHide", function() panel:Hide() end)
    ProfessionsFrame:HookScript("OnShow", function()
        panel:Hide()
        offset = 0
        Load()
    end)
    hooksecurefunc(form, "Init", function() if not panel:IsShown() then Load() end end)
    Hist.LoadUnlearned = Load
end

H.TRADE_SKILL_UPDATE = function() RefreshTrade() end
H.TRADE_SKILL_LIST_UPDATE = function()
    pcall(LearnCrafts)
    if Hist.LoadUnlearned then pcall(Hist.LoadUnlearned) end
    wipe(profitCache)
    RefreshModern()
    local box = ProfessionsFrame and ProfessionsFrame.CraftingPage and ProfessionsFrame.CraftingPage.RecipeList
        and ProfessionsFrame.CraftingPage.RecipeList.ScrollBox
    if box then TagList(box) end
end
H.CRAFT_UPDATE = function() RefreshCraft() end

function H.ADDON_LOADED(name)
    if name == "Blizzard_TradeSkillUI" or name == "Blizzard_CraftUI" then
        if DB then HookProfessions() end
        return
    end
    if name == "Blizzard_Professions" then
        if DB then HookModernProfessions() end
        return
    end
    if name ~= ADDON then return end
    ForeverItemTrackerPlusDB = ForeverItemTrackerPlusDB or {}
    DB = ForeverItemTrackerPlusDB
    -- keep the scan log across reloads: earlier lines first, then a marker
    if type(DB.scanLog) == "table" then
        local now = {}
        for i, line in ipairs(scanLog) do now[i] = line end
        for i = #scanLog, 1, -1 do scanLog[i] = nil end
        for _, line in ipairs(DB.scanLog) do scanLog[#scanLog + 1] = line end
        scanLog[#scanLog + 1] = date("%H:%M:%S") .. "  ---- reload ----"
        for _, line in ipairs(now) do scanLog[#scanLog + 1] = line end
        while #scanLog > 80 do table.remove(scanLog, 1) end
    end
    scanLog.lastText = nil
    DB.scanLog = scanLog
    DB.chars = DB.chars or {}
    DB.prices = DB.prices or {}
    DB.itemNames = DB.itemNames or {}   -- item name -> ID, from scans and recipes
    DB.auto = nil                       -- automatic scans were removed
end

-- The realm name. The game sometimes reports it as blank; then use the last
-- one seen, or (for older saves) the realm your characters are on.
local function CurrentRealm(name)
    local r = GetRealmName()
    if not r or r == "" then r = GetNormalizedRealmName and GetNormalizedRealmName() end
    if r and r ~= "" then DB.lastRealm = r; return r end
    if DB.lastRealm then return DB.lastRealm end
    -- your own character on exactly one realm, else the only realm there is
    local mine, mineMany, only, many = nil, false, nil, false
    for _, c in pairs(DB.chars) do
        if c.realm and c.realm ~= "" then
            if c.name == name then
                if mine and mine ~= c.realm then mineMany = true end
                mine = mine or c.realm
            end
            if only and only ~= c.realm then many = true end
            only = only or c.realm
        end
    end
    r = (not mineMany and mine) or (not many and only) or nil
    if r then DB.lastRealm = r end
    return r or ""
end

-- characters and prices saved while the realm name was blank go back under
-- the real realm (they're the newer copies)
local function RepairBlankRealm()
    if realm == "" then return end
    local chars, prices = {}, {}
    for k, c in pairs(DB.chars) do
        if c.realm == "" or c.realm == nil then chars[k] = c end
    end
    for k, p in pairs(DB.prices) do
        local faction = k:match("^%-(.+)$")
        if faction then prices[k] = faction end
    end
    for k, c in pairs(chars) do
        DB.chars[k] = nil
        c.realm = realm
        DB.chars[(c.name or "?") .. "-" .. realm] = c
    end
    for k, faction in pairs(prices) do
        local p = DB.prices[k]
        DB.prices[k] = nil
        local key = realm .. "-" .. faction
        local old = DB.prices[key]
        if not old or (p.time or 0) > (old.time or 0) then DB.prices[key] = p end
    end
end

function H.PLAYER_LOGIN()
    local name = UnitName("player")
    realm = CurrentRealm(name)
    RepairBlankRealm()
    me = name .. "-" .. realm
    priceKey = realm .. "-" .. (UnitFactionGroup("player") or "?")
    Hist.Seed(Prices())
    local c = Me()
    c.name, c.realm, c.class = name, realm, select(2, UnitClass("player"))
    c.gold = GetMoney()
    ScanBags()
    ScanEquip()

    HookTooltips()
    HookTrainerTooltip()
    C_Timer.After(5, LearnPricedNames)
    C_Timer.After(65, LearnPricedNames)
    if HandleModifiedItemClick then hooksecurefunc("HandleModifiedItemClick", OnModifiedItemClick) end
    HookAllMoney()
    HookProfessions()                 -- (if the professions windows are already loaded)
    HookModernProfessions()

    for e in pairs(H) do
        if e ~= "ADDON_LOADED" and e ~= "PLAYER_LOGIN" then pcall(H.frame.RegisterEvent, H.frame, e) end
    end
end

H.BAG_UPDATE = QueueBags
H.PLAYERBANKSLOTS_CHANGED = QueueBags
function H.BANKFRAME_OPENED() bankOpen = true; CreateBankButtons(); QueueBags() end
function H.BANKFRAME_CLOSED() bankOpen = false end
function H.MERCHANT_SHOW() merchantOpen = true end
function H.MERCHANT_CLOSED() merchantOpen = false end
function H.PLAYER_EQUIPMENT_CHANGED() ScanEquip(); QueueBags() end
H.BAG_CONTAINER_UPDATE = QueueBags
function H.PLAYER_MONEY() Me().gold = GetMoney() end
H.MAIL_INBOX_UPDATE = ScanMail

-- Mail sent to one of your own characters: its items count in that
-- character's mailbox right away (until that character opens the mailbox,
-- which counts it for real).
do
    local attached, pending = {}, nil
    local function Attachments()
        local t, any = {}, false
        for i = 1, (ATTACHMENTS_MAX_SEND or 12) do
            local id = LinkID(GetSendMailItemLink and GetSendMailItemLink(i))
            if id then
                local _, _, _, n = GetSendMailItem(i)
                t[id] = (t[id] or 0) + ((type(n) == "number" and n > 0) and n or 1)
                any = true
            end
        end
        return t, any
    end
    -- "Name" or "Name-Realm", any case or spacing, to one of your characters
    local function OwnChar(to)
        if not to or to == "" then return end
        local name, rlm = to:match("^([^-]+)-(.+)$")
        name = (name or to):lower()
        rlm = (rlm or realm or ""):gsub("[%s']", ""):lower()
        for k, c in pairs(DB.chars) do
            if k ~= me and (c.name or ""):lower() == name
                and (c.realm or ""):gsub("[%s']", ""):lower() == rlm then
                return c
            end
        end
    end
    function H.MAIL_SEND_INFO_UPDATE() attached = Attachments() end
    if SendMail then
        hooksecurefunc("SendMail", function(to)
            local t, any = Attachments()
            if not any then t = attached end
            local c = DB and next(t) and OwnChar(to)
            pending = c and { c = c, items = t } or nil
        end)
    end
    function H.MAIL_SEND_SUCCESS()
        if pending then
            local m = pending.c.mail or {}
            for id, n in pairs(pending.items) do m[id] = (m[id] or 0) + n end
            pending.c.mail = m
        end
        pending, attached = nil, {}
    end
    function H.MAIL_FAILED() pending = nil end

    -- Buying on the auction house sends the item to your mailbox: count it
    -- there as soon as the purchase goes through.
    local buying = {}   -- [auctionID or "commodity"] = { id, n }
    local function ToMail(b)
        local c = DB and DB.chars and DB.chars[me]
        if not (c and b and b.id) then return end
        c.mail = c.mail or {}
        c.mail[b.id] = (c.mail[b.id] or 0) + (b.n or 1)
    end
    if C_AuctionHouse then
        hooksecurefunc(C_AuctionHouse, "ConfirmCommoditiesPurchase", function(id, n)
            if id then buying.commodity = { id = id, n = n or 1 } end
        end)
        hooksecurefunc(C_AuctionHouse, "PlaceBid", function(auctionID, amount)
            local info = C_AuctionHouse.GetAuctionInfoByID and C_AuctionHouse.GetAuctionInfoByID(auctionID)
            -- only a buyout: a bid isn't yours until you win it
            if info and info.buyoutAmount and amount and amount >= info.buyoutAmount then
                local id = (info.itemKey and info.itemKey.itemID) or LinkID(info.itemLink)
                if id then buying[auctionID] = { id = id, n = info.quantity or 1 } end
            end
        end)
    end
    function H.COMMODITY_PURCHASE_SUCCEEDED() ToMail(buying.commodity); buying.commodity = nil end
    function H.COMMODITY_PURCHASE_FAILED() buying.commodity = nil end
    function H.AUCTION_HOUSE_PURCHASE_COMPLETED(auctionID)
        ToMail(buying[auctionID]); buying[auctionID] = nil
    end
end

-- Net worth, under the bank window: your gold plus what your unbound items
-- (bags, bank, mail) would fetch on the auction house at the last scan
-- price. Items with no AH price count as nothing.
do
    local NW = {}
    -- tradeable by its kind: not bind-on-pickup (1) or a quest item (4)
    local function Tradeable(id)
        local bind = select(14, ItemInfo(id))
        return bind ~= 1 and bind ~= 4
    end
    local function AH(id)
        local p = DB.prices[priceKey]
        return p and p.items and p.items[id] or 0
    end
    -- this character, counted slot by slot (the game says what's bound)
    local function Mine()
        local v = { gold = GetMoney(), bags = 0, bank = 0, mail = 0 }
        local function Bags(list, key)
            for _, bag in ipairs(list) do
                local ok, n = pcall(C_Container.GetContainerNumSlots, bag)
                for slot = 1, (ok and n or 0) do
                    local info = C_Container.GetContainerItemInfo(bag, slot)
                    if info and info.itemID and not info.isBound then
                        v[key] = v[key] + AH(info.itemID) * (info.stackCount or 1)
                    end
                end
            end
        end
        Bags(BAGS, "bags")
        Bags(BANK, "bank")
        for id, n in pairs(Me().mail or {}) do
            if Tradeable(id) then v.mail = v.mail + AH(id) * n end
        end
        return v
    end
    -- another character, from what was last seen on them (an item you once
    -- equipped is bound, but looks like any other from here)
    local function Theirs(c)
        local t = c.gold or 0
        for _, loc in ipairs({ "bags", "bank", "mail" }) do
            for id, n in pairs(c[loc] or {}) do
                if Tradeable(id) then t = t + AH(id) * n end
            end
        end
        return t
    end
    function NW.Update()
        if not (NW.line and BankFrame and BankFrame:IsShown()) then return end
        local v = Mine()
        NW.mine = v
        NW.line:SetText("Net worth: " .. Coin(v.gold + v.bags + v.bank + v.mail))
        NW.btn:SetSize(NW.line:GetStringWidth() + 8, 18)
    end
    local function Tip(self)
        local v = NW.mine or Mine()
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
        GameTooltip:SetText("Net worth", 1, 1, 1)
        GameTooltip:AddLine("Your gold plus unbound items at their last AH scan price.", nil, nil, nil, true)
        GameTooltip:AddDoubleLine("Gold", Coin(v.gold), 1, .82, 0, 1, 1, 1)
        GameTooltip:AddDoubleLine("Bags", Coin(v.bags), 1, .82, 0, 1, 1, 1)
        GameTooltip:AddDoubleLine("Bank", Coin(v.bank), 1, .82, 0, 1, 1, 1)
        GameTooltip:AddDoubleLine("Mail", Coin(v.mail), 1, .82, 0, 1, 1, 1)
        local all, others = v.gold + v.bags + v.bank + v.mail, 0
        for k, c in pairs(DB.chars) do
            if k ~= me and (c.realm == nil or c.realm == realm) then
                others = others + 1
                all = all + Theirs(c)
            end
        end
        if others > 0 then
            GameTooltip:AddLine(" ")
            GameTooltip:AddDoubleLine("All characters", Coin(all), 1, .82, 0, 1, 1, 1)
        end
        GameTooltip:Show()
    end
    local f = CreateFrame("Frame")
    f:RegisterEvent("BANKFRAME_OPENED")
    f:SetScript("OnEvent", function(_, e)
        if e == "BANKFRAME_OPENED" and not NW.btn and BankFrame then
            local b = CreateFrame("Frame", nil, BankFrame)
            b:SetPoint("TOP", BankFrame, "BOTTOM", 0, -34)
            b:EnableMouse(true)
            b:SetScript("OnEnter", Tip)
            b:SetScript("OnLeave", GameTooltip_Hide)
            NW.line = b:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            NW.line:SetPoint("CENTER")
            NW.btn = b
            for _, ev in ipairs({ "BAG_UPDATE_DELAYED", "PLAYERBANKSLOTS_CHANGED", "PLAYER_MONEY" }) do
                pcall(f.RegisterEvent, f, ev)
            end
        end
        -- after the addon's own scans of this event have run
        C_Timer.After(0.2, NW.Update)
    end)
end

local readyTicker
-- The game's Post buttons: grayed out while a scan runs (posting fails
-- then), back to normal when it ends. Only their enabled state is touched,
-- after the game sets it, so the game's own posting code is untouched.
local function SellFrames()
    local ah = AuctionHouseFrame
    return ah and ah.CommoditiesSellFrame, ah and ah.ItemSellFrame
end
local postHooked
local function HookPostButtons()
    if postHooked then return end
    postHooked = true
    for _, f in ipairs({ SellFrames() }) do
        if f and f.UpdatePostButtonState then
            hooksecurefunc(f, "UpdatePostButtonState", function(self)
                if scanning and self.PostButton then self.PostButton:SetEnabled(false) end
            end)
        end
    end
end
local function RefreshPostButtons()
    for _, f in ipairs({ SellFrames() }) do
        if f and f.PostButton then
            if scanning then
                f.PostButton:SetEnabled(false)
            elseif f.UpdatePostButtonState then
                pcall(f.UpdatePostButtonState, f)    -- let the game decide again
            end
        end
    end
end

-- "Full Scan" button under the auction house window, by the tabs.
-- Click it to scan; it counts down when the server needs you to wait.
local scanButton

local function CreateScanButton()
    -- While a scan runs the auction house can't be used (searching, buying or
    -- posting then fails), so it's covered until the scan is done.
    local function SetAHCover(show)
        local ah = AuctionHouseFrame
        if not ah then return end
        local c = ah.fitpCover
        if not c and show then
            c = CreateFrame("Frame", nil, ah)
            c:SetPoint("TOPLEFT", 4, -24)
            c:SetPoint("BOTTOMRIGHT", -4, 4)
            c:SetFrameLevel(ah:GetFrameLevel() + 100)
            c:EnableMouse(true)
            c:EnableMouseWheel(true)
            c:SetScript("OnMouseWheel", function() end)
            local bg = c:CreateTexture(nil, "BACKGROUND")
            bg:SetAllPoints(); bg:SetColorTexture(0.03, 0.03, 0.05, 0.9)
            local t = c:CreateFontString(nil, "OVERLAY", "GameFontNormalHuge")
            t:SetPoint("CENTER", 0, 12)
            t:SetText("Scanning the auction house...")
            local t2 = c:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            t2:SetPoint("TOP", t, "BOTTOM", 0, -10)
            t2:SetText("You can use it again as soon as the scan finishes.")
            ah.fitpCover = c
        end
        if c then c:SetShown(show and true or false) end
    end

    -- One time, after the update that removed automatic scans: point at the
    -- Full Scan button and explain.
    local function ShowScanNotice(b)
        if DB.noAutoNotice or b.fitpNotice then return end
        local glow = CreateFrame("Frame", nil, b)
        glow:SetPoint("TOPLEFT", -6, 6)
        glow:SetPoint("BOTTOMRIGHT", 6, -6)
        glow:SetFrameLevel(b:GetFrameLevel() + 5)
        for _, side in ipairs({ { "TOPLEFT", "TOPRIGHT", nil, 3 }, { "BOTTOMLEFT", "BOTTOMRIGHT", nil, 3 },
            { "TOPLEFT", "BOTTOMLEFT", 3, nil }, { "TOPRIGHT", "BOTTOMRIGHT", 3, nil } }) do
            local e = glow:CreateTexture(nil, "OVERLAY")
            e:SetColorTexture(1, 0.82, 0, 1)
            e:SetPoint(side[1]); e:SetPoint(side[2])
            if side[3] then e:SetWidth(side[3]) else e:SetHeight(side[4]) end
        end
        local ag = glow:CreateAnimationGroup()
        ag:SetLooping("BOUNCE")
        local a = ag:CreateAnimation("Alpha")
        a:SetFromAlpha(1); a:SetToAlpha(0.25); a:SetDuration(0.6)
        ag:Play()

        local message = "Prices aren't scanned automatically any more. Click Full Scan whenever you want fresh auction prices."
        local function Done()
            DB.noAutoNotice = true
            ag:Stop(); glow:Hide()
            if HelpTip and HelpTip.Hide then pcall(HelpTip.Hide, HelpTip, b, message) end
            if b.fitpNoticeBox then b.fitpNoticeBox:Hide() end
            b.fitpNotice = nil
        end
        b.fitpNotice = Done
        -- the game's own gold-edged help bubble (with a "Got it" button and
        -- an arrow at the button), where the client has it
        if HelpTip and HelpTip.Show and HelpTip.Point and HelpTip.ButtonStyle then
            local ok = pcall(HelpTip.Show, HelpTip, b, {
                text = message,
                buttonStyle = HelpTip.ButtonStyle.GotIt,
                targetPoint = HelpTip.Point.TopEdgeCenter,
                alignment = HelpTip.Alignment and HelpTip.Alignment.Right or nil,
                offsetY = 4,
                onAcknowledgeCallback = Done,
                acknowledgeOnHide = false,
            }, b)
            if ok then return end
        end
        local box = CreateFrame("Frame", nil, b, "TooltipBackdropTemplate")
        b.fitpNoticeBox = box
        box:SetSize(280, 96)
        box:SetPoint("BOTTOMRIGHT", b, "TOPRIGHT", 0, 10)
        box:SetFrameStrata("FULLSCREEN_DIALOG")
        if not box.SetBackdrop then
            local bg = box:CreateTexture(nil, "BACKGROUND")
            bg:SetAllPoints(); bg:SetColorTexture(0.05, 0.05, 0.08, 0.95)
        end
        local title = box:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        title:SetPoint("TOPLEFT", 12, -10)
        title:SetText("Forever Item Tracker PLUS")
        local text = box:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        text:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -6)
        text:SetWidth(256); text:SetJustifyH("LEFT")
        text:SetText("Prices aren't scanned automatically any more. Click Full Scan whenever you want fresh auction prices.")
        local ok = CreateFrame("Button", nil, box, "UIPanelButtonTemplate")
        ok:SetSize(80, 20)
        ok:SetPoint("BOTTOMRIGHT", -10, 8)
        ok:SetText("Got it")
        ok:SetScript("OnClick", Done)
    end
    local ah = AuctionHouseFrame or AuctionFrame
    if scanButton or not ah then return end
    local b = CreateFrame("Button", nil, ah, "UIPanelButtonTemplate")
    scanButton = b
    b:SetSize(110, 22)
    b:SetPoint("TOPRIGHT", ah, "BOTTOMRIGHT", -6, -2)
    b:SetText("Full Scan")
    b:RegisterForClicks("LeftButtonUp")
    local function tip(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:AddLine("Full Scan")
        local p = DB.prices[priceKey]
        GameTooltip:AddLine("Last scan: " .. (p and p.time and Ago(time() - p.time) or "never"), 1, 1, 1)
        local wait = p and p.asked and SERVER_COOLDOWN - (time() - p.asked)
        if wait and wait > 0 then
            GameTooltip:AddLine(string.format("Next scan possible in %d min.", math.ceil(wait / 60)), 1, 0.5, 0.25)
        end
        GameTooltip:AddLine("Click to scan the auction house for prices.", 0.6, 0.6, 0.6, true)
        GameTooltip:Show()
    end
    -- the button's text counts down until the server allows the next scan
    -- (grayed while waiting; it stays clickable so right-click still works)
    local since, wasScanning = 1, false
    HookPostButtons()
    b:SetScript("OnUpdate", function(self, elapsed)
        if scanning ~= wasScanning then
            wasScanning = scanning
            RefreshPostButtons()
            SetAHCover(scanning)
        end
        since = since + elapsed
        if since < 1 then return end
        since = 0
        local p = DB.prices[priceKey]
        local wait = p and p.asked and SERVER_COOLDOWN - (time() - p.asked)
        if scanning then
            self:SetText("Scanning...")
            self:GetFontString():SetTextColor(0.6, 0.6, 0.6)
        elseif wait and wait > 0 then
            self:SetText(wait >= 60 and string.format("Scan in %dm", math.ceil(wait / 60))
                or string.format("Scan in %ds", wait))
            self:GetFontString():SetTextColor(0.6, 0.6, 0.6)
        else
            self:SetText("Full Scan")
            self:GetFontString():SetTextColor(1, 0.82, 0)
        end
    end)
    b.ShowNotice = ShowScanNotice
    b:SetScript("OnEnter", tip)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    b:SetScript("OnClick", function(self)
        if self.fitpNotice then self.fitpNotice() end
        TryScan(true)
        if GameTooltip:IsOwned(self) then tip(self) end
    end)
end

function H.AUCTION_HOUSE_SHOW()
    ahOpen = true
    CreateScanButton()
    if scanButton then scanButton.ShowNotice(scanButton) end
    Log("auction house opened")
    if ticker then ticker:Cancel(); ticker = nil end
    -- note in the scan log whenever the auction house goes busy / ready
    if readyTicker then readyTicker:Cancel() end
    local ready = C_AuctionHouse and C_AuctionHouse.IsThrottledMessageSystemReady
    if ready then
        local last = ready()
        Log("auction house ready for searches: %s", tostring(last))
        readyTicker = C_Timer.NewTicker(1, function()
            local now = ready()
            if now ~= last then
                Log("auction house is now %s", now and "ready for searches" or "busy")
                last = now
            end
        end)
    end
end
function H.AUCTION_HOUSE_CLOSED()
    if scanning then Log("auction house closed mid-scan (waiting=%s)", tostring(awaiting)) end
    ahOpen, awaiting, scanning = false, false, false
    if ticker then ticker:Cancel(); ticker = nil end
    if readyTicker then readyTicker:Cancel(); readyTicker = nil end
    StopWaiting()
    if bar then bar:Hide() end
end
H.AUCTION_ITEM_LIST_UPDATE = function() OnScanData("AUCTION_ITEM_LIST_UPDATE") end
-- the auction house's request queue: searches wait while it's busy
H.AUCTION_HOUSE_THROTTLED_SYSTEM_READY = function() Log("auction house ready for requests again") end
H.AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED = function() Log("auction house dropped a request (busy)") end
H.AUCTION_HOUSE_THROTTLED_MESSAGE_QUEUED = function() Log("auction house queued a request (busy)") end
H.AUCTION_HOUSE_THROTTLED_MESSAGE_SENT = function() Log("auction house sent a queued request") end
-- Any search on the auction house updates the prices it shows, full scan or not.
local function SeenBrowse(results)
    if not (results and Hist.Seen) then return end
    local low = {}
    for _, r in ipairs(results) do
        local id = r.itemKey and r.itemKey.itemID
        if id and r.minPrice and r.minPrice > 0 and (not low[id] or r.minPrice < low[id]) then low[id] = r.minPrice end
    end
    for id, v in pairs(low) do Hist.Seen(id, v) end
end
H.AUCTION_HOUSE_BROWSE_RESULTS_UPDATED = function()
    local r = C_AuctionHouse.GetBrowseResults and C_AuctionHouse.GetBrowseResults()
    Log("search results arrived: %s", r and #r or "?")
    if not scanning then pcall(SeenBrowse, r) end
end
H.AUCTION_HOUSE_BROWSE_RESULTS_ADDED = function(added)
    if not scanning then pcall(SeenBrowse, added) end
end
-- one commodity's listings (cheapest first)
H.COMMODITY_SEARCH_RESULTS_UPDATED = function(itemID)
    if scanning or not (itemID and C_AuctionHouse.GetCommoditySearchResultInfo) then return end
    local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, 1)
    if r and r.unitPrice then pcall(Hist.Seen, itemID, r.unitPrice) end
end
-- one item's listings: the cheapest buyout among them
H.ITEM_SEARCH_RESULTS_UPDATED = function(itemKey)
    if scanning or not (itemKey and itemKey.itemID and C_AuctionHouse.GetNumItemSearchResults) then return end
    local low
    for i = 1, C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0 do
        local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
        local b = r and r.buyoutAmount
        if b and b > 0 and (not low or b < low) then low = b end
    end
    if low then pcall(Hist.Seen, itemKey.itemID, low) end
end
H.AUCTION_HOUSE_BROWSE_FAILURE = function() Log("a search failed") end
H.AUCTION_HOUSE_NEW_RESULTS_RECEIVED = function() Log("new search results received") end
H.REPLICATE_ITEM_LIST_UPDATE = function() OnScanData("REPLICATE_ITEM_LIST_UPDATE") end

local f = CreateFrame("Frame")
H.frame = f
f:RegisterEvent("ADDON_LOADED")
f:RegisterEvent("PLAYER_LOGIN")
f:SetScript("OnEvent", function(_, e, ...)
    local fn = H[e]
    if type(fn) == "function" then fn(...) end
end)

---------------------------------------------------------------------------
-- /fitp, /itemtracker
---------------------------------------------------------------------------
---------------------------------------------------------------------------
-- Talking to a banker opens your bank straight away (hold Shift to see
-- the banker's dialogue instead).
---------------------------------------------------------------------------
do
    local BANK_ICON = 132050                      -- the gossip "bank" icon
    local f = CreateFrame("Frame")
    f:RegisterEvent("GOSSIP_SHOW")
    f:SetScript("OnEvent", function()
        if IsShiftKeyDown() then return end
        if C_GossipInfo and C_GossipInfo.GetOptions then
            for _, o in ipairs(C_GossipInfo.GetOptions() or {}) do
                local icon = o.icon or o.overrideIconID
                if icon == BANK_ICON or icon == "Interface\\GossipFrame\\BankerGossipIcon"
                    or (o.name and o.name:lower():find("deposit box")) then
                    C_GossipInfo.SelectOption(o.gossipOptionID)
                    return
                end
            end
        elseif GetGossipOptions and SelectGossipOption then
            local opts = { GetGossipOptions() }
            for i = 1, #opts, 2 do
                if opts[i + 1] == "banker" then SelectGossipOption((i + 1) / 2); return end
            end
        end
    end)
end

---------------------------------------------------------------------------
-- Sort bags by value: a button on your bags puts the most valuable stacks
-- first. A stack's value is its count times the higher of its AH price (last
-- scan) and vendor price. Out of combat only; items are swapped one pair at
-- a time, waiting for each move to finish.
---------------------------------------------------------------------------
do
    local S = { running = false }

    local function Slots()
        local list = {}
        for bag = 0, (NUM_BAG_SLOTS or 4) do
            -- only ordinary bags (profession bags hold only their own kind)
            local family = bag == 0 and 0 or select(2, C_Container.GetContainerNumFreeSlots(bag))
            if family == 0 then
                for slot = 1, C_Container.GetContainerNumSlots(bag) do list[#list + 1] = { bag, slot } end
            end
        end
        return list
    end

    local function Value(info)
        if not info then return -1 end
        local p = DB.prices[priceKey]
        local ah = p and p.items and p.items[info.itemID] or 0
        local vendor = ItemInfo and select(11, ItemInfo(info.itemID)) or 0
        return math.max(ah or 0, vendor or 0) * (info.stackCount or 1)
    end

    -- what should come first: higher value, then by item and bigger stacks
    local function Key(info)
        if not info then return { -1, 0, 0 } end
        return { Value(info), info.itemID or 0, info.stackCount or 1 }
    end
    local function Before(a, b)
        if a[1] ~= b[1] then return a[1] > b[1] end
        if a[2] ~= b[2] then return a[2] < b[2] end
        return a[3] > b[3]
    end
    local function Same(a, b) return a[1] == b[1] and a[2] == b[2] and a[3] == b[3] end

    -- Each tick: work out the whole sorted order, then make every swap whose
    -- two slots aren't still busy from an earlier move, all at once.
    local function Step()
        if InCombatLockdown() then S.Stop("stopped: you entered combat"); return end
        if GetCursorInfo() then return end
        local slots = Slots()
        local keys, locked = {}, {}
        for i, s in ipairs(slots) do
            local info = C_Container.GetContainerItemInfo(s[1], s[2])
            keys[i] = Key(info)
            locked[i] = info and info.isLocked
        end
        local touched, made, waiting = {}, 0, false
        for t = 1, #slots do
            local best = t
            for i = t + 1, #slots do
                if Before(keys[i], keys[best]) then best = i end
            end
            if best ~= t and not Same(keys[best], keys[t]) then
                if locked[t] or locked[best] or touched[t] or touched[best] then
                    waiting = true
                else
                    C_Container.PickupContainerItem(slots[best][1], slots[best][2])
                    C_Container.PickupContainerItem(slots[t][1], slots[t][2])
                    touched[t], touched[best] = true, true
                    made = made + 1
                end
                keys[t], keys[best] = keys[best], keys[t]
            end
        end
        S.moves = S.moves + made
        if S.moves > 1000 then S.Stop("stopped after 1000 moves"); return end
        if made == 0 and not waiting then S.Stop() end
    end

    -- a cover over the bags while sorting, so you don't watch items jump about
    function S.Cover(show)
        for _, name in ipairs({ "ContainerFrameCombinedBags", "ContainerFrame1" }) do
            local fr = _G[name]
            if fr and fr.fitpSort then
                local c = fr.fitpCover
                if not c then
                    c = CreateFrame("Frame", nil, fr)
                    c:SetPoint("TOPLEFT", 8, -56)
                    c:SetPoint("BOTTOMRIGHT", -8, 30)
                    c:SetFrameLevel(fr:GetFrameLevel() + 50)
                    c:EnableMouse(true)                   -- no clicking items mid-sort
                    local bg = c:CreateTexture(nil, "BACKGROUND")
                    bg:SetAllPoints(); bg:SetColorTexture(0.04, 0.04, 0.06, 0.92)
                    c.text = c:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
                    c.text:SetPoint("CENTER")
                    c.text:SetText("Sorting by value...")
                    fr.fitpCover = c
                end
                c:SetShown(show)
            end
        end
    end

    function S.Stop(why)
        if S.ticker then S.ticker:Cancel(); S.ticker = nil end
        S.running = false
        S.Cover(false)
        if why then Msg("bag sort %s.", why) end
    end

    function S.Start()
        if S.running then return end
        if InCombatLockdown() then Msg("can't sort bags in combat."); return end
        S.running, S.moves = true, 0
        S.Cover(true)
        S.ticker = C_Timer.NewTicker(0.05, Step)
    end

    local function AddButton(frame)
        if not frame or frame.fitpSort then return end
        local b = CreateFrame("Button", nil, frame)
        frame.fitpSort = b
        -- bottom-left of the bags, on the empty end of the money bar (level with
        -- the money), so the game's own layout is left untouched
        b:SetSize(22, 12)
        local money = frame.MoneyFrame or _G[(frame:GetName() or "") .. "MoneyFrame"]
        local function Place()
            local y = 8
            if money and money:GetBottom() and frame:GetBottom() then
                y = money:GetBottom() + money:GetHeight() / 2 - frame:GetBottom() - 6
            end
            b:ClearAllPoints()
            b:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", 16, y)
        end
        Place()
        frame:HookScript("OnShow", function() C_Timer.After(0, Place) end)
        b:SetFrameLevel(frame:GetFrameLevel() + 10)
        -- the same small gold coin as the money display beside it
        local icon = b:CreateTexture(nil, "ARTWORK")
        icon:SetSize(12, 12)
        icon:SetPoint("LEFT")
        icon:SetTexture("Interface\\MoneyFrame\\UI-GoldIcon")
        -- and a thin down arrow (most valuable first): a line with a V at the bottom
        local arrow = CreateFrame("Frame", nil, b)
        arrow:SetSize(7, 12)
        arrow:SetPoint("LEFT", icon, "RIGHT", 2, 0)
        local parts = {}
        local shaft = arrow:CreateTexture(nil, "ARTWORK")
        shaft:SetSize(1.5, 11)
        shaft:SetPoint("TOP", 0, 0)
        parts[1] = shaft
        for i, side in ipairs({ -1, 1 }) do
            local wing = arrow:CreateTexture(nil, "ARTWORK")
            -- each wing runs from the tip up and outward, so their ends meet at the point
            wing:SetSize(1.5, 5)
            wing:SetPoint("CENTER", arrow, "BOTTOM", side * 1.6, 0.5 + 1.9)
            wing:SetRotation(-side * math.rad(40))
            parts[i + 1] = wing
        end
        function arrow:SetVertexColor(r, g, bl)
            for _, t in ipairs(parts) do t:SetColorTexture(r, g, bl, 1) end
        end
        arrow:SetVertexColor(0.9, 0.9, 0.9)
        icon:SetVertexColor(0.9, 0.9, 0.9)
        local hl = b:CreateTexture(nil, "HIGHLIGHT")
        hl:SetAllPoints(icon)
        hl:SetTexture("Interface\\MoneyFrame\\UI-GoldIcon")
        hl:SetBlendMode("ADD")
        b:SetScript("OnMouseDown", function() icon:SetVertexColor(0.7, 0.7, 0.7); arrow:SetVertexColor(0.7, 0.7, 0.7) end)
        b:SetScript("OnMouseUp", function() icon:SetVertexColor(0.9, 0.9, 0.9); arrow:SetVertexColor(0.9, 0.9, 0.9) end)
        b:SetScript("OnClick", S.Start)
        b:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_LEFT")
            GameTooltip:AddLine("Sort by value")
            GameTooltip:AddLine("Most valuable stacks first.", 1, 1, 1)
            GameTooltip:Show()
        end)
        b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    end

    local f = CreateFrame("Frame")
    f:RegisterEvent("PLAYER_LOGIN")
    f:SetScript("OnEvent", function()
        for _, name in ipairs({ "ContainerFrameCombinedBags", "ContainerFrame1" }) do
            local fr = _G[name]
            if fr then
                if fr:IsShown() then AddButton(fr) end
                fr:HookScript("OnShow", function(self) AddButton(self) end)
            end
        end
    end)
end

local LedgerRefresh
---------------------------------------------------------------------------
-- Ledger: a list of every money transaction on every character, like a
-- spreadsheet: when, who, source, what it was, amount. Each change in your
-- gold is filed under whatever you were doing at that moment (selling to a
-- vendor, taking mail, a flight...) with the item, quest, player or place.
-- Opened from the minimap button (or /fitp ledger).
---------------------------------------------------------------------------
local OpenLedger
do
    local MAX_ROWS = 10000              -- oldest are dropped past this

    local open = {}                     -- game windows open right now
    local expectCat, expectDetail, expectUntil = nil, nil, 0
    local windowDetail = {}             -- detail for an open window (trade partner, quest...)
    local lastMoney

    -- a money change in the next few seconds belongs to this
    local function Expect(cat, detail)
        expectCat, expectDetail, expectUntil = cat, detail, GetTime() + 3
    end

    local ORDER = { "trade", "loot", "quest", "ah", "merchant", "train", "taxi", "guild", "mail", "npc" }
    local SOURCE = { trade = "Trade", loot = "Loot", quest = "Quest", ah = "Auction house",
        merchant = "Vendor", train = "Training", taxi = "Flight", guild = "Guild bank", mail = "Mail",
        repair = "Repair", respec = "Respec", npc = "NPC service", spent = "Other spending", other = "Other" }

    -- things that only ever cost money: a gain in the same moment (selling
    -- right after repairing, say) isn't theirs
    local SPEND_ONLY = { repair = true, taxi = true, train = true, respec = true, npc = true }
    -- ...and repairs, flights and respecs are one payment each
    local ONE_PAYMENT = { repair = true, taxi = true, respec = true }

    local function Context(delta)
        if expectCat and GetTime() < expectUntil and not (SPEND_ONLY[expectCat] and delta > 0) then
            local cat, detail = expectCat, expectDetail
            if ONE_PAYMENT[cat] then expectCat = nil end
            return cat, detail
        end
        for _, w in ipairs(ORDER) do
            if open[w] and not (SPEND_ONLY[w] and delta > 0) then return w, windowDetail[w] end
        end
        -- gold that arrives with no window open is your share of group loot;
        -- gold that leaves is never loot
        if delta < 0 then return "spent", nil end
        return "loot", nil
    end

    -- Loot and Other are many small amounts: one row per character per day,
    -- added up, with how many times
    local ROLLUP = { Loot = true, Other = true }
    local function Day(t) return date("%Y-%m-%d", t) end
    local function RollupText(source, n)
        if source == "Loot" then return n == 1 and "looted once" or ("looted " .. n .. " times") end
        return n == 1 and "1 change" or (n .. " changes")
    end
    local function AddToRollup(source, who, t, delta, n)
        local today = Day(t)
        for i = #DB.ledger, 1, -1 do
            local r = DB.ledger[i]
            if Day(r[1]) ~= today then break end
            if r[2] == who and r[3] == source then
                r[1], r[5], r[7] = t, r[5] + delta, (r[7] or 1) + n
                r[4] = RollupText(source, r[7])
                return true
            end
        end
    end

    local function Record(delta)
        DB.ledger = DB.ledger or {}
        local cat, detail = Context(delta)
        local c = Me()
        local source = SOURCE[cat] or cat
        if ROLLUP[source] then
            if not AddToRollup(source, me, time(), delta, 1) then
                table.insert(DB.ledger, { time(), me, source, RollupText(source, 1), delta, c.class, 1 })
            end
            if LedgerRefresh then LedgerRefresh() end
            return
        end
        table.insert(DB.ledger, { time(), me, source, detail or "", delta, c.class })
        while #DB.ledger > MAX_ROWS do table.remove(DB.ledger, 1) end
        if LedgerRefresh then LedgerRefresh() end
    end

    local function Name(link) return link and (link:match("%[(.-)%]") or link) end

    local ev = CreateFrame("Frame")
    local WINDOWS = {
        MERCHANT_SHOW = { "merchant", true }, MERCHANT_CLOSED = { "merchant", false },
        AUCTION_HOUSE_SHOW = { "ah", true }, AUCTION_HOUSE_CLOSED = { "ah", false },
        MAIL_SHOW = { "mail", true }, MAIL_CLOSED = { "mail", false },
        TRADE_SHOW = { "trade", true }, TRADE_CLOSED = { "trade", false },
        TRAINER_SHOW = { "train", true }, TRAINER_CLOSED = { "train", false },
        TAXIMAP_OPENED = { "taxi", true }, TAXIMAP_CLOSED = { "taxi", false },
        GUILDBANKFRAME_OPENED = { "guild", true }, GUILDBANKFRAME_CLOSED = { "guild", false },
        LOOT_OPENED = { "loot", true }, LOOT_CLOSED = { "loot", false },
        QUEST_COMPLETE = { "quest", true }, QUEST_FINISHED = { "quest", false },
        GOSSIP_SHOW = { "npc", true }, GOSSIP_CLOSED = { "npc", false },
    }
    local INTERACTION = {}
    if Enum and Enum.PlayerInteractionType then
        local T = Enum.PlayerInteractionType
        for name, w in pairs({ Merchant = "merchant", Trainer = "train", TaxiNode = "taxi",
            MailInfo = "mail", GuildBanker = "guild", Auctioneer = "ah" }) do
            if T[name] then INTERACTION[T[name]] = w end
        end
    end
    local AFTER = { TRADE_CLOSED = "trade", LOOT_CLOSED = "loot", QUEST_FINISHED = "quest" }

    local function NPCName() return UnitName("npc") or UnitName("target") end

    ev:SetScript("OnEvent", function(_, e, arg)
        if e == "PLAYER_ENTERING_WORLD" then
            lastMoney = GetMoney()
        elseif e == "PLAYER_MONEY" then
            local now = GetMoney()
            if lastMoney and DB and me and now ~= lastMoney then Record(now - lastMoney) end
            lastMoney = now
        elseif e == "PLAYER_INTERACTION_MANAGER_FRAME_SHOW" then
            local w = INTERACTION[arg]
            if w then open[w] = true; windowDetail[w] = (w == "merchant" or w == "train") and NPCName() or nil end
        elseif e == "PLAYER_INTERACTION_MANAGER_FRAME_HIDE" then
            if INTERACTION[arg] then open[INTERACTION[arg]] = false end
        elseif e == "QUEST_TURNED_IN" then
            local title = C_QuestLog and C_QuestLog.GetTitleForQuestID and C_QuestLog.GetTitleForQuestID(arg)
            Expect("quest", title or windowDetail.quest)
        elseif e == "CONFIRM_TALENT_WIPE" then
            -- the talent reset popup is up; paying happens when you accept it
            windowDetail.respec = NPCName()
        elseif e == "CHAT_MSG_MONEY" then
            Expect("loot", windowDetail.loot)
        elseif WINDOWS[e] then
            local w, isOpen = WINDOWS[e][1], WINDOWS[e][2]
            if isOpen then
                if w == "trade" then windowDetail.trade = "with " .. (UnitName("NPC") or "?")
                elseif w == "quest" then windowDetail.quest = GetTitleText and GetTitleText()
                elseif w == "loot" then windowDetail.loot = UnitExists("target") and UnitIsDead("target") and UnitName("target") or nil
                elseif w == "merchant" or w == "train" or w == "npc" then windowDetail[w] = NPCName() end
            end
            open[w] = isOpen
            if AFTER[e] then Expect(AFTER[e], windowDetail[AFTER[e]]) end
        end
    end)
    for e in pairs(WINDOWS) do pcall(ev.RegisterEvent, ev, e) end
    for _, e in ipairs({ "PLAYER_ENTERING_WORLD", "PLAYER_MONEY", "PLAYER_INTERACTION_MANAGER_FRAME_SHOW",
        "PLAYER_INTERACTION_MANAGER_FRAME_HIDE", "QUEST_TURNED_IN", "CHAT_MSG_MONEY", "CONFIRM_TALENT_WIPE" }) do
        pcall(ev.RegisterEvent, ev, e)
    end

    -- what exactly the money was for
    local function Hook(tbl, name, fn)
        if tbl and tbl[name] then hooksecurefunc(tbl, name, fn) end
    end
    local function Count(n) return (n and n > 1) and (" x" .. n) or "" end
    Hook(_G, "RepairAllItems", function(guild) Expect("repair", guild and "all (guild bank)" or "all items") end)
    local function RepairOne()
        if InRepairMode and InRepairMode() then Expect("repair", "one item") end
    end
    Hook(_G, "PickupInventoryItem", RepairOne)
    -- selling: right-clicking an item at a vendor
    local function Sold(bag, slot)
        if not open.merchant or not C_Container then return end
        local info = C_Container.GetContainerItemInfo(bag, slot)
        if info and info.hyperlink then
            Expect("merchant", "sold " .. Name(info.hyperlink) .. Count(info.stackCount))
        end
    end
    Hook(C_Container, "UseContainerItem", Sold)
    Hook(C_Container, "PickupContainerItem", function(bag, slot)
        RepairOne()
        if open.merchant and not (InRepairMode and InRepairMode()) then Sold(bag, slot) end
    end)
    Hook(_G, "BuyMerchantItem", function(i, n)
        Expect("merchant", "bought " .. (Name(GetMerchantItemLink and GetMerchantItemLink(i)) or "item") .. Count(n))
    end)
    Hook(_G, "BuybackItem", function(i)
        Expect("merchant", "bought back " .. (Name(GetBuybackItemLink and GetBuybackItemLink(i)) or "item"))
    end)
    Hook(_G, "BuyTrainerService", function(i)
        local name = GetTrainerServiceInfo and GetTrainerServiceInfo(i)
        Expect("train", name)
    end)
    for _, t in ipairs({ _G, C_Talent or false }) do
        Hook(t or nil, "ConfirmTalentWipe", function()
            local at = windowDetail.respec
            Expect("respec", "talents" .. (at and (" at " .. at) or ""))
        end)
    end
    Hook(_G, "TakeTaxiNode", function(i) Expect("taxi", "to " .. (TaxiNodeName and TaxiNodeName(i) or "?")) end)
    -- mail: auction house sales and refunds, or money from a player
    local function MailMoney(i)
        local kind, itemName, player = nil, nil, nil
        if GetInboxInvoiceInfo then kind, itemName, player = GetInboxInvoiceInfo(i) end
        if kind then
            local what = kind == "seller" and "sold " or kind == "buyer" and "bought " or (kind .. " ")
            Expect("ah", what .. (itemName or "?") .. (player and player ~= "" and (" (" .. player .. ")") or ""))
        else
            local _, _, sender, subject = GetInboxHeaderInfo(i)
            Expect("mail", (sender or "?") .. (subject and subject ~= "" and (": " .. subject) or ""))
        end
    end
    Hook(_G, "TakeInboxMoney", MailMoney)
    Hook(_G, "AutoLootMailItem", MailMoney)
    Hook(_G, "SendMail", function(to) Expect("mail", "postage to " .. (to or "?")) end)
    -- auction house: buying and posting
    if C_AuctionHouse then
        Hook(C_AuctionHouse, "ConfirmCommoditiesPurchase", function(id, n)
            Expect("ah", "bought " .. (C_Item.GetItemNameByID(id) or "item") .. Count(n))
        end)
        -- gear and other one-off auctions: look the auction up for its item
        Hook(C_AuctionHouse, "PlaceBid", function(auctionID, amount)
            local info = C_AuctionHouse.GetAuctionInfoByID and C_AuctionHouse.GetAuctionInfoByID(auctionID)
            local name = info and info.itemLink and Name(info.itemLink)
            if not name and info and info.itemKey and C_Item.GetItemNameByID then
                name = C_Item.GetItemNameByID(info.itemKey.itemID)
            end
            local bid = info and info.buyoutAmount and amount and amount < info.buyoutAmount
            Expect("ah", (bid and "bid on " or "bought ") .. (name or "item")
                .. ((info and info.quantity and info.quantity > 1) and (" x" .. info.quantity) or ""))
        end)
        Hook(C_AuctionHouse, "PostCommodity", function(loc, _, n)
            local link = loc and C_Item.GetItemLink and C_Item.GetItemLink(loc)
            Expect("ah", "deposit " .. (Name(link) or "item") .. Count(n))
        end)
        Hook(C_AuctionHouse, "PostItem", function(loc)
            local link = loc and C_Item.GetItemLink and C_Item.GetItemLink(loc)
            Expect("ah", "deposit " .. (Name(link) or "item"))
        end)
    end

    -----------------------------------------------------------------------
    -- The window: a sortable table
    -----------------------------------------------------------------------
    local win
    local who = nil                     -- character key, or nil for everyone
    local sortCol, sortDesc = 1, true
    local offset = 0
    local ROW_H, VISIBLE = 19, 20
    local TABLE_W = 780
    local COLS = {                       -- title, width, field, align
        { "Date", 130, 1, "LEFT" }, { "Character", 130, 2, "LEFT" }, { "Source", 110, 3, "LEFT" },
        { "Details", 265, 4, "LEFT" }, { "Amount", 145, 5, "RIGHT" },
    }
    -- the first view: one row per source; click one for its transactions
    local SUMMARY = {
        { "Source", 250, nil, "LEFT" }, { "Transactions", 115, nil, "RIGHT" }, { "Earned", 135, nil, "RIGHT" },
        { "Spent", 135, nil, "RIGHT" }, { "Net", 145, nil, "RIGHT" },
    }
    local source = nil                   -- nil: the list of sources
    -- the search: .text (lower case, "" for none), .range (to go back to when it's
    -- cleared); .List(): showing transactions (one source, or search results), not sources
    local Find = { text = "" }
    function Find.List() return source ~= nil or Find.text ~= "" end
    local sumCol, sumDesc = nil, true    -- sources list sort (nil: busiest first)

    -- time ranges for the dropdown; each gives (from, to) in seconds
    local function Midnight(daysAgo)
        local t = date("*t")
        t.hour, t.min, t.sec = 0, 0, 0
        return time(t) - (daysAgo or 0) * 86400
    end
    local RANGES = {
        { "Today", function() return Midnight(0), math.huge end },
        { "Yesterday", function() return Midnight(1), Midnight(0) end },
        { "Last 7 days", function() return Midnight(6), math.huge end },
        { "Last 30 days", function() return Midnight(29), math.huge end },
        { "All time", function() return 0, math.huge end },
    }
    local range = 1

    local function Filtered()
        local list = {}
        local from, to = RANGES[range][2]()
        for _, r in ipairs(DB.ledger or {}) do
            if (not who or r[2] == who) and r[1] >= from and r[1] < to
                and (not source or r[3] == source)
                and (Find.text == "" or (r[4] or ""):lower():find(Find.text, 1, true)
                    or (r[3] or ""):lower():find(Find.text, 1, true)) then
                list[#list + 1] = r
            end
        end
        local f = COLS[sortCol][3]
        table.sort(list, function(a, b)
            local x, y = a[f], b[f]
            if x == y then x, y = a[1], b[1] end
            if sortDesc then return x > y else return x < y end
        end)
        return list
    end

    local function CharText(r)
        local c = DB.chars[r[2]]
        if c then return ColoredName(c) end
        return (r[2] or "?"):match("^(.-)%-") or r[2]
    end

    local function AmountText(n)
        if n >= 0 then return "|cff33ff33+|r" .. Coin(n) end
        return "|cffff4444-|r" .. Coin(-n)
    end

    function LedgerRefresh()
        if not (win and win:IsShown()) then return end
        if win.price and win.price:IsShown() then return end
        win.who:SetText(who and ColoredName(DB.chars[who]) or "All characters")
        win.rangeButton:SetText(RANGES[range][1] .. "  v")
        local list = Filtered()
        local listMode = Find.List()
        local cols = listMode and COLS or SUMMARY
        win.Layout(cols)
        win.back:SetShown(listMode)
        local title = source and ("Ledger: " .. source) or "Ledger"
        if Find.text ~= "" then title = title .. (source and ", " or ": ") .. "\"" .. win.search:GetText() .. "\"" end
        win.title:SetText(title)
        local shown
        if listMode then
            shown = list
        else
            -- add up per source, busiest first
            local by, order = {}, {}
            for _, r in ipairs(list) do
                local e = by[r[3]]
                if not e then e = { r[3], 0, 0, 0 }; by[r[3]] = e; order[#order + 1] = e end
                e[2] = e[2] + (r[7] or 1)
                if r[5] > 0 then e[3] = e[3] + r[5] else e[4] = e[4] - r[5] end
            end
            for _, e in ipairs(order) do e[5] = e[3] - e[4] end
            table.sort(order, function(a, b)
                if not sumCol then return a[3] + a[4] > b[3] + b[4] end
                local x, y = a[sumCol], b[sumCol]
                if x == y then return a[1] < b[1] end
                if sumDesc then return x > y else return x < y end
            end)
            shown = order
        end
        offset = math.max(0, math.min(offset, #shown - VISIBLE))
        for i, row in ipairs(win.rows) do
            local r = shown[offset + i]
            row.key = nil
            for j = 1, #row.money do row.money[j]:Hide(); row.cells[j]:Show() end
            local function Money(j, amount, signed)
                row.cells[j]:Hide()
                row.money[j]:Set(amount, signed)
            end
            if r and listMode then
                row.cells[1]:SetText(date("%m/%d %H:%M", r[1]))
                row.cells[2]:SetText(CharText(r))
                row.cells[3]:SetText(r[3])
                row.cells[4]:SetText(r[4])
                Money(5, r[5], true)
                row:Show()
            elseif r then
                row.key = r[1]
                row.cells[1]:SetText(r[1])
                row.cells[2]:SetText(r[2])
                if r[3] > 0 then Money(3, r[3]) else row.cells[3]:SetText("|cff808080-|r") end
                if r[4] > 0 then Money(4, r[4]) else row.cells[4]:SetText("|cff808080-|r") end
                Money(5, r[3] - r[4], true)
                row:Show()
            else
                row:Hide()
            end
        end
        if #shown == 0 then
            win.empty:SetText(Find.text ~= "" and ("Nothing matching \"" .. win.search:GetText() .. "\" for "
                .. RANGES[range][1]:lower() .. ".") or ("No transactions for " .. RANGES[range][1]:lower() .. "."))
        end
        win.empty:SetShown(#shown == 0)
        local earned, spent = 0, 0
        for _, r in ipairs(list) do
            if r[5] > 0 then earned = earned + r[5] else spent = spent - r[5] end
        end
        local net = earned - spent
        win.foot:SetText(string.format("%d transactions   Earned %s   Spent %s   Net %s",
            #list, Coin(earned), Coin(spent), (net >= 0 and "|cff33ff33+|r" or "|cffff4444-|r") .. Coin(math.abs(net))))
        win.pos:SetText(#shown > VISIBLE and string.format("%d-%d of %d", offset + 1,
            math.min(offset + VISIBLE, #shown), #shown) or "")
        for i, h in ipairs(win.heads) do
            local active = (listMode and i == sortCol) or (not listMode and i == sumCol)
            local desc = listMode and sortDesc or sumDesc
            h.text:SetText(cols[i][1] .. (active and (desc and " v" or " ^") or ""))
        end
        win.tip:SetText(listMode and "Scroll to move (Shift: a page). Click a column to sort."
            or "Click a source to see its transactions. Click a column to sort.")
    end

    -- A money cell: gold, silver and copper each in their own right-aligned
    -- slot, so amounts line up in columns down the table.
    local ICON = {
        g = "|TInterface\\MoneyFrame\\UI-GoldIcon:0:0:2:0|t",
        s = "|TInterface\\MoneyFrame\\UI-SilverIcon:0:0:2:0|t",
        c = "|TInterface\\MoneyFrame\\UI-CopperIcon:0:0:2:0|t",
    }
    local SLOT = 36                      -- width of the silver and copper slots
    local function MoneyCell(parent)
        local m = CreateFrame("Frame", nil, parent)
        m:SetHeight(ROW_H)
        local function fs()
            local f = m:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            f:SetJustifyH("RIGHT"); f:SetWordWrap(false)
            return f
        end
        m.c = fs(); m.c:SetPoint("RIGHT", 0, 0); m.c:SetWidth(SLOT)
        m.s = fs(); m.s:SetPoint("RIGHT", m.c, "LEFT", 0, 0); m.s:SetWidth(SLOT)
        m.g = fs(); m.g:SetPoint("RIGHT", m.s, "LEFT", 0, 0)
        m.sign = fs(); m.sign:SetPoint("RIGHT", m.g, "LEFT", -2, 0); m.sign:SetWidth(10)
        function m:Set(amount, signed)
            local n = math.abs(amount)
            local g, sv, c = math.floor(n / 10000), math.floor(n / 100) % 100, n % 100
            self.g:SetText(g > 0 and (g .. ICON.g) or "")
            self.s:SetText((g > 0 or sv > 0) and (sv .. ICON.s) or "")
            self.c:SetText(c .. ICON.c)
            if signed then
                self.sign:SetText(amount >= 0 and "|cff33ff33+|r" or "|cffff4444-|r")
            else
                self.sign:SetText("")
            end
            self:Show()
        end
        return m
    end

    local function CSV()
        local out = { "Date,Character,Source,Details,Amount (copper)" }
        local function q(v)
            local text = tostring(v):gsub('"', '""')
            return '"' .. text .. '"'
        end
        for _, r in ipairs(Filtered()) do
            out[#out + 1] = table.concat({ q(date("%Y-%m-%d %H:%M:%S", r[1])), q(r[2]), q(r[3]), q(r[4]), r[5] }, ",")
        end
        return table.concat(out, "\n")
    end

    local function Build()
        local W = 20 + TABLE_W + 20
        win = CreateFrame("Frame", "ForeverItemTrackerLedger", UIParent, "BasicFrameTemplateWithInset")
        win:SetSize(W, 30 + 40 + 20 + VISIBLE * ROW_H + 50)
        win:SetPoint("CENTER")
        win:SetFrameStrata("DIALOG")
        win:SetMovable(true)
        win:EnableMouse(true)
        win:RegisterForDrag("LeftButton")
        win:SetScript("OnDragStart", win.StartMoving)
        win:SetScript("OnDragStop", win.StopMovingOrSizing)
        win:SetClampedToScreen(true)
        tinsert(UISpecialFrames, "ForeverItemTrackerLedger")
        local title = win.TitleText or win:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        if not win.TitleText then title:SetPoint("TOP", 0, -5) end
        title:SetText("Ledger")
        win.title = title

        -- character filter
        local prev = CreateFrame("Button", nil, win, "UIPanelButtonTemplate")
        prev:SetSize(24, 22); prev:SetPoint("TOPLEFT", 14, -32); prev:SetText("<")
        win.who = win:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        win.who:SetPoint("LEFT", prev, "RIGHT", 8, 0)
        win.who:SetWidth(180); win.who:SetJustifyH("LEFT")
        local nxt = CreateFrame("Button", nil, win, "UIPanelButtonTemplate")
        nxt:SetSize(24, 22); nxt:SetPoint("LEFT", win.who, "RIGHT", 4, 0); nxt:SetText(">")
        local function Step(dir)
            local list = SortedChars()
            local pos = 0
            for i, k in ipairs(list) do if k == who then pos = i end end
            pos = (pos + dir) % (#list + 1)
            who = pos > 0 and list[pos] or nil
            offset = 0
            LedgerRefresh()
        end
        prev:SetScript("OnClick", function() Step(-1) end)
        nxt:SetScript("OnClick", function() Step(1) end)

        -- copy as CSV (for a real spreadsheet)
        local export = CreateFrame("Button", nil, win, "UIPanelButtonTemplate")
        export:SetSize(110, 22); export:SetPoint("TOPRIGHT", -14, -32); export:SetText("Copy as CSV")

        -- time range: a button that opens a small list of ranges. (The game's
        -- own dropdown menus share their menu system with the right-click
        -- unit menu, and using them from an addon gets Set Focus / Target
        -- Marker Icon there blocked, so this one is home-made.)
        local function SetRange(i) range = i; offset = 0; LedgerRefresh() end
        local rb = CreateFrame("Button", nil, win, "UIPanelButtonTemplate")
        rb:SetSize(130, 22)
        rb:SetPoint("RIGHT", export, "LEFT", -10, 0)
        win.rangeButton = rb
        local list = CreateFrame("Frame", nil, rb, "TooltipBackdropTemplate")
        list:SetPoint("TOPLEFT", rb, "BOTTOMLEFT", 0, -2)
        list:SetSize(130, #RANGES * 20 + 10)
        list:SetFrameStrata("FULLSCREEN_DIALOG")
        list:Hide()
        if not list.SetBackdrop then
            local bg = list:CreateTexture(nil, "BACKGROUND")
            bg:SetAllPoints(); bg:SetColorTexture(0.05, 0.05, 0.08, 0.95)
        end
        for i, r in ipairs(RANGES) do
            local o = CreateFrame("Button", nil, list)
            o:SetSize(120, 20)
            o:SetPoint("TOPLEFT", 5, -5 - (i - 1) * 20)
            o:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
            o.text = o:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            o.text:SetPoint("LEFT", 6, 0)
            o.text:SetText(r[1])
            o:SetScript("OnClick", function() list:Hide(); SetRange(i) end)
        end
        rb:SetScript("OnClick", function() list:SetShown(not list:IsShown()) end)
        win:HookScript("OnHide", function() list:Hide() end)
        local box = CreateFrame("Frame", nil, win, "BasicFrameTemplateWithInset")
        box:SetAllPoints(); box:SetFrameLevel(win:GetFrameLevel() + 20); box:Hide()
        local bs = CreateFrame("ScrollFrame", nil, box, "UIPanelScrollFrameTemplate")
        bs:SetPoint("TOPLEFT", 14, -50); bs:SetPoint("BOTTOMRIGHT", -34, 14)
        local eb = CreateFrame("EditBox", nil, bs)
        eb:SetMultiLine(true); eb:SetFontObject(ChatFontNormal or GameFontHighlight)
        eb:SetWidth(W - 60); eb:SetAutoFocus(false)
        eb:SetScript("OnEscapePressed", function() box:Hide() end)
        bs:SetScrollChild(eb)
        local hint = box:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        hint:SetPoint("TOPLEFT", 14, -30)
        hint:SetText("Press Ctrl+C to copy, then paste into a spreadsheet. Escape to go back.")
        export:SetScript("OnClick", function()
            box:Show(); eb:SetText(CSV()); eb:SetFocus(); eb:HighlightText()
        end)

        -- column headers (click to sort)
        win.heads = {}
        local x = 20
        for i, c in ipairs(COLS) do
            local h = CreateFrame("Button", nil, win)
            h:SetSize(c[2], 18)
            h:SetPoint("TOPLEFT", x, -64)
            h.text = h:CreateFontString(nil, "OVERLAY", "GameFontNormal")
            h.text:SetAllPoints(); h.text:SetJustifyH(c[4])
            h:SetScript("OnClick", function()
                if not Find.List() then
                    -- sources list: name A-Z first, numbers biggest first
                    if sumCol == i then sumDesc = not sumDesc else sumCol, sumDesc = i, i ~= 1 end
                    offset = 0
                    LedgerRefresh()
                    return
                end
                if sortCol == i then sortDesc = not sortDesc else sortCol, sortDesc = i, (i == 1 or i == 5) end
                offset = 0
                LedgerRefresh()
            end)
            win.heads[i] = h
            x = x + c[2]
        end
        local line = win:CreateTexture(nil, "ARTWORK")
        line:SetColorTexture(1, 1, 1, 0.15)
        line:SetPoint("TOPLEFT", 18, -83); line:SetSize(TABLE_W + 4, 1)

        -- rows
        win.rows = {}
        for i = 1, VISIBLE do
            local row = CreateFrame("Button", nil, win)
            row:SetSize(TABLE_W, ROW_H)
            row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
            row:SetScript("OnClick", function(self)
                if self.key then source = self.key; offset = 0; LedgerRefresh() end
            end)
            row:SetPoint("TOPLEFT", 20, -86 - (i - 1) * ROW_H)
            if i % 2 == 0 then
                local bg = row:CreateTexture(nil, "BACKGROUND")
                bg:SetAllPoints(); bg:SetColorTexture(1, 1, 1, 0.04)
            end
            row.cells = {}
            local cx = 0
            for j, c in ipairs(COLS) do
                local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
                fs:SetPoint("LEFT", cx + 2, 0); fs:SetWidth(c[2] - 6); fs:SetJustifyH(c[4])
                fs:SetWordWrap(false)
                row.cells[j] = fs
                cx = cx + c[2]
            end
            row.money = {}
            for j = 1, #COLS do
                row.money[j] = MoneyCell(row)
                row.money[j]:Hide()
            end
            win.rows[i] = row
        end
        -- place headers and cells for a set of columns
        function win.Layout(cols)
            local hx = 20
            for i, c in ipairs(cols) do
                local h = win.heads[i]
                h:ClearAllPoints(); h:SetPoint("TOPLEFT", hx, -64); h:SetSize(c[2], 18)
                h.text:SetJustifyH(c[4])
                hx = hx + c[2]
            end
            for _, row in ipairs(win.rows) do
                local cx = 0
                for j, c in ipairs(cols) do
                    local fs = row.cells[j]
                    fs:ClearAllPoints(); fs:SetPoint("LEFT", cx + 2, 0)
                    fs:SetWidth(c[2] - 6); fs:SetJustifyH(c[4])
                    local m = row.money[j]
                    m:ClearAllPoints(); m:SetPoint("LEFT", cx, 0); m:SetWidth(c[2] - 4)
                    m.g:SetWidth(math.max(20, c[2] - 4 - 2 * SLOT - 12))
                    cx = cx + c[2]
                end
            end
        end
        win.empty = win:CreateFontString(nil, "OVERLAY", "GameFontDisable")
        win.empty:SetPoint("TOP", 0, -110)
        -- back to the list of sources
        win.back = CreateFrame("Button", nil, win, "UIPanelButtonTemplate")
        win.back:SetSize(120, 22)
        win.back:SetPoint("LEFT", nxt, "RIGHT", 12, 0)
        win.back:SetText("< All sources")
        win.back:SetScript("OnClick", function()
            source = nil; offset = 0
            if Find.text ~= "" then win.search:SetText(""); win.search:ClearFocus() else LedgerRefresh() end
        end)
        win:EnableMouseWheel(true)
        win:SetScript("OnMouseWheel", function(_, d)
            offset = offset - d * (IsShiftKeyDown() and VISIBLE or 3)
            if offset < 0 then offset = 0 end
            LedgerRefresh()
        end)

        win.pos = win:CreateFontString(nil, "OVERLAY", "GameFontDisable")
        win.pos:SetPoint("BOTTOMRIGHT", -20, 30)
        win.foot = win:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        win.foot:SetPoint("BOTTOMLEFT", 20, 12)
        -- hover the totals: earned and spent by source
        local hover = CreateFrame("Frame", nil, win)
        hover:SetPoint("TOPLEFT", win.foot, "TOPLEFT", -2, 3)
        hover:SetPoint("BOTTOMRIGHT", win.foot, "BOTTOMRIGHT", 2, -3)
        hover:EnableMouse(true)
        hover:SetScript("OnEnter", function(self)
            local earned, spent, ein, eout = {}, {}, 0, 0
            for _, r in ipairs(Filtered()) do
                if r[5] > 0 then earned[r[3]] = (earned[r[3]] or 0) + r[5]; ein = ein + r[5]
                else spent[r[3]] = (spent[r[3]] or 0) - r[5]; eout = eout - r[5] end
            end
            local function Section(title, t, total, r, g, b)
                GameTooltip:AddDoubleLine(title, Coin(total), r, g, b, 1, 1, 1)
                local list = {}
                for src, v in pairs(t) do list[#list + 1] = { src, v } end
                table.sort(list, function(a, b2) return a[2] > b2[2] end)
                for _, e in ipairs(list) do
                    GameTooltip:AddDoubleLine("   " .. e[1], Coin(e[2]), 1, 1, 1, 1, 1, 1)
                end
                if #list == 0 then GameTooltip:AddLine("   nothing", 0.5, 0.5, 0.5) end
            end
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:AddDoubleLine(who and ColoredName(DB.chars[who]) or "All characters", RANGES[range][1],
                1, 1, 1, 0.7, 0.7, 0.7)
            Section("Earned", earned, ein, 0.4, 1, 0.4)
            GameTooltip:AddLine(" ")
            Section("Spent", spent, eout, 1, 0.45, 0.45)
            GameTooltip:Show()
        end)
        hover:SetScript("OnLeave", function() GameTooltip:Hide() end)
        -- search: every transaction whose details mention it (an item,
        -- player, place, quest...), over all time unless you pick a range
        local ok, sb = pcall(CreateFrame, "EditBox", nil, win, "SearchBoxTemplate")
        if not ok then sb = CreateFrame("EditBox", nil, win, "InputBoxTemplate") end
        sb:SetSize(220, 20); sb:SetPoint("BOTTOMRIGHT", -20, 26); sb:SetAutoFocus(false)
        if sb.Instructions then sb.Instructions:SetText("Search (item, player, place...)") end
        sb:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
        sb:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
        sb:HookScript("OnTextChanged", function(self)
            local text = strtrim(self:GetText() or ""):lower()
            if text == Find.text then return end
            if Find.text == "" and text ~= "" then
                Find.range = range; range = #RANGES          -- all time
            elseif text == "" and Find.range then
                range = Find.range; Find.range = nil
            end
            Find.text = text; offset = 0
            LedgerRefresh()
        end)
        win.search = sb
        local tip = win:CreateFontString(nil, "OVERLAY", "GameFontDisable")
        tip:SetPoint("BOTTOMLEFT", 20, 30)
        win.pos:ClearAllPoints(); win.pos:SetPoint("RIGHT", sb, "LEFT", -14, 0)
        win.tip = tip
        tip:SetText("")
        -- price history: a page of its own over the table
        local ph = CreateFrame("Button", nil, win, "UIPanelButtonTemplate")
        ph:SetSize(110, 22); ph:SetPoint("RIGHT", rb, "LEFT", -10, 0); ph:SetText("Price history")
        win.price = Hist.BuildPanel(win)
        ph:SetScript("OnClick", function() list:Hide(); win.price:Show() end)
        win:SetScript("OnShow", LedgerRefresh)
        win:Hide()          -- new frames start shown; the first click then opens it
    end

    -----------------------------------------------------------------------
    -- Price history: the lowest buyout per unit from each Full Scan, kept
    -- per item as one line of "day,price" pairs, written only when the price
    -- changes, for the last 90 days.
    -----------------------------------------------------------------------
    -- Times here are minutes (game time / 60). Each item keeps one line of
    -- "minute,price" pairs, written when its price changes; the times of
    -- every scan are kept too, so the graph gets a point at each scan, however
    -- many a day. 90 days are kept.
    function Hist.Min(t) return math.floor(t / 60) end

    -- Where a recipe comes from, in a few words (the unlearned window's rows)
    function Hist.SourceSummary(recipeID)
        local ns = Hist.ns or {}
        local raw = ns.recipeSources and ns.recipeSources[recipeID]
        if not raw then return "Trainer (probably)" end
        local names, places, quests = ns.sourceNames or {}, ns.npcPlaces or {}, ns.questInfo or {}
        local found = {}
        for part in raw:gmatch("[^;]+") do found[part:sub(1, 1)] = part:sub(2) end
        local function Npc(list)
            -- (drops come as "id:chance", highest chance first)
            local best
            for id in list:gmatch("(%d+):?[%d.]*") do
                id = tonumber(id)
                if places[id] then best = id; break end
                best = best or id
            end
            if not best then return "unknown" end
            local zone = (places[best] or ""):match("^([^|]*)")
            return (names[best] or ("npc " .. best)) .. (zone ~= "" and (", " .. zone) or "")
        end
        if found.x then return "No known source in WoW Forever" end
        if found.a then return "Learned with the profession" end
        if found.t then return "Trainer" end
        if found.v then return "Vendor: " .. Npc(found.v) end
        if found.q then
            local qname, zone = (quests[tonumber(found.q:match("%d+"))] or ""):match("^([^|]*)|?(.*)$")
            return "Quest: " .. (qname ~= "" and qname or "a quest reward") .. (zone ~= "" and (", " .. zone) or "")
        end
        if found.d then return "Drop: " .. Npc(found.d) end
        if found.z then return "Drop: anywhere in " .. found.z end
        if found.w then return "World drop" end
        if found.c then return "Found in a container" end
        return "Recipe item"
    end

    -- Where a recipe comes from, as tooltip lines (data: RecipeSources.lua,
    -- from LibProfessionDB)
    function Hist.AddSource(tt, recipeID)
        local ns = Hist.ns or {}
        local raw = ns.recipeSources and ns.recipeSources[recipeID]
        local src = C_TradeSkillUI and C_TradeSkillUI.GetRecipeSourceText and C_TradeSkillUI.GetRecipeSourceText(recipeID)
        if not raw then
            if type(src) == "string" and src ~= "" then
                tt:AddLine((src:gsub("|n", "\n")), 1, 1, 1, true)
            else
                -- no recipe item teaches it, so it's almost always a trainer
                tt:AddDoubleLine("Trainer", "profession trainers |cff808080(probably)|r", 1, 0.82, 0, 1, 1, 1)
            end
            return
        end
        local names, places, quests = ns.sourceNames or {}, ns.npcPlaces or {}, ns.questInfo or {}
        local gold, white = { 1, 0.82, 0 }, { 1, 1, 1 }
        local function Line(label, text)
            tt:AddDoubleLine(label, text, gold[1], gold[2], gold[3], white[1], white[2], white[3])
        end
        -- one line per npc (up to max): "Name  Zone (x, y)", the places known
        -- first, then "and N more"
        local function Npcs(label, list, max)
            local known, rest, chance = {}, {}, {}
            for id, pct in list:gmatch("(%d+):?([%d.]*)") do
                id = tonumber(id)
                if pct ~= "" then chance[id] = pct end
                table.insert(places[id] and known or rest, id)
            end
            for _, id in ipairs(rest) do known[#known + 1] = id end
            for i, id in ipairs(known) do
                if i > max then
                    Line(" ", "|cff808080and " .. (#known - max) .. " more|r")
                    break
                end
                local zone, xy = (places[id] or ""):match("^([^|]*)|?(.*)$")
                local where = zone ~= "" and ("  |cff9d9d9d" .. zone .. (xy ~= "" and (" (" .. xy:gsub(",", ", ") .. ")") or "") .. "|r") or ""
                local pct = chance[id] and ("  |cff808080" .. chance[id] .. "%|r") or ""
                Line(i == 1 and label or " ", (names[id] or ("npc " .. id)) .. pct .. where)
            end
        end
        for part in raw:gmatch("[^;]+") do
            local kind, rest = part:sub(1, 1), part:sub(2)
            if kind == "x" then
                tt:AddLine("No known source in WoW Forever", 0.6, 0.6, 0.6)
            elseif kind == "a" then
                tt:AddLine("Learned with the profession", 1, 1, 1)
            elseif kind == "t" then
                Line("Trainer", "profession trainers")
            elseif kind == "v" then
                Npcs("Vendor", rest, 3)
            elseif kind == "q" then
                local n = 0
                for qid in rest:gmatch("%d+") do
                    n = n + 1
                    if n <= 2 then
                        local qname, zone = (quests[tonumber(qid)] or ""):match("^([^|]*)|?(.*)$")
                        Line(n == 1 and "Quest" or " ", (qname ~= "" and qname or ("quest " .. qid))
                            .. (zone ~= "" and ("  |cff9d9d9d" .. zone .. "|r") or ""))
                    end
                end
                if n > 2 then Line(" ", "|cff808080and " .. (n - 2) .. " more|r") end
            elseif kind == "c" then
                local cid = tonumber(rest:match("%d+"))
                local cname = cid and C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(cid)
                Line("Found in", cname or "a container")
            elseif kind == "d" then
                Npcs("Drop", rest, 3)
            elseif kind == "w" then
                Line("Drop", rest ~= "" and ("world drop (" .. rest .. " creatures)") or "world drop")
            elseif kind == "z" then
                Line("Drop", "anywhere in " .. rest)
            elseif kind == "i" then
                local iid = tonumber(rest)
                local iname = C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(iid)
                local p = DB and DB.prices and DB.prices[priceKey]
                local v = p and p.items and p.items[iid]
                Line("Recipe item", (iname or ("item " .. iid)) .. (v and ("  |cff808080AH|r " .. Coin(v)) or ""))
            end
        end
    end
    function Hist.Record(p, items, t)
        local h = p.hist or {}
        p.hist = h
        local now = Hist.Min(t)
        local cutoff = now - 90 * 1440
        local st = (p.scanTimes and p.scanTimes ~= "" and (p.scanTimes .. " ") or "") .. now
        while true do
            local first, rest = st:match("^(%d+) (.+)$")
            if first and tonumber(first) < cutoff then st = rest else break end
        end
        p.scanTimes = st
        for id, each in pairs(items) do
            local line = h[id]
            if not line then
                h[id] = now .. "," .. each
            else
                if tonumber(line:match(",(%d+)$")) ~= each then line = line .. " " .. now .. "," .. each end
                -- drop what's older than 90 days, keeping the price in force at the cutoff
                if tonumber(line:match("^(%d+)")) < cutoff then
                    local rest = line:match("^%d+,%d+ (.+)$")
                    while rest and tonumber(rest:match("^(%d+)")) <= cutoff do
                        line = rest
                        rest = line:match("^%d+,%d+ (.+)$")
                    end
                end
                h[id] = line
            end
        end
    end
    -- once: history saved by day (before each scan was kept) becomes minutes,
    -- and the prices already scanned start the history
    function Hist.Seed(p)
        if not p.histV2 then
            -- (a saved day becomes noon, your time, that day)
            local noon = 720 - math.floor((time(date("*t")) - time(date("!*t"))) / 60 + 0.5)
            local days = {}
            for id, line in pairs(p.hist or {}) do
                p.hist[id] = line:gsub("(%d+),", function(d)
                    d = tonumber(d)
                    if d < 1000000 then days[d] = true; return (d * 1440 + noon) .. "," end
                end)
            end
            local list = {}
            for d in pairs(days) do list[#list + 1] = d * 1440 + noon end
            table.sort(list)
            if #list > 0 then p.scanTimes = table.concat(list, " ") end
            p.histV2 = true
        end
        if p.histSeeded or not p.items or not p.time then return end
        p.hist = p.hist or {}
        local m = Hist.Min(p.time)
        for id, v in pairs(p.items) do
            if not p.hist[id] then p.hist[id] = m .. "," .. v end
        end
        p.histSeeded = true
    end
    -- One item seen in an auction house search: its price now, and a point
    -- in its history (a search shows the cheapest listing first).
    function Hist.Seen(id, each)
        if not (id and each and each > 0) then return end
        local p = DB.prices[priceKey]
        if not p then return end
        p.items = p.items or {}
        p.items[id] = each
        p.seen = p.seen or {}
        p.seen[id] = time()
        p.hist = p.hist or {}
        local now = Hist.Min(time())
        local line = p.hist[id]
        if not line then
            p.hist[id] = now .. "," .. each
        else
            local lm, lv = line:match("(%d+),(%d+)$")
            if tonumber(lm) == now then
                p.hist[id] = line:gsub("%d+,%d+$", now .. "," .. each)
            else
                p.hist[id] = line .. " " .. now .. "," .. each    -- (a point even at the same price)
            end
        end
    end
    function Hist.Series(id)
        local p = DB.prices[priceKey]
        local line = p and p.hist and p.hist[id]
        local out = {}
        if line then
            for m, v in line:gmatch("(%d+),(%d+)") do out[#out + 1] = { tonumber(m), tonumber(v) } end
        end
        return out
    end
    -- the item's price at each scan between two times: { minute, price }
    function Hist.Points(id, from, to)
        local p = DB.prices[priceKey]
        local series = Hist.Series(id)
        local pts = {}
        if #series == 0 or not p then return pts end
        if Hist.scansKey ~= p.scanTimes then
            local list = {}
            for m in (p.scanTimes or ""):gmatch("%d+") do list[#list + 1] = tonumber(m) end
            Hist.scans, Hist.scansKey = list, p.scanTimes
        end
        -- every full scan, plus the times this item was seen in a search
        local scans, seen = {}, {}
        for _, m in ipairs(Hist.scans) do scans[#scans + 1] = m; seen[m] = true end
        for _, e in ipairs(series) do
            if not seen[e[1]] then scans[#scans + 1] = e[1]; seen[e[1]] = true end
        end
        table.sort(scans)
        local si = 0
        for _, s in ipairs(scans) do
            while series[si + 1] and series[si + 1][1] <= s do si = si + 1 end
            if si > 0 and s >= from and s <= to then pts[#pts + 1] = { s, series[si][2] } end
        end
        return pts
    end

    -- lines and shading drawn at exact positions, not rounded to whole
    -- pixels (rounding is what makes a curve look jagged)
    function Hist.Soft(o)
        if o.SetSnapToPixelGrid then o:SetSnapToPixelGrid(false) end
        if o.SetTexelSnappingBias then o:SetTexelSnappingBias(0) end
        return o
    end
    -- a gold line with soft edges (a plain colour has hard, stair-stepped
    -- edges on a slope); the texture fades out across the line's width
    function Hist.Pen(ln, width)
        Hist.Soft(ln)
        ln:SetTexture("Interface\\AddOns\\ForeverItemTrackerPlus\\media\\line")
        ln:SetVertexColor(1, 0.82, 0, 1)
        ln:SetThickness(width)
        return ln
    end
    -- each short piece overlaps its neighbours a little, so there's no notch
    -- on the outside of a bend where two pieces meet
    function Hist.Place(ln, parent, x1, y1, x2, y2)
        local dx, dy = x2 - x1, y2 - y1
        local len = math.sqrt(dx * dx + dy * dy)
        if len > 0 then
            local e = 1.2 / len
            x1, y1, x2, y2 = x1 - dx * e, y1 - dy * e, x2 + dx * e, y2 + dy * e
        end
        ln:SetStartPoint("BOTTOMLEFT", parent, x1, y1)
        ln:SetEndPoint("BOTTOMLEFT", parent, x2, y2)
    end
    -- A smooth line through the scan points (monotone, so it never swings past
    -- a real price), carried flat to the right edge, as points every couple
    -- of pixels: { x, y }.
    function Hist.Curve(pts, X, Y, W)
        local kx, ky = {}, {}
        for _, pt in ipairs(pts) do
            local x = X(pt[1])
            if #kx == 0 or x > kx[#kx] + 0.01 then kx[#kx + 1], ky[#ky + 1] = x, Y(pt[2])
            else ky[#ky] = Y(pt[2]) end                     -- (scans at the same spot: the later)
        end
        if #kx == 0 then return {} end
        if kx[#kx] < W - 0.01 then kx[#kx + 1], ky[#ky + 1] = W, ky[#ky] end
        local n, dx, m, t = #kx, {}, {}, {}
        for i = 1, n - 1 do
            dx[i] = kx[i + 1] - kx[i]
            m[i] = (ky[i + 1] - ky[i]) / dx[i]
        end
        t[1], t[n] = 0, 0
        for i = 2, n - 1 do
            if m[i - 1] * m[i] <= 0 then t[i] = 0 else
                local w1, w2 = 2 * dx[i] + dx[i - 1], dx[i] + 2 * dx[i - 1]
                t[i] = (w1 + w2) / (w1 / m[i - 1] + w2 / m[i])
            end
        end
        local out = { { kx[1], ky[1] } }
        for i = 1, n - 1 do
            local h = dx[i]
            local segs = math.max(1, math.ceil(h / 2))
            for k = 1, segs do
                local u = k / segs
                local u2, u3 = u * u, u * u * u
                out[#out + 1] = { kx[i] + u * h, (2 * u3 - 3 * u2 + 1) * ky[i] + (u3 - 2 * u2 + u) * h * t[i]
                    + (3 * u2 - 2 * u3) * ky[i + 1] + (u3 - u2) * h * t[i + 1] }
            end
        end
        return out
    end

    -- A small graph of the last 7 days under the AH price on item tooltips,
    -- once an item has prices from more than one scan. It sits over blank
    -- tooltip lines added for it.
    local function MiniDraw(g)
        -- our own numbers: the game can hand back a tooltip's size as a
        -- "secret" value that addons may not compare
        local W, Hh = g.w, g.h
        if not (W and Hh) or W < 10 or Hh < 5 then return end
        for _, o in ipairs(g.lines) do o:Hide() end
        for _, o in pairs(g.fills) do o:Hide() end     -- (pairs: the list starts at 2)
        local pad = math.max((g.hi - g.lo) * 0.15, g.hi * 0.05, 1)
        local ymin, ymax = math.max(0, g.lo - pad), g.hi + pad
        local function X(m) return (m - g.start) / g.span * W end
        local function Y(v) return (v - ymin) / (ymax - ymin) * Hh end
        local nl = 0
        local function Line(x1, y1, x2, y2)
            nl = nl + 1
            local ln = g.lines[nl]
            if not ln then
                ln = Hist.Pen(g:CreateLine(nil, "ARTWORK"), 3.5)
                g.lines[nl] = ln
            end
            Hist.Place(ln, g, x1, y1, x2, y2); ln:Show()
        end
        local pts = Hist.Curve(g.pts, X, Y, W)
        for i = 2, #pts do
            local a, b = pts[i - 1], pts[i]
            local f = g.fills[i]
            if not f then f = Hist.Soft(g:CreateTexture(nil, "BORDER")); f:SetColorTexture(1, 0.82, 0, 0.12); g.fills[i] = f end
            f:ClearAllPoints(); f:SetPoint("BOTTOMLEFT", a[1], 0)
            f:SetSize(math.max(0.5, b[1] - a[1]), math.max(1, (a[2] + b[2]) / 2)); f:Show()
            Line(a[1], a[2], b[1], b[2])
        end
        local last = pts[#pts]
        if last then g.dot:ClearAllPoints(); g.dot:SetPoint("CENTER", g, "BOTTOMLEFT", last[1] - 2, last[2]) end
        -- the day of the week under each day (skipping a sliver of a day at the start)
        g.dl = g.dl or {}
        for _, o in pairs(g.dl) do o:Hide() end
        local WD = { "Su", "M", "T", "W", "Th", "F", "S" }
        local d = date("*t", g.start * 60)
        local dayStart = time({ year = d.year, month = d.month, day = d.day, hour = 0 }) / 60
        local k, nowM = 0, g.start + g.span
        while dayStart < nowM and k < 10 do
            local nd = date("*t", (dayStart + 1440 + 120) * 60)
            local nextStart = time({ year = nd.year, month = nd.month, day = nd.day, hour = 0 }) / 60
            local a, b = math.max(dayStart, g.start), math.min(nextStart, nowM)
            if (b - a) / g.span * W >= 12 then
                k = k + 1
                local o = g.dl[k]
                if not o then
                    o = g:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
                    local font, _, flags = o:GetFont()
                    if font then o:SetFont(font, 8, flags) end
                    g.dl[k] = o
                end
                o:ClearAllPoints(); o:SetPoint("TOP", g, "BOTTOMLEFT", X((a + b) / 2), -1)
                o:SetText(WD[tonumber(date("%w", (a + 1) * 60)) + 1]); o:Show()
            end
            dayStart = nextStart
        end
    end
    function Hist.Mini(tt, id)
        local name = tt.GetName and tt:GetName()
        if not name or not tt.NumLines then return end
        local now = Hist.Min(time())
        local pts = Hist.Points(id, now - 7 * 1440, now)
        if #pts < 2 then return end
        -- from the first scan in the 7 days, so the line spans the whole graph
        local start = pts[1][1]
        local span = now - start
        if span <= 0 then return end
        local lo, hi = math.huge, 0
        for _, pt in ipairs(pts) do lo, hi = math.min(lo, pt[2]), math.max(hi, pt[2]) end
        local first = tt:NumLines() + 1
        for _ = 1, 3 do tt:AddLine(" ") end   -- the graph and its day letters sit over these
        local g = tt.fitpGraph
        if not g then
            g = CreateFrame("Frame", nil, tt)
            tt.fitpGraph = g
            g.lines, g.fills = {}, {}
            local base = g:CreateTexture(nil, "ARTWORK")
            base:SetColorTexture(1, 1, 1, 0.2); base:SetHeight(1)
            base:SetPoint("BOTTOMLEFT"); base:SetPoint("BOTTOMRIGHT")
            g.dot = g:CreateTexture(nil, "OVERLAY")
            g.dot:SetSize(4, 4); g.dot:SetColorTexture(1, 1, 1, 1)
            -- the tooltip only settles its size once shown: fit to it then
            g:SetScript("OnUpdate", function(self)
                local tw = tt:GetWidth()
                local w
                if issecretvalue and issecretvalue(tw) then
                    w = self.w or 230               -- size hidden from addons: keep the last one
                else
                    w = math.floor(tw - 20 + 0.5)
                end
                local h = 30                        -- leaves room under it for the day letters
                if w ~= self.w or h ~= self.h then
                    self.w, self.h = w, h
                    self:SetSize(w, h)
                    MiniDraw(self)
                end
            end)
            tt:HookScript("OnTooltipCleared", function(self) self.fitpGraph:Hide() end)
        end
        local top = _G[name .. "TextLeft" .. first]
        if not top then return end
        g:ClearAllPoints()
        g:SetPoint("TOPLEFT", top, "TOPLEFT", 0, -2)
        -- the tooltip rebuilds itself every so often: only redraw if something changed
        local same = g.id == id and g.lo == lo and g.hi == hi and g.npts == #pts and g.start == start and g:IsShown()
        g.pts, g.start, g.span, g.lo, g.hi, g.id, g.npts = pts, start, span, lo, hi, id, #pts
        if not same then g.w = nil end
        g:Show()
    end

    -- the page: an item slot, a search box and the graph
    function Hist.BuildPanel(parent)
        local P = CreateFrame("Frame", nil, parent)
        P:SetPoint("TOPLEFT", 3, -24); P:SetPoint("BOTTOMRIGHT", -3, 3)
        P:SetFrameLevel(parent:GetFrameLevel() + 10)
        P:EnableMouse(true)
        local bg = P:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints(); bg:SetColorTexture(0.04, 0.04, 0.06, 1)
        P:Hide()
        local days, id = 30, nil

        local back = CreateFrame("Button", nil, P, "UIPanelButtonTemplate")
        back:SetSize(120, 22); back:SetPoint("TOPLEFT", 11, -8); back:SetText("< Transactions")
        back:SetScript("OnClick", function() P:Hide() end)
        local Draw
        P:SetScript("OnShow", function() parent.title:SetText("Ledger: Price history"); Draw() end)
        P:SetScript("OnHide", function() if parent:IsShown() then LedgerRefresh() end end)

        -- 7 / 30 / 90 days
        local spans = {}
        for i, n in ipairs({ 90, 30, 7 }) do
            local b = CreateFrame("Button", nil, P, "UIPanelButtonTemplate")
            b:SetSize(70, 22)
            b:SetPoint("TOPRIGHT", -11 - (i - 1) * 74, -8)
            b:SetText(n .. " days")
            b:SetScript("OnClick", function() days = n; Draw() end)
            spans[n] = b
        end

        -- the slot
        local slot = CreateFrame("Button", nil, P)
        slot:SetSize(40, 40); slot:SetPoint("TOPLEFT", 17, -42)
        slot:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        local sbg = slot:CreateTexture(nil, "BACKGROUND")
        sbg:SetPoint("CENTER"); sbg:SetSize(64 * 40 / 37, 64 * 40 / 37)
        sbg:SetTexture("Interface\\Buttons\\UI-EmptySlot")
        local icon = slot:CreateTexture(nil, "ARTWORK")
        icon:SetAllPoints()
        slot:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
        local name = P:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
        name:SetPoint("TOPLEFT", slot, "TOPRIGHT", 10, -2)
        name:SetJustifyH("LEFT")
        local sub = P:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        sub:SetPoint("TOPLEFT", name, "BOTTOMLEFT", 0, -4)
        sub:SetJustifyH("LEFT")

        local function SetItem(newID)
            id = newID
            if id then
                local iname, _, quality = ItemInfo(id)
                iname = iname or (C_Item.GetItemNameByID and C_Item.GetItemNameByID(id)) or ("item " .. id)
                local c = quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality]
                name:SetText((c and c.hex or "|cffffffff") .. iname .. "|r")
                icon:SetTexture((C_Item.GetItemIconByID and C_Item.GetItemIconByID(id)) or GetItemIcon(id))
                icon:Show()
            else
                name:SetText("|cff808080No item|r")
                icon:Hide()
            end
            Draw()
        end
        Hist.SetItem = SetItem
        local function FromCursor()
            local kind, cid = GetCursorInfo()
            if kind == "item" and cid then ClearCursor(); SetItem(cid); return true end
        end
        slot:SetScript("OnReceiveDrag", FromCursor)
        slot:SetScript("OnClick", function(_, button)
            if FromCursor() then return end
            if button == "RightButton" then SetItem(nil) end
        end)
        slot:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            if id then GameTooltip:SetItemByID(id) else
                GameTooltip:AddLine("Item slot")
                GameTooltip:AddLine("Drag an item here, or Alt+click one in your bags, the auction house or a chat link.",
                    0.8, 0.8, 0.8, true)
            end
            GameTooltip:AddLine("Right-click to clear.", 0.5, 0.5, 0.5)
            GameTooltip:Show()
        end)
        slot:SetScript("OnLeave", function() GameTooltip:Hide() end)

        -- search: any item a scan has priced
        local ok, box = pcall(CreateFrame, "EditBox", nil, P, "SearchBoxTemplate")
        if not ok then box = CreateFrame("EditBox", nil, P, "InputBoxTemplate") end
        box:SetSize(230, 20); box:SetPoint("TOPRIGHT", -16, -50); box:SetAutoFocus(false)
        local results = CreateFrame("Frame", nil, P, "TooltipBackdropTemplate")
        results:SetPoint("TOPRIGHT", box, "BOTTOMRIGHT", 4, -2)
        results:SetSize(260, 10 * 20 + 10)
        results:SetFrameLevel(P:GetFrameLevel() + 20)
        results:Hide()
        local rows = {}
        for i = 1, 10 do
            local o = CreateFrame("Button", nil, results)
            o:SetSize(250, 20); o:SetPoint("TOPLEFT", 5, -5 - (i - 1) * 20)
            o:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
            o.text = o:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            o.text:SetPoint("LEFT", 4, 0); o.text:SetWidth(242); o.text:SetJustifyH("LEFT"); o.text:SetWordWrap(false)
            o:SetScript("OnClick", function(self)
                results:Hide(); box:SetText(""); box:ClearFocus(); SetItem(self.id)
            end)
            rows[i] = o
        end
        box:HookScript("OnTextChanged", function(self)
            local q = (self:GetText() or ""):lower()
            if #q < 2 then results:Hide(); return end
            local found = {}
            for n, nid in pairs(DB.itemNames) do
                local at = n:lower():find(q, 1, true)
                if at then found[#found + 1] = { n, nid, at == 1 } end
            end
            table.sort(found, function(a, b)
                if a[3] ~= b[3] then return a[3] end
                return a[1] < b[1]
            end)
            for i, o in ipairs(rows) do
                local f = found[i]
                if f then
                    local tex = (C_Item.GetItemIconByID and C_Item.GetItemIconByID(f[2])) or nil
                    o.text:SetText((tex and ("|T" .. tex .. ":16|t ") or "") .. f[1])
                    o.id = f[2]; o:Show()
                else
                    o:Hide()
                end
            end
            results:SetHeight(math.max(1, math.min(#found, 10)) * 20 + 10)
            results:SetShown(#found > 0)
        end)
        box:SetScript("OnEnterPressed", function(self)
            if rows[1]:IsShown() then rows[1]:Click() else self:ClearFocus() end
        end)
        box:HookScript("OnEscapePressed", function() results:Hide() end)

        -- the graph
        local plot = CreateFrame("Frame", nil, P)
        plot:SetPoint("TOPLEFT", 100, -110); plot:SetPoint("BOTTOMRIGHT", -24, 62)
        local frame = plot:CreateTexture(nil, "BACKGROUND")
        frame:SetAllPoints(); frame:SetColorTexture(1, 1, 1, 0.03)
        local empty = plot:CreateFontString(nil, "OVERLAY", "GameFontDisable")
        empty:SetPoint("CENTER")
        local stats = P:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        stats:SetPoint("BOTTOMLEFT", 20, 32)
        local hint = P:CreateFontString(nil, "OVERLAY", "GameFontDisable")
        hint:SetPoint("BOTTOMLEFT", 20, 12)
        hint:SetText("Drag an item into the slot or Alt+click one in your bags, the auction house or a chat link. Prices are recorded at every Full Scan.")

        local pool = { grid = {}, glab = {}, dlab = {}, lines = {}, fills = {} }
        local function Get(kind, make)
            pool.n[kind] = (pool.n[kind] or 0) + 1
            local list = pool[kind]
            local o = list[pool.n[kind]]
            if not o then o = make(); list[pool.n[kind]] = o end
            o:Show()
            return o
        end
        local GOLD = { 1, 0.82, 0 }
        local cursor = plot:CreateTexture(nil, "OVERLAY")
        cursor:SetColorTexture(1, 1, 1, 0.35); cursor:SetWidth(1); cursor:Hide()
        local dot = plot:CreateTexture(nil, "OVERLAY")
        dot:SetSize(6, 6); dot:SetColorTexture(1, 1, 1, 1)
        local view                                  -- what's drawn, for hovering

        function Draw()
            for n, b in pairs(spans) do
                if n == days then b:LockHighlight() else b:UnlockHighlight() end
            end
            for _, list in pairs({ pool.grid, pool.glab, pool.dlab, pool.lines, pool.fills }) do
                for _, o in ipairs(list) do o:Hide() end
            end
            pool.n = {}
            dot:Hide(); cursor:Hide(); view = nil
            stats:SetText("")
            sub:SetText("")
            if not id then
                empty:SetText("Put an item in the slot or search for one.")
                empty:Show()
                return
            end
            local series = Hist.Series(id)
            local p = DB.prices[priceKey]
            local now = p and p.items and p.items[id]
            sub:SetText(now and ("Last scan: " .. Coin(now) .. " each" .. (p.time and ("  |cff808080(" .. Ago(time() - p.time) .. ")|r") or ""))
                or "|cff808080Not on the auction house at the last scan|r")
            if #series == 0 then
                empty:SetText("No price history yet. It's recorded every time you do a Full Scan.")
                empty:Show()
                return
            end
            local nowM = Hist.Min(time())
            local from = nowM - days * 1440
            local pts = Hist.Points(id, from, nowM)
            if #pts == 0 then
                empty:SetText("No prices in the last " .. days .. " days.")
                empty:Show()
                return
            end
            empty:Hide()
            local lo, hi, sum = math.huge, 0, 0
            for _, pt in ipairs(pts) do
                lo, hi, sum = math.min(lo, pt[2]), math.max(hi, pt[2]), sum + pt[2]
            end
            local pad = math.max((hi - lo) * 0.15, hi * 0.1, 1)
            local ymin, ymax = math.max(0, lo - pad), hi + pad
            local W, Hh = plot:GetWidth(), plot:GetHeight()
            local function X(m) return (m - from) / (nowM - from) * W end
            local function Y(v) return (v - ymin) / (ymax - ymin) * Hh end
            -- price gridlines
            for i = 0, 4 do
                local v = ymin + (ymax - ymin) * i / 4
                local g = Get("grid", function() local t = plot:CreateTexture(nil, "BORDER"); t:SetHeight(1); return t end)
                g:SetColorTexture(1, 1, 1, i == 0 and 0.25 or 0.08)
                g:ClearAllPoints(); g:SetPoint("BOTTOMLEFT", 0, Y(v)); g:SetWidth(W)
                local l = Get("glab", function()
                    local f = plot:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); f:SetJustifyH("RIGHT"); return f
                end)
                l:ClearAllPoints(); l:SetPoint("RIGHT", plot, "BOTTOMLEFT", -6, Y(v)); l:SetText(Coin(math.floor(v + 0.5)))
            end
            -- dates
            for i = 0, 4 do
                local m = from + (nowM - from) * i / 4
                local l = Get("dlab", function() return plot:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall") end)
                l:ClearAllPoints(); l:SetPoint("TOP", plot, "BOTTOMLEFT", X(m), -4)
                l:SetText(date("%b %d", m * 60))
            end
            -- a smooth gold line through the price at each scan, shaded underneath
            local function Line(x1, y1, x2, y2)
                local ln = Get("lines", function() return Hist.Pen(plot:CreateLine(nil, "ARTWORK"), 4.5) end)
                Hist.Place(ln, plot, x1, y1, x2, y2)
            end
            local curve = Hist.Curve(pts, X, Y, W)
            for i = 2, #curve do
                local a, b = curve[i - 1], curve[i]
                local f = Get("fills", function() return Hist.Soft(plot:CreateTexture(nil, "BORDER")) end)
                f:SetColorTexture(GOLD[1], GOLD[2], GOLD[3], 0.12)
                f:ClearAllPoints(); f:SetPoint("BOTTOMLEFT", a[1], 0)
                f:SetSize(math.max(0.5, b[1] - a[1]), math.max(1, (a[2] + b[2]) / 2))
                Line(a[1], a[2], b[1], b[2])
            end
            local lp = curve[#curve]
            dot:ClearAllPoints(); dot:SetPoint("CENTER", plot, "BOTTOMLEFT", lp[1] - 3, lp[2]); dot:Show()
            local first, last = pts[1][2], pts[#pts][2]
            local change = first > 0 and (last - first) / first * 100 or 0
            stats:SetText(string.format("Low %s     High %s     Average %s     Change %s%.0f%%|r     |cff808080%d scans|r",
                Coin(lo), Coin(hi), Coin(math.floor(sum / #pts + 0.5)),
                change > 0 and "|cff33ff33+" or change < 0 and "|cffff4444" or "|cffffffff", change, #pts))
            view = { pts = pts, X = X, Y = Y, W = W }
        end

        -- hover: the scan nearest the pointer
        plot:EnableMouse(true)
        plot:SetScript("OnUpdate", function(self)
            if not (view and self:IsMouseOver()) then
                if cursor:IsShown() then cursor:Hide(); GameTooltip:Hide() end
                return
            end
            local mx = GetCursorPosition() / self:GetEffectiveScale() - self:GetLeft()
            local hit, best
            for _, pt in ipairs(view.pts) do
                local dist = math.abs(view.X(pt[1]) - mx)
                if not best or dist < best then hit, best = pt, dist end
            end
            if not hit then cursor:Hide(); GameTooltip:Hide(); return end
            local x = view.X(hit[1])
            cursor:ClearAllPoints(); cursor:SetPoint("TOPLEFT", x, 0); cursor:SetPoint("BOTTOMLEFT", x, 0); cursor:Show()
            GameTooltip:SetOwner(self, "ANCHOR_CURSOR")
            GameTooltip:AddLine(date("%a, %b %d  %I:%M %p", hit[1] * 60))
            GameTooltip:AddLine(Coin(hit[2]) .. " each", 1, 1, 1)
            GameTooltip:Show()
        end)
        plot:SetScript("OnSizeChanged", function() if P:IsShown() then Draw() end end)

        SetItem(nil)
        return P
    end
    -- Alt+click an item anywhere while the price history is open: put it in the slot
    if HandleModifiedItemClick then
        hooksecurefunc("HandleModifiedItemClick", function(link)
            if win and win.price and win.price:IsShown() and IsAltKeyDown() and Hist.SetItem then
                local lid = LinkID(link)
                if lid then Hist.SetItem(lid) end
            end
        end)
    end

    OpenLedger = function()
        if not win then Build() end
        -- opens on this character, today
        if win:IsShown() then win:Hide() else
            who = me; range = 1; source = nil; offset = 0
            if win.price then win.price:Hide() end
            win:Show()
        end
    end

    -----------------------------------------------------------------------
    -- Minimap button (drag it around the minimap's edge)
    -----------------------------------------------------------------------
    local function MinimapButton()
        if not Minimap or _G.ForeverItemTrackerMinimapButton then return end
        local b = CreateFrame("Button", "ForeverItemTrackerMinimapButton", Minimap)
        b:SetSize(31, 31)
        b:SetFrameStrata("MEDIUM")
        b:SetFrameLevel(8)
        b:RegisterForClicks("LeftButtonUp")
        b:RegisterForDrag("LeftButton")
        local icon = b:CreateTexture(nil, "BACKGROUND")
        icon:SetSize(20, 20)
        icon:SetPoint("CENTER", 0, 1)
        icon:SetTexture("Interface\\Icons\\INV_Misc_Coin_02")
        icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
        local border = b:CreateTexture(nil, "OVERLAY")
        border:SetSize(53, 53)
        border:SetPoint("TOPLEFT")
        border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
        b:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
        local function Place()
            local a = math.rad(DB.minimapAngle or 200)
            local r = (Minimap:GetWidth() / 2) + 5
            b:ClearAllPoints()
            b:SetPoint("CENTER", Minimap, "CENTER", math.cos(a) * r, math.sin(a) * r)
        end
        Place()
        b:SetScript("OnDragStart", function(self)
            self:SetScript("OnUpdate", function()
                local mx, my = Minimap:GetCenter()
                local s = Minimap:GetEffectiveScale()
                local cx, cy = GetCursorPosition()
                DB.minimapAngle = math.deg(math.atan2(cy / s - my, cx / s - mx))
                Place()
            end)
        end)
        b:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)
        b:SetScript("OnClick", function() OpenLedger() end)
        b:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_LEFT")
            GameTooltip:AddLine("Ledger")
            GameTooltip:AddLine("Click to open. Drag to move this button.", 0.6, 0.6, 0.6, true)
            GameTooltip:Show()
        end)
        b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    end
    ev:HookScript("OnEvent", function(_, e)
        if e == "PLAYER_ENTERING_WORLD" and DB then
            MinimapButton()
            for _, c in pairs(DB.chars) do c.ledger = nil end   -- the old daily totals
            -- fold rows recorded one by one before Loot / Other were added up
            -- earlier versions filed sales made right after a repair as Repair
            if DB.ledger and not DB.ledgerRepairFix then
                for _, r in ipairs(DB.ledger) do
                    if r[3] == "Repair" and r[5] > 0 then           -- repairs happen at vendors
                        r[3], r[4] = "Vendor", "sold item"
                    end
                end
                DB.ledgerRepairFix = true
            end
            if DB.ledger and not DB.ledgerRolled2 then
                local old = DB.ledger
                DB.ledger = {}
                for _, r in ipairs(old) do
                    if r[3] == "Other" then r[3] = "Loot" end     -- that was group loot
                    if ROLLUP[r[3]] then
                        if not AddToRollup(r[3], r[2], r[1], r[5], r[7] or 1) then
                            local n = r[7] or 1
                            table.insert(DB.ledger, { r[1], r[2], r[3], RollupText(r[3], n), r[5], r[6], n })
                        end
                    else
                        table.insert(DB.ledger, r)
                    end
                end
                DB.ledgerRolled, DB.ledgerRolled2 = nil, true
            end
        end
    end)
end

SLASH_FITP1 = "/fitp"
SLASH_FITP2 = "/itemtracker"
SlashCmdList.FITP = function(msg)
    local cmd, arg = (msg or ""):match("^(%S*)%s*(.-)$")
    cmd = cmd:lower()
    if cmd == "ledger" then
        OpenLedger()
    elseif cmd == "scanlog" then
        Msg("scan log (%d lines):", #scanLog)
        for _, line in ipairs(scanLog) do Msg("  %s", line) end
        local p = DB.prices[priceKey]
        Msg("  last good scan: %s", p and p.time and (Ago(time() - p.time)) or "never")
        if C_AuctionHouse and C_AuctionHouse.IsThrottledMessageSystemReady then
            Msg("  auction house ready for searches right now: %s",
                tostring(C_AuctionHouse.IsThrottledMessageSystemReady()))
        end
    elseif cmd == "scan" then
        if ahOpen then TryScan(true) else Msg("open the auction house first.") end
    elseif cmd == "auto" then
        Msg("automatic scans have been removed: click Full Scan on the auction house.")
    elseif cmd == "gold" then
        local total = 0
        for _, k in ipairs(SortedChars()) do
            local c = DB.chars[k]
            Msg("%s  %s", ColoredName(c), Coin(c.gold or 0))
            total = total + (c.gold or 0)
        end
        Msg("Total  %s", Coin(total))
    elseif cmd == "deposit" then
        MoveItems(BAGS, BANK, "deposit")
    elseif cmd == "withdraw" then
        MoveItems(BANK, BAGS, "withdraw")
    elseif cmd == "bags" then
        local function show(label, list)
            local parts = {}
            for _, id in ipairs(list) do
                local ok, n = pcall(NumSlots, id)
                parts[#parts + 1] = id .. "(" .. ((ok and n) or 0) .. ")"
            end
            Msg("%s: %s", label, table.concat(parts, " "))
        end
        show("bags", BAGS)
        show("bank", BANK)
        local extra = {}
        local known = {}
        for _, id in ipairs(BAGS) do known[id] = true end
        for _, id in ipairs(BANK) do known[id] = true end
        for id = -5, 20 do
            local ok, n = pcall(NumSlots, id)
            if not known[id] and ok and (n or 0) > 0 then extra[#extra + 1] = id .. "(" .. n .. ")" end
        end
        Msg("not scanned but has slots: %s", #extra > 0 and table.concat(extra, " ") or "none")
    elseif cmd == "forget" and arg ~= "" then
        local want = (arg:find("-") and arg or (arg .. "-" .. realm)):lower()
        for k in pairs(DB.chars) do
            if k:lower() == want then
                if k == me then Msg("you can't forget the character you're logged in on.") return end
                DB.chars[k] = nil
                Msg("forgot %s.", k)
                return
            end
        end
        Msg("no character named %s.", arg)
    else
        Msg("/fitp ledger  |  /fitp scan  |  /fitp gold  |  /fitp deposit  |  /fitp withdraw  |  /fitp bags  |  /fitp forget Name[-Realm]")
    end
end

-- The vendor's Sell All Junk button: skip the "are you sure?" and sell straight away.
-- Whatever the popup is called, once the button has been clicked: sell, and
-- close any junk confirmation that came up.
if C_MerchantFrame and C_MerchantFrame.SellAllJunkItems then
    local f = CreateFrame("Frame")
    f:RegisterEvent("MERCHANT_SHOW")
    f:SetScript("OnEvent", function(self)
        local b = MerchantSellAllJunkButton
        if not b or b.fitpJunk then return end
        b.fitpJunk = true
        self:UnregisterAllEvents()
        b:HookScript("OnClick", function()
            for i = 1, 4 do
                local pop = _G["StaticPopup" .. i]
                local which = pop and pop:IsShown() and pop.which
                local text = pop and pop:IsShown() and pop.Text and pop.Text.GetText and pop.Text:GetText()
                if (type(which) == "string" and which:find("JUNK"))
                    or (type(text) == "string" and text:find("junk items")) then
                    pop:Hide()
                end
            end
            C_MerchantFrame.SellAllJunkItems()
        end)
    end)
end
