-- display_roles.lua
-- 按屏幕角色（笔记本 / 竖屏 / 横屏）整理窗口。
-- 接上「笔记本 + 竖屏 + 横屏」且屏幕组合稳定 3 秒后自动整理一次；⌃⌥⌘L 随时手动重跑。
-- 已在目标屏上的窗口一律跳过；全屏窗口保持全屏（退出全屏 → 换屏 → 再进全屏）。

local M = {}

-- 应用 → 角色。mode：fill = 换屏后铺满；keep = 只换屏，保持相对位置和大小。
M.rules = {
  ["com.larksuite.larkApp"]         = { role = "laptop",    mode = "fill" }, -- 飞书
  ["com.apple.finder"]              = { role = "laptop",    mode = "keep" },
  ["com.pilotmoon.scroll-reverser"] = { role = "laptop",    mode = "keep" },
  ["com.google.Chrome"]             = { role = "portrait",  mode = "fill" },
  ["com.mitchellh.ghostty"]         = { role = "landscape", mode = "fill" },
  ["com.openai.codex"]              = { role = "landscape", mode = "fill" }, -- ChatGPT
  ["com.google.antigravity"]        = { role = "landscape", mode = "fill" },
}

-- 横屏空间从左到右的顺序。"desktop" 是普通桌面，其余是全屏窗口所属应用。
-- 列出的应用至少保证一个窗口全屏（一个都没全屏时挑最大的窗口），其余窗口放普通桌面。
-- 新全屏空间总排在最后，顺序不对时到 Mission Control 里拖缩略图调整。
-- 前提：系统设置里关掉「根据最近使用自动重新排列空间」（defaults: com.apple.dock mru-spaces = false）。
M.landscapeOrder = { "com.mitchellh.ghostty", "com.google.antigravity", "desktop", "com.openai.codex" }

M.settleSeconds = 3      -- 屏幕组合连续这么久没变化才自动整理
M.hotkey = { { "ctrl", "alt", "cmd" }, "L" }

local logLines = {}
local function log(fmt, ...)
  local line = os.date("%H:%M:%S ") .. string.format(fmt, ...)
  table.insert(logLines, line)
  if #logLines > 300 then table.remove(logLines, 1) end
  -- 从终端 `hs` 调用期间 print 会被转到那条连接上，连接关掉后再 print 会抛错；吞掉，别拖垮整理流程
  pcall(print, "[display_roles] " .. line)
end
function M.log(n)
  n = n or 40
  return table.concat(logLines, "\n", math.max(1, #logLines - n + 1))
end

---------------------------------------------------------------------------
-- 屏幕角色
---------------------------------------------------------------------------
function M.detectRoles()
  local roles, externals = {}, {}
  for _, s in ipairs(hs.screen.allScreens()) do
    if (s:name() or ""):find("Built%-in") then
      roles.laptop = s
    else
      table.insert(externals, s)
    end
  end
  if not roles.laptop then return nil, "没有内建屏（合盖？）" end
  if #externals ~= 2 then return nil, string.format("外接屏有 %d 台，需要 2 台", #externals) end
  for _, s in ipairs(externals) do
    local f = s:fullFrame()
    local key = (f.h > f.w) and "portrait" or "landscape"
    if roles[key] then return nil, "两台外接屏方向相同" end
    roles[key] = s
  end
  return roles
end

local function screenSignature()
  local ids = {}
  for _, s in ipairs(hs.screen.allScreens()) do
    local f = s:fullFrame()
    table.insert(ids, string.format("%s:%dx%d", s:getUUID(), f.w, f.h))
  end
  table.sort(ids)
  return table.concat(ids, "|")
end

---------------------------------------------------------------------------
-- 找出不在目标屏上的窗口（用 CGWindowList + spaces，不依赖窗口是否在当前空间）
---------------------------------------------------------------------------
-- pid → 应用；直接 applicationForPID 碰到后台进程会刷错误日志
local function appsByPid()
  local m = {}
  for _, a in ipairs(hs.application.runningApplications()) do m[a:pid()] = a end
  return m
end

-- 重新全屏失败的窗口，下次整理（含 ⌃⌥⌘L）时补一次全屏
local wantFullscreen = {}

-- 各应用最近一次全屏的是哪些窗口（窗口编号在应用不重启时不变）。需要补全屏时优先选它们，
-- 避免两个窗口都退出全屏后选错、跟原来对调。存在 hs.settings 里，重载配置、重启 Hammerspoon 都不丢。
-- 只在至少有一个全屏窗口时更新，所以窗口都退出全屏时记录保持不变。
local LAST_FS_KEY = "display_roles.lastFullscreen"
local lastFS = hs.settings.get(LAST_FS_KEY) or {}
local function rememberFullscreen(bid, ids)
  if #ids == 0 then return end
  local new, old, changed = {}, lastFS[bid] or {}, false
  for _, id in ipairs(ids) do
    new[tostring(id)] = true
    if not old[tostring(id)] then changed = true end
  end
  for k in pairs(old) do if not new[k] then changed = true end end
  if changed then
    lastFS[bid] = new
    hs.settings.set(LAST_FS_KEY, lastFS)
  end
end
function M.lastFullscreen() return lastFS end
-- 手动纠正用：指定某应用「上次全屏」的窗口编号
function M.setLastFullscreen(bid, ids)
  lastFS[bid] = nil
  rememberFullscreen(bid, ids)
end

-- hs.window.list 只返回当前可见的窗口，其他空间里的要靠 bin/winlist（CGWindowList optionAll）
local winlist = hs.configdir .. "/bin/winlist"
function M.allWindowRecords()
  local out, ok = hs.execute(string.format("%q", winlist))
  local recs = {}
  if not ok then log("winlist 运行失败"); return recs end
  for line in out:gmatch("[^\n]+") do
    local id, pid, alpha, w, h = line:match("^(%d+)\t(%d+)\t([%d%.]+)\t(%d+)\t(%d+)$")
    if id then
      table.insert(recs, { id = tonumber(id), pid = tonumber(pid), alpha = tonumber(alpha),
                           w = tonumber(w), h = tonumber(h) })
    end
  end
  return recs
end

function M.collectMisplaced(roles)
  local out, pidApps = {}, appsByPid()
  for _, r in ipairs(M.allWindowRecords()) do
    local app = pidApps[r.pid]
    local bid = app and app:bundleID()
    local rule = bid and M.rules[bid]
    -- 横屏的窗口由 buildLandscape 统一处理（要管空间顺序）
    if rule and rule.role ~= "landscape" and r.alpha > 0 and r.w >= 200 and r.h >= 150 then
      local spaces = hs.spaces.windowSpaces(r.id) or {}
      if #spaces == 1 then                       -- 0 个 = 最小化/隐藏；多个 = 粘性窗口，都不动
        local sid = spaces[1]
        local target = roles[rule.role]
        local fullscreen = hs.spaces.spaceType(sid) == "fullscreen"
        local onTarget = hs.spaces.spaceDisplay(sid) == target:getUUID()
        local refullscreen = onTarget and wantFullscreen[r.id] and not fullscreen
        if not onTarget or refullscreen then
          table.insert(out, {
            id = r.id, app = app, appName = app:name(), rule = rule, target = target,
            spaceID = sid, fullscreen = fullscreen or refullscreen, refullscreen = refullscreen,
          })
        end
      end
    end
  end
  return out
end

-- 横屏现状：规则内的横屏窗口在哪、横屏空间顺序是否符合 landscapeOrder
local function shortName(bid)
  local a = hs.application.get(bid)
  return a and a:name() or bid
end

function M.landscapeState(roles)
  local L = roles.landscape
  local LUUID = L:getUUID()
  local pidApps, recs = appsByPid(), {}
  for _, r in ipairs(M.allWindowRecords()) do
    if r.alpha > 0 and r.w >= 200 and r.h >= 150 then recs[r.id] = r end
  end
  local items, fsCount = {}, {}
  for id, r in pairs(recs) do
    local app = pidApps[r.pid]
    local bid = app and app:bundleID()
    local rule = bid and M.rules[bid]
    if rule and rule.role == "landscape" then
      local sp = hs.spaces.windowSpaces(id) or {}
      if #sp == 1 then
        local isFS = hs.spaces.spaceType(sp[1]) == "fullscreen"
        local it = { id = id, app = app, appName = app:name(), bid = bid, rule = rule, target = L,
                     spaceID = sp[1], isFS = isFS, wantFS = isFS or wantFullscreen[id] == true,
                     area = r.w * r.h, onL = hs.spaces.spaceDisplay(sp[1]) == LUUID }
        table.insert(items, it)
        if it.wantFS then fsCount[bid] = (fsCount[bid] or 0) + 1 end
      end
    end
  end
  -- 顺带记下现在全屏的窗口
  local fsIds = {}
  for _, it in ipairs(items) do
    if it.isFS then
      fsIds[it.bid] = fsIds[it.bid] or {}
      table.insert(fsIds[it.bid], it.id)
    end
  end
  for bid, ids in pairs(fsIds) do rememberFullscreen(bid, ids) end
  -- 列在 landscapeOrder 里的应用至少要有一个全屏窗口；一个都没有时补一个：
  -- 优先选上次全屏的那个窗口，其次选最大的，再按编号
  for _, e in ipairs(M.landscapeOrder) do
    if e ~= "desktop" and not fsCount[e] then
      local remembered = lastFS[e] or {}
      local function better(a, b)
        local ra, rb = remembered[tostring(a.id)] == true, remembered[tostring(b.id)] == true
        if ra ~= rb then return ra end
        if a.area ~= b.area then return a.area > b.area end
        return a.id < b.id
      end
      local best
      for _, it in ipairs(items) do
        if it.bid == e and (not best or better(it, best)) then best = it end
      end
      if best then
        best.wantFS = true
        best.rememberedFS = remembered[tostring(best.id)] == true
        fsCount[e] = 1
      end
    end
  end
  -- 实际顺序：普通桌面记 "desktop"，含规则内窗口的全屏空间记其应用
  local seq, full, userCount = {}, {}, 0
  for _, sid in ipairs(hs.spaces.spacesForScreen(L) or {}) do
    local label = "other"                      -- 规则外应用的全屏空间
    if hs.spaces.spaceType(sid) == "user" then
      userCount = userCount + 1
      label = "desktop"
    else
      for _, wid in ipairs(hs.spaces.windowsForSpace(sid) or {}) do
        local r = recs[wid]
        local app = r and pidApps[r.pid]
        local bid = app and app:bundleID()
        if bid and M.rules[bid] and M.rules[bid].role == "landscape" then label = bid; break end
      end
    end
    table.insert(full, { sid = sid, label = label })
    if label ~= "other" then table.insert(seq, label) end
  end
  -- 期望顺序：按 landscapeOrder 展开（只算现在有全屏窗口的应用），没列出的放最后
  local expected, listed = {}, {}
  for _, e in ipairs(M.landscapeOrder) do
    if e == "desktop" then
      table.insert(expected, "desktop")
    else
      listed[e] = true
      for _ = 1, (fsCount[e] or 0) do table.insert(expected, e) end
    end
  end
  local extra = {}
  for bid, n in pairs(fsCount) do
    if not listed[bid] then for _ = 1, n do table.insert(extra, bid) end end
  end
  table.sort(extra)
  for _, bid in ipairs(extra) do table.insert(expected, bid) end

  local allOnL = true
  for _, it in ipairs(items) do if not it.onL then allOnL = false end end
  local orderOK = table.concat(seq, ",") == table.concat(expected, ",")
  local ok = allOnL and userCount == 1 and orderOK
  local function names(list)
    local t = {}
    for _, x in ipairs(list) do table.insert(t, x == "desktop" and "桌面" or shortName(x)) end
    return table.concat(t, " | ")
  end
  return { ok = ok, orderOK = orderOK, items = items, userCount = userCount, allOnL = allOnL,
           full = full, expected = expected, seqText = names(seq), expectedText = names(expected) }
end

-- 记下 landscapeOrder 里各应用现在全屏的窗口（不需要三块屏都在，也不需要辅助功能权限）
function M.snapshotFullscreen()
  local listed = {}
  for _, e in ipairs(M.landscapeOrder) do if e ~= "desktop" then listed[e] = true end end
  local pidApps, fsIds = appsByPid(), {}
  for _, r in ipairs(M.allWindowRecords()) do
    local app = pidApps[r.pid]
    local bid = app and app:bundleID()
    if bid and listed[bid] and r.alpha > 0 and r.w >= 200 and r.h >= 150 then
      local sp = hs.spaces.windowSpaces(r.id) or {}
      if #sp == 1 and hs.spaces.spaceType(sp[1]) == "fullscreen" then
        fsIds[bid] = fsIds[bid] or {}
        table.insert(fsIds[bid], r.id)
      end
    end
  end
  for bid, ids in pairs(fsIds) do rememberFullscreen(bid, ids) end
end

function M.plan()
  local roles, why = M.detectRoles()
  if not roles then return "屏幕组合不匹配：" .. why end
  local lines = {
    string.format("笔记本=%s  竖屏=%s  横屏=%s", roles.laptop:name(), roles.portrait:name(), roles.landscape:name()),
  }
  local items = M.collectMisplaced(roles)
  for _, it in ipairs(items) do
    table.insert(lines, string.format("  %s #%d %s → %s", it.appName, it.id,
      it.fullscreen and "全屏" or "普通", it.rule.role))
  end
  if #items == 0 then table.insert(lines, "  笔记本/竖屏：全部已就位") end
  local ls = M.landscapeState(roles)
  table.insert(lines, "  横屏现在：" .. ls.seqText)
  table.insert(lines, "  横屏期望：" .. ls.expectedText .. (ls.ok and "  ✓" or "  → 需要重建"))
  return table.concat(lines, "\n")
end

---------------------------------------------------------------------------
-- 异步小工具：定时器要留引用，否则可能被回收
---------------------------------------------------------------------------
local live = {}
local function guarded(fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then log("回调出错：%s", tostring(err)) end
end
local function after(sec, fn)
  local t
  t = hs.timer.doAfter(sec, function() live[t] = nil; guarded(fn) end)
  live[t] = true
end
local function waitFor(pred, timeout, cb)
  local deadline = hs.timer.secondsSinceEpoch() + timeout
  local t
  t = hs.timer.doEvery(0.1, function()
    local okCall, ok = pcall(pred)
    ok = okCall and ok == true
    if ok or hs.timer.secondsSinceEpoch() > deadline then
      t:stop(); live[t] = nil; guarded(cb, ok)
    end
  end)
  live[t] = true
end
local function runSeq(tasks, done)
  local i = 0
  local function nextTask()
    i = i + 1
    if i > #tasks then return done() end
    local ok, err = pcall(tasks[i], nextTask)
    if not ok then log("步骤出错：%s", tostring(err)); nextTask() end
  end
  nextTask()
end

---------------------------------------------------------------------------
-- 空间切换
---------------------------------------------------------------------------
local function spaceIsActive(sid)
  for _, active in pairs(hs.spaces.activeSpaces() or {}) do
    if active == sid then return true end
  end
  return false
end

local function gotoSpaceAndWait(sid, cb)
  local ok, err = hs.spaces.gotoSpace(sid)
  if not ok then log("gotoSpace 失败：%s", tostring(err)); return cb(false) end
  waitFor(function() return spaceIsActive(sid) end, 4, function(ok2)
    after(0.5, function() cb(ok2) end)
  end)
end

local function userSpacesOn(screen)
  local t = {}
  for _, sid in ipairs(hs.spaces.spacesForScreen(screen) or {}) do
    if hs.spaces.spaceType(sid) == "user" then table.insert(t, sid) end
  end
  return t
end

-- 让某屏显示指定空间（窗口移到这块屏时会落进它当前显示的空间）
local function ensureScreenShows(screen, sid, cb)
  if hs.spaces.activeSpaceOnScreen(screen) == sid then return cb(true) end
  gotoSpaceAndWait(sid, cb)
end

-- 目标屏当前若是全屏空间，先切回它的普通桌面，窗口才能落在桌面上
local function ensureTargetShowsDesktop(screen, cb)
  local active = hs.spaces.activeSpaceOnScreen(screen)
  if active and hs.spaces.spaceType(active) == "user" then return cb(true) end
  for _, sid in ipairs(hs.spaces.spacesForScreen(screen) or {}) do
    if hs.spaces.spaceType(sid) == "user" then
      log("%s 正显示全屏空间，先切回桌面", screen:name())
      return gotoSpaceAndWait(sid, cb)
    end
  end
  cb(false)
end

-- 让窗口所在空间成为当前空间：先激活应用，不行再用 Mission Control 切
local function ensureSpaceActive(it, cb)
  if spaceIsActive(it.spaceID) then return cb(true) end
  if it.app then it.app:activate() end
  waitFor(function() return spaceIsActive(it.spaceID) end, 2, function(ok)
    if ok then return after(0.4, function() cb(true) end) end
    log("激活 %s 没切到目标空间，改用 Mission Control", it.appName)
    gotoSpaceAndWait(it.spaceID, cb)
  end)
end

---------------------------------------------------------------------------
-- Mission Control 里拖空间缩略图（macOS 没有调整空间顺序的接口，只能模拟手动拖）
---------------------------------------------------------------------------
-- 某块屏在 Mission Control 顶部空间条里的按钮，顺序与 hs.spaces.spacesForScreen 一致
local function mcSpaceButtons(screen)
  local dockApp = hs.application.applicationsForBundleID("com.apple.dock")[1]
  if not dockApp then return nil end
  local dock = hs.axuielement.applicationElement(dockApp)
  for _, c in ipairs(dock:attributeValue("AXChildren") or {}) do
    if c.AXIdentifier == "mc" then
      for _, d in ipairs(c:attributeValue("AXChildren") or {}) do
        if d.AXIdentifier == "mc.display" and d.AXDisplayID == screen:id() then
          for _, s in ipairs(d:attributeValue("AXChildren") or {}) do
            if s.AXIdentifier == "mc.spaces" then
              for _, l in ipairs(s:attributeValue("AXChildren") or {}) do
                if l.AXIdentifier == "mc.spaces.list" then return l:attributeValue("AXChildren") or {} end
              end
            end
          end
        end
      end
    end
  end
end

-- 把第 fromIdx 个空间拖到第 afterIdx 个和第 afterIdx+1 个之间（afterIdx = 0 表示最前面）
-- 空间条平时是收起的（一排小标签，位置还在屏幕上沿之外）。直接设光标位置不会让它展开，
-- 要发真实的鼠标移动事件滑到这块屏的上沿；展开成缩略图后再重新取位置。
-- 按下后要立刻开始移动，按在收起的标签上会被当成单击（切空间并关闭 Mission Control）。
local function dragSpace(screen, fromIdx, afterIdx, cb)
  local function frame(b) local p, z = b.AXPosition, b.AXSize; return { x = p.x, y = p.y, w = z.w, h = z.h } end
  local btns = mcSpaceButtons(screen)
  if not btns or not btns[fromIdx] then
    log("Mission Control 里找不到空间按钮")
    return cb(false)
  end
  local f0 = frame(btns[fromIdx])
  local sf = screen:fullFrame()
  local function hover(done)
    local T = hs.eventtap.event.types
    local n, tmr = 0, nil
    tmr = hs.timer.doEvery(0.05, function()
      n = n + 1
      local y = math.max(sf.y + 2, sf.y + 80 - n * 15)   -- 从上沿下方 80px 往上滑到上沿内
      hs.eventtap.event.newMouseEvent(T.mouseMoved, { x = f0.x + f0.w / 2, y = y }):post()
      if n >= 6 then tmr:stop(); live[tmr] = nil; after(1.0, done) end
    end)
    live[tmr] = true
  end
  local function expanded()
    local b = mcSpaceButtons(screen)
    if b and b[fromIdx] and frame(b[fromIdx]).h >= 50 then return b end
  end
  local doDrag
  hover(function()
    btns = expanded()
    if btns then return doDrag() end
    log("空间条没展开，再试一次")
    hover(function()
      btns = expanded()
      if not btns then log("空间条还是没展开，放弃这次拖动"); return cb(false) end
      doDrag()
    end)
  end)
  doDrag = function()
    local fs = frame(btns[fromIdx])
    local src = { x = fs.x + fs.w / 2, y = fs.y + fs.h / 2 }
    local dstX
    if afterIdx <= 0 then
      dstX = frame(btns[1]).x - 16
    elseif afterIdx >= #btns then
      local fl = frame(btns[#btns]); dstX = fl.x + fl.w + 16
    else
      local fa, fb = frame(btns[afterIdx]), frame(btns[afterIdx + 1])
      dstX = (fa.x + fa.w + fb.x) / 2
    end
    local dst = { x = dstX, y = src.y }
    local T = hs.eventtap.event.types
    hs.eventtap.event.newMouseEvent(T.leftMouseDown, src):post()
    local steps, i = 20, 0
    local tmr
    tmr = hs.timer.doEvery(0.04, function()
      i = i + 1
      local p = { x = src.x + (dst.x - src.x) * i / steps, y = src.y + (i < steps and 30 or 0) }
      hs.eventtap.event.newMouseEvent(T.leftMouseDragged, p):post()
      if i >= steps then
        tmr:stop(); live[tmr] = nil
        after(0.6, function()
          hs.eventtap.event.newMouseEvent(T.leftMouseUp, dst):post()
          after(1.2, function() cb(true) end)
        end)
      end
    end)
    live[tmr] = true
  end
end
M._dragSpace = dragSpace

-- 横屏空间顺序不对时，打开 Mission Control 逐个往左拖到位（选择排序，最多拖 6 次）
local function reorderLandscape(roles, cb)
  local L = roles.landscape
  local savedMouse = hs.mouse.absolutePosition()
  local drags = 0
  local function finish(ok)
    hs.spaces.closeMissionControl()
    after(1.0, function() hs.mouse.absolutePosition(savedMouse); cb(ok) end)
  end
  local function step()
    local st = M.landscapeState(roles)
    if st.orderOK then return finish(true) end
    if drags >= 6 then log("拖了 %d 次顺序还不对，放弃", drags); return finish(false) end
    local filtered = {}
    for idx, e in ipairs(st.full) do
      if e.label ~= "other" then table.insert(filtered, { idx = idx, label = e.label }) end
    end
    local fromIdx, afterIdx
    -- 常见情况：全屏空间已按顺序排好，只有桌面位置不对 → 拖一次桌面
    local curNoDesk, expNoDesk, deskCur, deskExp = {}, {}, nil, nil
    for k, e in ipairs(filtered) do
      if e.label == "desktop" then deskCur = k else table.insert(curNoDesk, e.label) end
    end
    for k, x in ipairs(st.expected) do
      if x == "desktop" then deskExp = k else table.insert(expNoDesk, x) end
    end
    if deskCur and deskExp and table.concat(curNoDesk, ",") == table.concat(expNoDesk, ",") then
      fromIdx = filtered[deskCur].idx
      -- 期望里桌面前面那一项在当前列表的位置；桌面拖到它后面
      local prevLabel = st.expected[deskExp - 1]
      afterIdx = 0
      if prevLabel then
        for _, e in ipairs(filtered) do
          if e.label == prevLabel then afterIdx = e.idx end
        end
      end
    else
      -- 一般情况：找第一个不对的位置，把该在那里的空间往左拖过去
      local i
      for k = 1, #st.expected do
        if not filtered[k] or filtered[k].label ~= st.expected[k] then i = k; break end
      end
      if not i or not filtered[i] then log("排序：横屏上的空间比期望少，放弃"); return finish(false) end
      local j
      for k = i + 1, #filtered do
        if filtered[k].label == st.expected[i] then j = k; break end
      end
      if not j then log("排序：横屏上找不到 %s 的空间", tostring(st.expected[i])); return finish(false) end
      fromIdx, afterIdx = filtered[j].idx, filtered[i].idx - 1
    end
    local function doDrag()
      log("拖动空间：第 %d 个 → 第 %d 个后面", fromIdx, afterIdx)
      dragSpace(L, fromIdx, afterIdx, function(ok)
        drags = drags + 1
        if not ok then return finish(false) end
        after(0.3, step)
      end)
    end
    -- 上一次拖动可能被当成单击把 Mission Control 关了，没开就重新打开
    if mcSpaceButtons(L) then return doDrag() end
    hs.spaces.openMissionControl()
    after(1.5, doDrag)
  end
  hs.spaces.openMissionControl()
  after(1.5, step)
end

---------------------------------------------------------------------------
-- 移动窗口
---------------------------------------------------------------------------
local function moveNormal(win, it)
  win:moveToScreen(it.target, false, true, 0)
  if it.rule.mode == "fill" then win:maximize(0) end
end

-- 进入全屏：窗口必须是焦点窗口才可靠；第一次不成就激活应用再试一次
local function enterFullscreen(win, it, cb)
  local function attempt(n)
    if n == 2 and it.app then it.app:activate() end
    win:focus()
    after(0.5, function()
      win:setFullScreen(true)
      waitFor(function() return win:isFullScreen() == true end, 4, function(ok)
        if ok then
          wantFullscreen[it.id] = nil
          return after(0.8, function() cb(true) end)
        end
        if n < 2 then log("%s 第一次进全屏没成功，重试", it.appName); return attempt(n + 1) end
        log("%s 重新全屏失败，已记下，⌃⌥⌘L 会补", it.appName)
        wantFullscreen[it.id] = true
        cb(false)
      end)
    end)
  end
  attempt(1)
end

local function moveFullscreen(win, it, cb)
  win:setFullScreen(false)
  waitFor(function() return win:isFullScreen() == false end, 5, function(ok)
    if not ok then log("%s 退出全屏超时", it.appName); return cb(false) end
    after(0.8, function()
      moveNormal(win, it)
      after(1.0, function() enterFullscreen(win, it, cb) end)
    end)
  end)
end

-- 只在所属应用里找窗口；hs.window.get 会扫所有应用，慢好几秒
local function axWindow(it)
  if it.app then
    for _, w in ipairs(it.app:allWindows()) do
      if w:id() == it.id then return w end
    end
  end
  return hs.window.get(it.id)
end

local function processItem(it, cb)
  local sp = hs.spaces.windowSpaces(it.id) or {}
  if #sp ~= 1 then log("%s #%d 已消失或不在单一空间（多半是全屏动画的临时窗口），跳过", it.appName, it.id); return cb(nil) end
  it.spaceID = sp[1]
  if it.refullscreen then
    return ensureSpaceActive(it, function(active)
      local win = active and axWindow(it)
      if not win then log("补全屏：拿不到 %s #%d", it.appName, it.id); return cb(false) end
      log("补全屏 %s #%d", it.appName, it.id)
      enterFullscreen(win, it, cb)
    end)
  end
  if hs.spaces.spaceDisplay(it.spaceID) == it.target:getUUID() then return cb(true) end
  ensureTargetShowsDesktop(it.target, function()
    ensureSpaceActive(it, function(active)
      if not active then log("切不到 %s #%d 所在空间", it.appName, it.id); return cb(false) end
      local win = axWindow(it)
      if not win then log("拿不到 %s #%d 的窗口对象", it.appName, it.id); return cb(false) end
      log("移动 %s #%d（%s）→ %s", it.appName, it.id, win:isFullScreen() and "全屏" or "普通", it.rule.role)
      if win:isFullScreen() then
        moveFullscreen(win, it, cb)
      else
        moveNormal(win, it)
        after(0.2, function() cb(true) end)
      end
    end)
  end)
end

---------------------------------------------------------------------------
-- 横屏：按 landscapeOrder 重建空间顺序
---------------------------------------------------------------------------
-- 把窗口放进横屏的桌面 desk；原本全屏的放好后再进全屏（新全屏空间会排在横屏最后）
local function placeOnLandscape(it, roles, desk, cb)
  local L = roles.landscape
  local sp = hs.spaces.windowSpaces(it.id) or {}
  if #sp ~= 1 then log("%s #%d 已消失或不在单一空间，跳过", it.appName, it.id); return cb(nil) end
  it.spaceID = sp[1]
  if not it.wantFS and it.spaceID == desk then return cb(true) end
  ensureSpaceActive(it, function(active)
    local win = active and axWindow(it)
    if not win then log("拿不到 %s #%d 的窗口对象", it.appName, it.id); return cb(false) end
    local function intoDesk()
      ensureScreenShows(L, desk, function(shown)
        if not shown then log("横屏切不到目标桌面"); return cb(false) end
        win:moveToScreen(L, false, true, 0)
        win:maximize(0)
        log("放置 %s #%d（%s%s）", it.appName, it.id, it.wantFS and "全屏" or "普通",
          it.rememberedFS and "，按上次全屏的窗口" or "")
        if it.wantFS then
          after(1.0, function() enterFullscreen(win, it, cb) end)
        else
          after(0.3, function() cb(true) end)
        end
      end)
    end
    local function moveIn()
      if (hs.spaces.windowSpaces(it.id) or {})[1] == desk then
        -- 已经在横屏的目标桌面上：原地铺满，需要全屏就直接进全屏
        win:maximize(0)
        log("放置 %s #%d（原地%s%s）", it.appName, it.id, it.wantFS and "进全屏" or "铺满",
          it.rememberedFS and "，按上次全屏的窗口" or "")
        if it.wantFS then return after(0.5, function() enterFullscreen(win, it, cb) end) end
        return cb(true)
      end
      local s = win:screen()
      if s and s:getUUID() == L:getUUID() then
        -- 在横屏的另一个桌面上：同一块屏换桌面做不到，先弹回笔记本再进来
        ensureScreenShows(roles.laptop, userSpacesOn(roles.laptop)[1], function()
          win:moveToScreen(roles.laptop, false, true, 0)
          after(0.5, intoDesk)
        end)
      else
        intoDesk()
      end
    end
    if win:isFullScreen() then
      win:setFullScreen(false)
      waitFor(function() return win:isFullScreen() == false end, 5, function(ok)
        if not ok then log("%s 退出全屏超时", it.appName); return cb(false) end
        after(0.8, moveIn)
      end)
    else
      moveIn()
    end
  end)
end

local function buildLandscape(roles, report, cb)
  local L = roles.landscape
  local st = M.landscapeState(roles)
  if st.ok then return cb() end
  local users = userSpacesOn(L)
  if #users ~= 1 then
    log("横屏有 %d 个普通桌面，不排序，只把窗口挪过去", #users)
    local tasks = {}
    for _, it in ipairs(st.items) do
      if not it.onL then
        it.fullscreen = it.wantFS
        table.insert(tasks, function(nextT) processItem(it, function(ok) report(ok); nextT() end) end)
      end
    end
    return runSeq(tasks, cb)
  end
  log("整理横屏：现在 %s；期望 %s", st.seqText, st.expectedText)

  -- 1) 不在横屏上的全屏窗口按期望顺序依次重新全屏（新全屏空间排在最后），普通窗口放进横屏桌面
  local slot = {}
  for i, e in ipairs(M.landscapeOrder) do slot[e] = i end
  local desk = users[1]
  local fsItems, normalItems = {}, {}
  for _, it in ipairs(st.items) do
    if it.wantFS then
      if not it.onL or not it.isFS then          -- 不在横屏上，或者在横屏上但还不是全屏
        it.slot = slot[it.bid] or (#M.landscapeOrder + 1)
        table.insert(fsItems, it)
      end
    elseif not (it.onL and it.spaceID == desk) then
      table.insert(normalItems, it)
    end
  end
  table.sort(fsItems, function(a, b) return a.slot < b.slot end)
  local tasks = {}
  for _, group in ipairs({ fsItems, normalItems }) do
    for _, it in ipairs(group) do
      table.insert(tasks, function(nextT)
        placeOnLandscape(it, roles, desk, function(ok) report(ok); nextT() end)
      end)
    end
  end
  -- 2) 顺序不对就到 Mission Control 里拖
  table.insert(tasks, function(nextT)
    if M.landscapeState(roles).orderOK then return nextT() end
    reorderLandscape(roles, function() nextT() end)
  end)
  runSeq(tasks, function()
    local st2 = M.landscapeState(roles)
    log("横屏结果：%s（%s）", st2.seqText, st2.ok and "符合期望" or ("期望 " .. st2.expectedText))
    cb()
  end)
end

-- 测试用：把某应用的第一个窗口挪到指定角色的屏上（保持全屏状态），模拟拔线后的样子
-- bundleIDs 可以是一个或一组；这些应用的全部窗口依次挪过去，结束时记一行「debugMove 结束」
function M.debugMove(bundleIDs, role)
  local roles = M.detectRoles()
  if not roles then return "屏幕组合不匹配" end
  if type(bundleIDs) == "string" then bundleIDs = { bundleIDs } end
  local want = {}
  for _, b in ipairs(bundleIDs) do want[b] = true end
  local pidApps, tasks, names = appsByPid(), {}, {}
  for _, r in ipairs(M.allWindowRecords()) do
    local app = pidApps[r.pid]
    if app and want[app:bundleID()] and r.alpha > 0 and r.w >= 200 and r.h >= 150 then
      local sp = hs.spaces.windowSpaces(r.id) or {}
      if #sp == 1 then
        local it = { id = r.id, app = app, appName = app:name(), rule = { role = role, mode = "fill" },
                     target = roles[role], spaceID = sp[1] }
        table.insert(names, string.format("%s#%d", it.appName, r.id))
        table.insert(tasks, function(nextT)
          processItem(it, function(ok)
            log("debugMove %s #%d → %s：%s", it.appName, it.id, role, ok and "完成" or "失败")
            nextT()
          end)
        end)
      end
    end
  end
  runSeq(tasks, function() log("debugMove 结束") end)
  return "debugMove → " .. role .. "：" .. table.concat(names, ", ")
end

---------------------------------------------------------------------------
-- 整理入口
---------------------------------------------------------------------------
local running, rerunRequested = false, false

function M.arrange(reason)
  if running then rerunRequested = true; log("正在整理，结束后再跑一次"); return end
  local roles, why = M.detectRoles()
  if not roles then
    log("%s：不整理，%s", reason, why)
    if reason == "hotkey" then hs.alert.show("屏幕组合不匹配，未整理：" .. why) end
    return
  end
  if not hs.accessibilityState() then hs.alert.show("Hammerspoon 还没有辅助功能权限"); return end
  local items = M.collectMisplaced(roles)
  local landscapeOK = M.landscapeState(roles).ok
  if #items == 0 and landscapeOK then
    log("%s：全部已就位", reason)
    if reason == "hotkey" then hs.alert.show("窗口都已就位") end
    return
  end
  -- 普通窗口先、全屏窗口后；同类里当前可见空间的先
  local function key(it) return (it.fullscreen and 2 or 0) + (spaceIsActive(it.spaceID) and 0 or 1) end
  table.sort(items, function(a, b) return key(a) < key(b) end)

  running = true
  -- 兜底：任务链万一中途断掉，150 秒后自动复位，避免之后一直「正在整理」
  if M._watchdog then M._watchdog:stop() end
  M._watchdog = hs.timer.doAfter(150, function()
    if running then
      running = false
      log("整理超时，已复位")
      hs.alert.show("整理超时，已复位，可按 ⌃⌥⌘L 重试", 3)
    end
  end)
  local front = hs.window.focusedWindow()
  local okCount, failCount = 0, 0
  hs.alert.show(landscapeOK and "开始整理窗口，先别碰键鼠" or "开始整理窗口并重排横屏空间，约半分钟，先别碰键鼠")
  log("%s：开始整理，笔记本/竖屏 %d 个窗口，横屏%s", reason, #items, landscapeOK and "已就位" or "需要重建")
  local function report(ok)
    if ok == true then okCount = okCount + 1 elseif ok == false then failCount = failCount + 1 end
  end
  local tasks = {}
  for _, it in ipairs(items) do
    table.insert(tasks, function(nextTask)
      processItem(it, function(ok) report(ok); nextTask() end)
    end)
  end
  if not landscapeOK then
    table.insert(tasks, function(nextTask) buildLandscape(roles, report, nextTask) end)
  end
  runSeq(tasks, function()
    running = false
    if M._watchdog then M._watchdog:stop(); M._watchdog = nil end
    if front then pcall(function() front:focus() end) end
    local orderNote = landscapeOK and "" or (M.landscapeState(roles).orderOK and "，横屏顺序已排好" or "，横屏顺序没排好")
    local msg = string.format("整理完成：移动 %d 个窗口%s%s", okCount, orderNote,
      failCount > 0 and string.format("，%d 个失败，按 ⌃⌥⌘L 重试", failCount) or "")
    hs.alert.show(msg, 3)
    log(msg)
    if rerunRequested then rerunRequested = false; after(1, function() M.arrange("rerun") end) end
  end)
end

---------------------------------------------------------------------------
-- 触发：屏幕组合变化后稳定 settleSeconds 秒再判断；快捷键手动重跑
---------------------------------------------------------------------------
local lastSig
local settle = hs.timer.delayed.new(M.settleSeconds, function()
  local sig = screenSignature()
  if sig == lastSig then return end           -- Dock 变化等引起的回调，组合没变就忽略
  lastSig = sig
  M.arrange("auto")
end)

function M.start()
  lastSig = screenSignature()                 -- 重载配置时不自动整理
  M.watcher = hs.screen.watcher.new(function() settle:start() end):start()
  M.hotkeyObj = hs.hotkey.bind(M.hotkey[1], M.hotkey[2], function() M.arrange("hotkey") end)
  -- 每 60 秒记一次各应用全屏的窗口，让「上次全屏的窗口」跟上你手动的切换；整理进行中跳过
  pcall(M.snapshotFullscreen)
  M.fsTimer = hs.timer.doEvery(60, function()
    if not running then pcall(M.snapshotFullscreen) end
  end)
  local roles, why = M.detectRoles()
  log("已启动；%s", roles and string.format("笔记本=%s 竖屏=%s 横屏=%s",
    roles.laptop:name(), roles.portrait:name(), roles.landscape:name()) or ("当前组合不匹配：" .. why))
end

return M
