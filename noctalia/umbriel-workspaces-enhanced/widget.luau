--!nonstrict
-- Umbriel workspace switcher with per-workspace app icons.
-- Reads workspace/window snapshots from Umbriel's IPC event stream and renders
-- one clickable pill per workspace, colored by state and listing the app
-- glyphs open on it.
--
-- Live updates come from `noctalia.compositor.subscribe` (Umbriel's native
-- "workspaces" and "windows" event families), with a slow polling fallback in
-- case the stream is unavailable. Poll refreshes are coalesced so an event
-- burst never loses its tail.

local workspaces = nil
local windows = nil

-- Guards for poll refresh coalescing (see refresh()).
local refreshInFlight = false
local refreshPending = false

local function lower(s)
  if s == nil then
    return ""
  end
  return string.lower(s)
end

-- Normalizes the configured app-id -> glyph map. The docs promise an
-- associative table, but we also tolerate a list of {key, value} rows and
-- skip empty values, so a half-broken save from the settings GUI degrades
-- to the default icon instead of wiping every glyph off the bar.
local function normalizeIconMap(cfg)
  local icons = {}
  if type(cfg) ~= "table" then
    return icons
  end
  for k, v in pairs(cfg) do
    if type(k) == "string" and type(v) == "string" and v ~= "" then
      icons[lower(k)] = v
    elseif type(v) == "table" then
      local kk = v.key or v.app_id or v[1]
      local vv = v.value or v.glyph or v[2]
      if type(kk) == "string" and type(vv) == "string" and vv ~= "" then
        icons[lower(kk)] = vv
      end
    end
  end
  return icons
end

local function cmpWindow(a, b)
  local ac = tonumber(a.column) or -1
  local bc = tonumber(b.column) or -1
  local ar = tonumber(a.row) or -1
  local br = tonumber(b.row) or -1
  local atiled = ac >= 0 or ar >= 0
  local btiled = bc >= 0 or br >= 0

  if atiled ~= btiled then
    -- Tiled windows first, floating windows after them.
    return atiled
  end

  if atiled and btiled then
    if ac ~= bc then
      return ac < bc
    end
    if ar ~= br then
      return ar < br
    end
    local at = tonumber(a.tab_index) or -1
    local bt = tonumber(b.tab_index) or -1
    if at ~= bt then
      return at < bt
    end
  else
    -- In layouts without columns (dwindle/master/stacking) or for floating
    -- windows, fall back to on-screen position.
    local ax = tonumber(a.x) or 0
    local bx = tonumber(b.x) or 0
    if ax ~= bx then
      return ax < bx
    end
    local ay = tonumber(a.y) or 0
    local by = tonumber(b.y) or 0
    if ay ~= by then
      return ay < by
    end
  end

  return tostring(a.id or "") < tostring(b.id or "")
end

local function focus(ws)
  -- Umbriel resolves an --index against the selected output. Pass the output
  -- explicitly so workspaces on other monitors can be clicked directly.
  noctalia.umbriel.action({
    action = "workspace-switch",
    workspace = tonumber(ws.index) or ws.index,
    output = ws.output,
  })
end

-- Expands the `format` template (same placeholders as the original module):
-- {index}, {name}, {index-and-name}, {value}, {separator}, {window-icons}.
-- Unknown placeholders are left untouched.
local function formatLabel(fmt, ws, separator, windowIcons)
  local index = tostring(ws.index or "")
  -- Umbriel gives dynamic anonymous workspaces a positional display name
  -- ("1", "2", ...). Treat those as unnamed so {index-and-name} does not
  -- become "1 1"; explicit named workspaces keep their name.
  local name = ""
  if ws.named == true and type(ws.name) == "string" then
    name = ws.name
  end
  local indexAndName = index
  if name ~= "" then
    indexAndName = index .. " " .. name
  end
  local value = name ~= "" and name or index
  local sep = windowIcons ~= "" and separator or ""

  return (string.gsub(fmt, "{([a-z-]+)}", function(key)
    if key == "index" then
      return index
    elseif key == "name" then
      return name
    elseif key == "index-and-name" then
      return indexAndName
    elseif key == "value" then
      return value
    elseif key == "separator" then
      return sep
    elseif key == "window-icons" then
      return windowIcons
    end
    return nil
  end))
end

local function render()
  local iconDefault = noctalia.getConfig("icon_default") or "*"
  local separator = noctalia.getConfig("separator") or ": "
  local format = noctalia.getConfig("format") or "| {index-and-name}{separator}{window-icons} |"
  local focusedColor = noctalia.getConfig("focused_color") or "secondary"
  local activeColor = noctalia.getConfig("active_color") or "secondary"
  local occupiedColor = noctalia.getConfig("occupied_color") or "on_surface"
  local emptyColor = noctalia.getConfig("empty_color") or "on_surface_variant"
  local urgentColor = noctalia.getConfig("urgent_color") or "error"
  local gap = noctalia.getConfig("gap") or 0
  local paddingH = noctalia.getConfig("padding_h") or 4

  local icons = normalizeIconMap(noctalia.getConfig("window_icons"))

  -- Sort workspaces by output first, then by their displayed index: the
  -- index is per-output, so a global index-only sort would interleave
  -- duplicate numbers on multi-monitor setups.
  local sorted = {}
  for _, ws in ipairs(workspaces or {}) do
    if ws.output ~= nil then
      table.insert(sorted, ws)
    end
  end
  table.sort(sorted, function(a, b)
    local oa = a.output or ""
    local ob = b.output or ""
    if oa ~= ob then
      return oa < ob
    end
    return (tonumber(a.index) or 0) < (tonumber(b.index) or 0)
  end)

  -- Group normal workspace windows by workspace id. Scratchpad windows are
  -- not part of a workspace's visible app list.
  local byWs = {}
  for _, w in ipairs(windows or {}) do
    local scratch = w.scratchpad
    local inScratchpad = type(scratch) == "string" and scratch ~= ""
    if not inScratchpad and w.workspace ~= nil and w.workspace ~= "" then
      local list = byWs[w.workspace]
      if list == nil then
        list = {}
        byWs[w.workspace] = list
      end
      table.insert(list, w)
    end
  end

  local rows = {}
  for _, ws in ipairs(sorted) do
    local list = byWs[ws.id] or {}
    table.sort(list, cmpWindow)

    local glyphs = {}
    for _, w in ipairs(list) do
      if w.app_id == nil or w.app_id == "" then
        table.insert(glyphs, iconDefault)
      else
        table.insert(glyphs, icons[lower(w.app_id)] or iconDefault)
      end
    end

    local label = formatLabel(format, ws, separator, table.concat(glyphs, " "))

    local color
    if ws.urgent then
      color = urgentColor
    elseif ws.focused then
      color = focusedColor
    elseif ws.active then
      color = activeColor
    elseif #glyphs > 0 then
      color = occupiedColor
    else
      color = emptyColor
    end

    table.insert(rows, ui.row({
      key = "ws-" .. tostring(ws.id),
      paddingH = paddingH,
      align = "center",
      onClick = function()
        focus(ws)
      end,
    }, {
      ui.label({ text = label, color = color }),
    }))
  end

  local container = barWidget.isVertical() and ui.column or ui.row
  barWidget.render(container({ gap = gap, align = "center" }, rows))
end

local function maybeRender()
  if workspaces ~= nil and windows ~= nil then
    render()
  end
end

local function refresh()
  -- Trailing-edge coalescing: only one poll (a pair of `umbriel` queries) runs
  -- at a time; updates arriving meanwhile schedule exactly one follow-up.
  if refreshInFlight then
    refreshPending = true
    return
  end
  refreshInFlight = true

  local remaining = 2
  local function done()
    remaining = remaining - 1
    if remaining > 0 then
      return
    end
    refreshInFlight = false
    if refreshPending then
      refreshPending = false
      refresh()
      return
    end
    maybeRender()
  end

  noctalia.runAsync({ "umbriel", "workspaces", "--json" }, function(res)
    if res.exitCode == 0 then
      local data = noctalia.json.decode(res.stdout)
      if data ~= nil then
        workspaces = data
      end
    end
    done()
  end)
  noctalia.runAsync({ "umbriel", "windows", "--json" }, function(res)
    if res.exitCode == 0 then
      local data = noctalia.json.decode(res.stdout)
      if data ~= nil then
        windows = data
      end
    end
    done()
  end)
end

function update()
  -- Slow fallback poll in case the event stream is unavailable.
  noctalia.setUpdateInterval(noctalia.getConfig("refresh_ms") or 5000)
  -- Watchdog: if callbacks from a previous poll were dropped entirely, do not
  -- stay wedged on refreshInFlight.
  refreshInFlight = false
  refreshPending = false
  refresh()
end

function onScroll(axis, steps)
  if axis ~= "vertical" then
    return
  end
  if steps < 0 then
    noctalia.umbriel.action({ action = "workspace-previous" })
  elseif steps > 0 then
    noctalia.umbriel.action({ action = "workspace-next" })
  end
end

-- Instant updates: Umbriel sends full snapshots for both families after the
-- handshake and whenever they change. "reset" means the connection dropped;
-- discard cached state until the next snapshots arrive.
local subscriptionId = noctalia.compositor.subscribe({
  events = { "workspaces", "windows" },
}, function(event, data)
  if event == "workspaces" then
    workspaces = data
    maybeRender()
  elseif event == "windows" then
    windows = data
    maybeRender()
  elseif event == "reset" then
    workspaces = nil
    windows = nil
  elseif event == "error" then
    noctalia.log("umbriel-workspaces-enhanced: " .. tostring(data))
  end
end)

if subscriptionId == nil then
  noctalia.log("umbriel-workspaces-enhanced: compositor event stream unavailable, using polling")
end
