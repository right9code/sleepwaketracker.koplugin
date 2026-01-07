local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local datetime = require("datetime")
local logger = require("logger")
local lfs = require("libs/libkoreader-lfs")
local _ = require("gettext")
local T = require("ffi/util").template
local Screen = Device.screen
local PowerD = Device:getPowerDevice()

local SleepWakeTracker = WidgetContainer:extend{
    name = "sleepwaketracker",
    is_doc_only = false,
    data_dir = DataStorage:getDataDir() .. "/sleepwaketracker",
}

function SleepWakeTracker:init()
    logger.dbg("SleepWakeTracker: init")
    
    local success, err = pcall(function()
        self:ensureDataDir()
    end)
    
    if not success then
        logger.err("SleepWakeTracker: Failed to initialize data directory:", err)
    end
    
    self:onDispatcherRegisterActions()
    
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

function SleepWakeTracker:ensureDataDir()
    local ok, err = lfs.mkdir(self.data_dir)
    if not ok and err ~= "File exists" then
        logger.warn("SleepWakeTracker: Failed to create data directory:", err)
        local attr = lfs.attributes(self.data_dir)
        if not attr then
            error("Cannot create or access data directory: " .. self.data_dir)
        end
    end
end

function SleepWakeTracker:onDispatcherRegisterActions()
    Dispatcher:registerAction("sleepwake_show_today", {
        category = "none",
        event = "ShowSleepWakeToday",
        title = _("Sleep/Wake: Show Today"),
        general = true,
    })
    Dispatcher:registerAction("sleepwake_show_history", {
        category = "none",
        event = "ShowSleepWakeHistory",
        title = _("Sleep/Wake: Show History"),
        general = true,
    })
end

function SleepWakeTracker:getDataFilePath(date_str)
    return self.data_dir .. "/" .. date_str .. ".txt"
end

function SleepWakeTracker:getCurrentDateString()
    return os.date("%Y-%m-%d")
end

function SleepWakeTracker:getCurrentTimeString()
    return os.date("%H:%M:%S")
end

function SleepWakeTracker:getBatteryLevel()
    if PowerD then
        return PowerD:getCapacity()
    end
    return 0
end

function SleepWakeTracker:logEvent(event_type)
    local date_str = self:getCurrentDateString()
    local time_str = self:getCurrentTimeString()
    local battery = self:getBatteryLevel()
    local filepath = self:getDataFilePath(date_str)
    
    local file, err = io.open(filepath, "a")
    if not file then
        logger.err("SleepWakeTracker: Failed to open file for writing:", err)
        return false
    end
    -- Format: EVENT|TIME|BATTERY
    file:write(event_type .. "|" .. time_str .. "|" .. battery .. "\n")
    file:close()
    
    logger.dbg("SleepWakeTracker: Logged", event_type, "at", time_str, "bat:", battery)
    return true
end

function SleepWakeTracker:readEventsForDate(date_str)
    local filepath = self:getDataFilePath(date_str)
    local events = {}
    
    local file = io.open(filepath, "r")
    if not file then
        return events
    end
    
    for line in file:lines() do
        local parts = {}
        for part in line:gmatch("[^|]+") do table.insert(parts, part) end
        
        if #parts >= 2 then
            table.insert(events, {
                type = parts[1],
                time = parts[2],
                battery = tonumber(parts[3]),
            })
        end
    end
    
    file:close()
    return events
end

function SleepWakeTracker:getAvailableDates()
    local dates = {}
    for entry in lfs.dir(self.data_dir) do
        if entry:match("^%d%d%d%d%-%d%d%-%d%d%.txt$") then
            local date_str = entry:sub(1, -5)
            table.insert(dates, date_str)
        end
    end
    table.sort(dates, function(a, b) return a > b end)
    return dates
end

function SleepWakeTracker:formatEventsForDisplay(events, date_str)
    local function timeStrToSeconds(t_str)
        local h, m, s = t_str:match("(%d+):(%d+):(%d+)")
        if not h then return 0 end
        return tonumber(h) * 3600 + tonumber(m) * 60 + tonumber(s)
    end

    local function secondsToDuration(seconds)
        if seconds < 0 then seconds = seconds + 24 * 3600 end
        local h = math.floor(seconds / 3600)
        local m = math.floor((seconds % 3600) / 60)
        local s = seconds % 60
        local parts = {}
        if h > 0 then table.insert(parts, h .. "h") end
        if m > 0 then table.insert(parts, m .. "m") end
        table.insert(parts, s .. "s")
        return table.concat(parts, " ")
    end

    local function formatTimeDisplay(t_str)
        local h, m, s = t_str:match("(%d+):(%d+):(%d+)")
        if not h then return t_str end
        h = tonumber(h)
        local suffix = "AM"
        if h >= 12 then suffix = "PM"; if h > 12 then h = h - 12 end
        elseif h == 0 then h = 12 end
        return string.format("%d:%02d:%02d %s", h, m, s, suffix)
    end

    if #events == 0 then
        return {{text = _("No events recorded for this date")}}
    end
    
    local cycles = {}
    local current_cycle = nil
    local total_wake_seconds = 0
    local total_bat_drain = 0
    
    for _, event in ipairs(events) do
        if event.type == "WAKE" then
            current_cycle = {
                wake_time = event.time,
                wake_bat = event.battery,
                sleep_time = nil,
                sleep_bat = nil,
                duration = nil
            }
        elseif event.type == "SLEEP" then
            if current_cycle then
                -- Close the cycle
                current_cycle.sleep_time = event.time
                current_cycle.sleep_bat = event.battery
                
                local w_sec = timeStrToSeconds(current_cycle.wake_time)
                local s_sec = timeStrToSeconds(current_cycle.sleep_time)
                local diff = s_sec - w_sec
                if diff < 0 then diff = diff + 86400 end
                
                current_cycle.duration = diff
                total_wake_seconds = total_wake_seconds + diff
                
                if current_cycle.wake_bat and current_cycle.sleep_bat then
                    local drain = current_cycle.wake_bat - current_cycle.sleep_bat
                    if drain > 0 then
                        current_cycle.drain = drain
                        total_bat_drain = total_bat_drain + drain
                    end
                end
                
                table.insert(cycles, current_cycle)
                current_cycle = nil
            else
                table.insert(cycles, {
                    type = "partial_sleep",
                    sleep_time = event.time,
                    sleep_bat = event.battery
                })
            end
        end
    end
    
    if current_cycle then
        local is_today = (date_str == self:getCurrentDateString())
        if is_today then
            local now_str = self:getCurrentTimeString()
            local w_sec = timeStrToSeconds(current_cycle.wake_time)
            local n_sec = timeStrToSeconds(now_str)
            local diff = n_sec - w_sec
            if diff < 0 then diff = diff + 86400 end
            current_cycle.duration = diff
            total_wake_seconds = total_wake_seconds + diff
            
            local current_bat = self:getBatteryLevel()
            if current_cycle.wake_bat then
               local drain = current_cycle.wake_bat - current_bat
               if drain > 0 then
                   current_cycle.drain = drain
                   total_bat_drain = total_bat_drain + drain
               end
            end
        end
        table.insert(cycles, current_cycle)
    end

    local items = {}
    
    table.insert(items, {
        text = T(_("Events for %1"), date_str),
        is_header = true,
    })

    local stats_text = T(_("Total Active: %1"), secondsToDuration(total_wake_seconds))
    if total_bat_drain > 0 then
        stats_text = stats_text .. T(_(" | Bat Used: %1%"), total_bat_drain)
    end
    
    table.insert(items, {
        text = stats_text,
        font_weight = "bold",
    })
    
    table.insert(items, {
        text = "─────────────────────────",
    })
    
    for i = #cycles, 1, -1 do
        local c = cycles[i]
        
        if c.type == "partial_sleep" then
             local text = T("? - ☾ %1", formatTimeDisplay(c.sleep_time))
             if c.sleep_bat then text = text .. T(" [%1%]", c.sleep_bat) end
             table.insert(items, { text = text })
        elseif c.sleep_time then
            local start_t = formatTimeDisplay(c.wake_time)
            local end_t = formatTimeDisplay(c.sleep_time)
            local dur = secondsToDuration(c.duration)
            local line = T("☀ %1 - ☾ %2 (%3)", start_t, end_t, dur)
            if c.drain then
                line = line .. T(" [-%1%]", c.drain)
            elseif c.sleep_bat then
               line = line .. T(" [%1%]", c.sleep_bat)
            end
            table.insert(items, { text = line })
        else
            local start_t = formatTimeDisplay(c.wake_time)
            local dur = c.duration and secondsToDuration(c.duration) or "..."
            local line = T("☀ %1 - ... (%2)", start_t, dur)
             if c.drain then
                line = line .. T(" [-%1%]", c.drain)
            end
            table.insert(items, { text = line, font_weight = "bold" })
        end
    end
    
    return items
end

function SleepWakeTracker:showEventsForDate(date_str)
    local events = self:readEventsForDate(date_str)
    local items = self:formatEventsForDisplay(events, date_str)
    
    local menu = Menu:new{
        title = _("Sleep/Wake Events"),
        item_table = items,
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
    }
    UIManager:show(menu)
end

function SleepWakeTracker:onShowSleepWakeToday()
    local today = self:getCurrentDateString()
    self:showEventsForDate(today)
    return true
end

function SleepWakeTracker:showYearSelector()
    local dates = self:getAvailableDates()
    local current_year = os.date("%Y")
    local years = {}
    local seen_years = {}
    for _, date in ipairs(dates) do
        local y = date:match("^(%d+)")
        if y and not seen_years[y] then
            seen_years[y] = true
            table.insert(years, y)
        end
    end
    table.sort(years, function(a, b) return a > b end)
    
    local items = {}
    table.insert(items, {
        text = T(_("Current Year (%1)"), current_year),
        font_weight = "bold",
        callback = function() self:showMonthSelector(current_year) end,
    })
    table.insert(items, { text = "─────────────────────────", keep_menu_open = true, separator = true })
    
    if #years == 0 then
         table.insert(items, { text = _("No data found"), enabled = false })
    else
        for _, year in ipairs(years) do
            table.insert(items, {
                text = year,
                callback = function() self:showMonthSelector(year) end,
            })
        end
    end
    UIManager:show(Menu:new{ title = _("Select Year"), item_table = items, is_borderless = true })
end

function SleepWakeTracker:showMonthSelector(year)
    local dates = self:getAvailableDates()
    local months = {}
    local seen_months = {}
    for _, date in ipairs(dates) do
        local y, m = date:match("^(%d+)-(%d+)")
        if y == year and not seen_months[m] then
            seen_months[m] = true
            table.insert(months, m)
        end
    end
    table.sort(months, function(a, b) return a > b end)
    
    local items = {}
    local month_names = {
        ["01"] = "January", ["02"] = "February", ["03"] = "March", ["04"] = "April",
        ["05"] = "May", ["06"] = "June", ["07"] = "July", ["08"] = "August",
        ["09"] = "September", ["10"] = "October", ["11"] = "November", ["12"] = "December"
    }
    for _, month in ipairs(months) do
        table.insert(items, {
            text = T("%1 (%2)", month_names[month] or month, month),
            callback = function() self:showDaySelector(year, month) end,
        })
    end
    UIManager:show(Menu:new{ title = T(_("Select Month (%1)"), year), item_table = items, is_borderless = true })
end

function SleepWakeTracker:showDaySelector(year, month)
    local dates = self:getAvailableDates()
    local days = {}
    for _, date in ipairs(dates) do
        local y, m = date:match("^(%d+)-(%d+)")
        if y == year and m == month then
            table.insert(days, date)
        end
    end
    local items = {}
    for _, date_str in ipairs(days) do
        local events = self:readEventsForDate(date_str)
        local wake_count = 0
        local sleep_count = 0
        for _, e in ipairs(events) do
            if e.type == "WAKE" then wake_count = wake_count + 1 
            elseif e.type == "SLEEP" then sleep_count = sleep_count + 1 end
        end
        table.insert(items, {
            text = T("%1 (☀%2 ☾%3)", date_str, wake_count, sleep_count),
            callback = function() self:showEventsForDate(date_str) end,
        })
    end
    UIManager:show(Menu:new{ title = T(_("Select Date (%1-%2)"), year, month), item_table = items, is_borderless = true })
end

function SleepWakeTracker:confirmClearToday()
    local today = self:getCurrentDateString()
    local filepath = self:getDataFilePath(today)
    UIManager:show(ConfirmBox:new{
        text = T(_("Are you sure you want to delete the log for today (%1)?"), today),
        ok_text = _("Delete"),
        cancel_text = _("Cancel"),
        ok_callback = function()
            os.remove(filepath)
            UIManager:show(InfoMessage:new{text = _("Deleted today's log."), timeout = 2})
        end
    })
end

function SleepWakeTracker:confirmClearAll()
    UIManager:show(ConfirmBox:new{
        text = _("WARNING: Are you sure you want to delete ALL history? This cannot be undone."),
        ok_text = _("Delete ALL"),
        cancel_text = _("Cancel"),
        ok_callback = function()
            local dates = self:getAvailableDates()
            local count = 0
            for _, date_str in ipairs(dates) do
                local filepath = self:getDataFilePath(date_str)
                if os.remove(filepath) then count = count + 1 end
            end
            UIManager:show(InfoMessage:new{text = T(_("Deleted %1 log files."), count), timeout = 2})
        end
    })
end

function SleepWakeTracker:getDeviceRoot()
    -- Check common device storage roots
    local candidates = {
        "/mnt/onboard", -- Kobo
        "/mnt/us",      -- Kindle
        "/mnt/ext1",    -- PocketBook
        "/sdcard",      -- Android
    }
    for _, path in ipairs(candidates) do
        local mode = lfs.attributes(path, "mode")
        if mode == "directory" then
            return path
        end
    end
    -- Fallback to relative path or data dir
    return DataStorage:getDataDir()
end

function SleepWakeTracker:getExportPath()
    local filename = ".sleepwaketracker_export.csv"
    local root = self:getDeviceRoot()
    return root .. "/" .. filename
end

function SleepWakeTracker:exportToCSV()
    local csv_path = self:getExportPath()
    local dates = self:getAvailableDates()
    table.sort(dates)
    
    local file, err = io.open(csv_path, "w")
    if not file then
        UIManager:show(InfoMessage:new{text = T(_("Export failed: %1"), err), timeout = 3})
        return
    end
    
    file:write("Date,Time,Event,Battery\n")
    local count = 0
    for _, date_str in ipairs(dates) do
        local events = self:readEventsForDate(date_str)
        for _, event in ipairs(events) do
            local bat = event.battery or ""
            file:write(string.format("%s,%s,%s,%s\n", date_str, event.time, event.type, bat))
            count = count + 1
        end
    end
    file:close()
    
    UIManager:show(InfoMessage:new{
        text = T(_("Exported %1 events to (hidden file):\n%2"), count, csv_path),
        timeout = 5,
    })
end

function SleepWakeTracker:importFromDefaultCSV()
    local csv_path = self:getExportPath()
    
    if not lfs.attributes(csv_path) then
        UIManager:show(InfoMessage:new{
            text = T(_("File not found:\n%1\n\nPlease place '.sleepwaketracker_export.csv' in the root folder."), csv_path),
            timeout = 5,
        })
        return
    end

    local file, err = io.open(csv_path, "r")
    if not file then
        UIManager:show(InfoMessage:new{text = T(_("Import failed: %1"), err), timeout = 3})
        return
    end
    
    local count = 0
    -- Read header?
    local first_line = file:read("*l")
    if first_line and not first_line:match("Date,Time,Event") then
        file:seek("set")
    end
    
    for line in file:lines() do
        local date_str, time, event_type, bat = line:match("([^,]+),([^,]+),([^,]+),?([^,]*)")
        if date_str and time and event_type then
            if date_str:match("^%d%d%d%d%-%d%d%-%d%d$") then
                local log_path = self:getDataFilePath(date_str)
                local log_file = io.open(log_path, "a")
                if log_file then
                    local line_out = event_type .. "|" .. time
                    if bat and bat ~= "" then
                        line_out = line_out .. "|" .. bat
                    end
                    log_file:write(line_out .. "\n")
                    log_file:close()
                    count = count + 1
                end
            end
        end
    end
    file:close()
    
    UIManager:show(InfoMessage:new{
        text = T(_("Imported %1 events from:\n%2"), count, csv_path),
        timeout = 3,
    })
end

function SleepWakeTracker:addToMainMenu(menu_items)
    menu_items.sleepwaketracker = {
        text = _("Sleep/Wake Tracker"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Show Today's Events"),
                callback = function() self:onShowSleepWakeToday() end,
            },
            {
                text = _("Browse History"),
                callback = function() self:showYearSelector() end,
            },
            {
                text = _("Manage Data"),
                sub_item_table = {
                    {
                        text = _("Export to CSV"),
                        callback = function() self:exportToCSV() end,
                    },
                    {
                        text = _("Import from CSV"),
                        callback = function() self:importFromDefaultCSV() end,
                    },
                    {
                        text = _("Clear Today's Log"),
                        callback = function() self:confirmClearToday() end,
                    },
                    {
                        text = _("Clear All History"),
                        callback = function() self:confirmClearAll() end,
                    },
                }
            },
            {
                text = _("About"),
                callback = function()
                    UIManager:show(InfoMessage:new{
                        text = _([[Sleep/Wake Tracker
                        
Tracks wake periods and battery consumption.

Features:
- Total daily active time
- Battery drain tracking
- Export/Import CSV (Root folder)
- History browsing]]),
                        timeout = 5,
                    })
                end,
            },
        },
    }
end

function SleepWakeTracker:onSuspend()
    logger.dbg("SleepWakeTracker: onSuspend")
    self:logEvent("SLEEP")
end

function SleepWakeTracker:onResume()
    logger.dbg("SleepWakeTracker: onResume")
    self:logEvent("WAKE")
end

return SleepWakeTracker
