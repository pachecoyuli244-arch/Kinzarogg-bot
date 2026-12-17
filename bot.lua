--[[
  kinzaroGG · Escáner de bot (loadstring) - Hardened
  Configura BOT_TOKEN, CONTROLLER_URL y CONTROLLER_KEY antes de ejecutarlo.
  No publiques credenciales reales en este archivo.
]]

local CONFIG = {
  BOT_ID         = "bot-01",
  BOT_TOKEN      = "REEMPLAZA_CON_UN_TOKEN_NUEVO",
  CONTROLLER_URL = "https://TU-CONTROLADOR.workers.dev",
  CONTROLLER_KEY = "TU_CONTROLLER_KEY",

  PLACE_ID   = 107778070777162,
  SCRIPT_URL = "https://raw.githubusercontent.com/pachecoyuli244-arch/Kinzarogg-bot/main/bot.lua",

  POLL_MS        = 1500,
  INITIAL_WAIT_S = 1.2,   -- margen tras llegar a un servidor para que carguen objetos/atributos
  SCAN_MS        = 4000,
  MAX_HOPS       = 6,
  REST_S         = 10,

  SERVER_PUSH_MS = 60000,
  SERVER_PAGES   = 3,
}

local Players          = game:GetService("Players")
local TeleportService  = game:GetService("TeleportService")
local HttpService      = game:GetService("HttpService")
local LocalPlayer      = Players.LocalPlayer

local RARITIES  = { Divine = true, Secret = true, Eternal = true }
local MUTATIONS = { "Rainbow", "Golden", "Silver" }

local CATALOG = {
  "Void Crawler", "Cosmic Mantis", "Nebula Serpent", "Astral Behemoth",
  "Fractal Frost", "Razor Fang", "Chronos Warden",
}

local CATALOG_LOOKUP = {}
for _, n in ipairs(CATALOG) do
  CATALOG_LOOKUP[n:lower()] = n
end

-- Entidades que el escáner debe ignorar, independientemente de su rareza.
local IGNORE_NAMES = {
  ["gargola"] = true,
  ["purejellyfish"] = true,
  ["razorg"] = true,
  ["stag"] = true,
  ["canefang"] = true,
  ["nutcrackerconductor"] = true,
  ["mutantshark"] = true,
}

local function normalizeName(name)
  if type(name) ~= "string" then return "" end
  return name:lower():gsub("[^%w]", "")
end

local function isIgnored(name)
  local normalized = normalizeName(name)
  if IGNORE_NAMES[normalized] then return true end
  -- También descarta variantes con prefijos/sufijos, como "Secret Gargola".
  for ignored in pairs(IGNORE_NAMES) do
    if normalized:find(ignored, 1, true) then return true end
  end
  return false
end

-- ═════════════════════════════════════════════════════════════
-- 2. UTILIDADES
-- ═════════════════════════════════════════════════════════════
local function log(msg, data)
  local line = ("[%s][%s] %s"):format(os.date("%H:%M:%S"), CONFIG.BOT_ID, msg)
  if data ~= nil then
    local ok, enc = pcall(function() return HttpService:JSONEncode(data) end)
    if ok then line = line .. " " .. enc end
  end
  print(line)
end

local function sleep(s)
  if s <= 0 then return end
  local deadline = os.clock() + s
  repeat
    task.wait(0.05)
  until os.clock() >= deadline
end

local function httpRequest(method, url, body, headers)
  headers = headers or {}
  headers["content-type"] = "application/json"

  local req = request
    or http_request
    or (syn and syn.request)
    or (http and http.request)
    or (fluxus and fluxus.request)

  if req then
    local res = req({
      Url = url,
      Method = method,
      Headers = headers,
      Body = body,
    })
    return (res and (res.Body or res.body)) or ""
  end

  if method == "GET" then
    return game:HttpGet(url)
  end

  error("Executor sin soporte para peticiones HTTP (falta request/http_request)")
end

local function api(path, payload)
  local base = CONFIG.CONTROLLER_URL:gsub("/+$", "")
  local url = base .. path
  local body = HttpService:JSONEncode(payload or {})

  local raw = httpRequest("POST", url, body, {
    ["x-controller-key"] = CONFIG.CONTROLLER_KEY,
    ["x-bot-token"]      = CONFIG.BOT_TOKEN,
  })

  if type(raw) ~= "string" or raw == "" then
    error("Respuesta vacía del controlador en " .. path)
  end

  local ok, decoded = pcall(function()
    return HttpService:JSONDecode(raw)
  end)

  if not ok or type(decoded) ~= "table" then
    error("Respuesta no JSON en " .. path .. ": " .. tostring(raw):sub(1, 200))
  end

  return decoded
end

-- ── Estado persistente ───────────────────────────────────────
local STATE_FILE = ("kinzaro_bot_%s.json"):format(CONFIG.BOT_ID)

local function loadState()
  local ok, data = pcall(function()
    if isfile and readfile and isfile(STATE_FILE) then
      local raw = readfile(STATE_FILE)
      if raw and raw ~= "" then
        return HttpService:JSONDecode(raw)
      end
    end
    return {}
  end)
  return (ok and type(data) == "table") and data or {}
end

local function saveState(t)
  pcall(function()
    if writefile then
      writefile(STATE_FILE, HttpService:JSONEncode(t))
    end
  end)
end

local function clearState()
  pcall(function()
    if delfile and isfile and isfile(STATE_FILE) then
      delfile(STATE_FILE)
    end
  end)
end

-- ── Teleport ─────────────────────────────────────────────────
local function requeue()
  local q = queue_on_teleport
    or queueonteleport
    or (syn and syn.queue_on_teleport)

  if not q then
    log("AVISO: sin queue_on_teleport; no se reanudará automáticamente tras el teleport")
    return
  end

  if CONFIG.SCRIPT_URL ~= "" then
    local cmd = ("loadstring(game:HttpGet(%q))()"):format(CONFIG.SCRIPT_URL)
    pcall(q, cmd)
  end
end

local function goTo(jobId)
  if not jobId or jobId == "" then
    log("jobId inválido, omitiendo teleport")
    return false
  end

  saveState({ jobId = jobId, at = os.time() })
  requeue()
  log("teletransportando", { jobId = jobId })

  local ok, err = pcall(function()
    TeleportService:TeleportToPlaceInstance(CONFIG.PLACE_ID, jobId, LocalPlayer)
  end)

  if not ok then
    log("fallo el teleport", { error = tostring(err) })
    clearState()
    return false
  end

  return true
end

-- ═════════════════════════════════════════════════════════════
-- 3. EL ESCÁNER
-- ═════════════════════════════════════════════════════════════
local function splitMutation(name)
  if type(name) ~= "string" then return "", "" end
  for _, m in ipairs(MUTATIONS) do
    local prefix = m .. " "
    if name:sub(1, #prefix) == prefix then
      return m, name:sub(#prefix + 1)
    end
    local suffix = " (" .. m .. ")"
    if name:sub(-#suffix) == suffix then
      return m, name:sub(1, #name - #suffix)
    end
  end
  return "", name
end

local function findRate(text)
  if type(text) ~= "string" then return nil end
  return text:match("%$%s*[%d,%.]+%s*[KMBTkmbt]?%s*/%s*s")
end

local function findRarity(text)
  if type(text) ~= "string" then return nil end
  for r in pairs(RARITIES) do
    if text:find(r, 1, true) then
      return r
    end
  end
  return nil
end

local function attr(inst, ...)
  for _, key in ipairs({ ... }) do
    local ok, v = pcall(function() return inst:GetAttribute(key) end)
    if ok and v ~= nil then
      return v
    end
  end
  return nil
end

local function scanByAttributes()
  for _, obj in ipairs(workspace:GetDescendants()) do
    local rarity = attr(obj, "Rarity", "Tier", "RarityName")
    if type(rarity) == "string" and RARITIES[rarity] then
      local rawName = attr(obj, "Name", "EggName", "CreatureName", "DisplayName") or obj.Name
      if type(rawName) == "string" and #rawName > 2 and not isIgnored(rawName) then
        local mut, clean = splitMutation(rawName)
        local rate = attr(obj, "Rate", "Income", "MoneyPerSec", "PerSec")
        local formattedRate = "$0/s"
        if type(rate) == "string" and rate ~= "" then
          formattedRate = rate
        elseif type(rate) == "number" then
          formattedRate = "$" .. tostring(rate) .. "/s"
        end

        return {
          name     = clean,
          rarity   = rarity,
          mutation = attr(obj, "Mutation", "Mut", "Variant") or mut,
          rate     = formattedRate,
          biome    = attr(obj, "Biome", "Zone") or "Unknown",
        }
      end
    end
  end
end

local function scanByStringValues()
  for _, obj in ipairs(workspace:GetDescendants()) do
    if obj:IsA("StringValue") and (obj.Name == "Rarity" or obj.Name == "Tier") then
      if RARITIES[obj.Value] then
        local parent = obj.Parent
        if parent and not isIgnored(parent.Name) then
          local mut, clean = splitMutation(parent.Name)
          local rate = nil
          for _, child in ipairs(parent:GetDescendants()) do
            if child:IsA("StringValue") then
              rate = rate or findRate(child.Value)
            elseif child:IsA("TextLabel") then
              rate = rate or findRate(child.Text)
            end
          end
          return {
            name     = clean,
            rarity   = obj.Value,
            mutation = mut,
            rate     = rate or "$0/s",
            biome    = attr(parent, "Biome", "Zone") or "Unknown",
          }
        end
      end
    end
  end
end

local function scanByText()
  for _, obj in ipairs(workspace:GetDescendants()) do
    if obj:IsA("TextLabel") and type(obj.Text) == "string" and #obj.Text > 2 then
      local rarity = findRarity(obj.Text)
      if rarity then
        local rate = findRate(obj.Text)
        local mut, clean = splitMutation(obj.Text:gsub("%s*%b()", ""))
        clean = clean:gsub("%s*%$.*$", ""):gsub("^%s+", ""):gsub("%s+$", "")
        if #clean > 2 and not isIgnored(clean) then
          return {
            name     = clean,
            rarity   = rarity,
            mutation = mut,
            rate     = rate or "$0/s",
            biome    = "Unknown",
          }
        end
      end
    end
  end
end

-- Solo se usa como respaldo si el objeto está en CATALOG; si no hay rareza explícita,
-- se marca como "CatalogMatch" para que el Worker decida según su lista oficial.
local function scanByCatalog()
  if next(CATALOG_LOOKUP) == nil then return nil end

  for _, obj in ipairs(workspace:GetDescendants()) do
    local mut, clean = splitMutation(obj.Name)
    local hit = CATALOG_LOOKUP[clean:lower()]
    if hit and not isIgnored(hit) then
      local explicitRarity = attr(obj, "Rarity", "Tier", "RarityName")
      return {
        name     = hit,
        rarity   = (type(explicitRarity) == "string" and RARITIES[explicitRarity]) and explicitRarity or "Divine",
        mutation = mut,
        rate     = "$0/s",
        biome    = attr(obj, "Biome", "Zone") or "Unknown",
        fromCatalog = true,
      }
    end
  end
end

local STRATEGIES = {
  scanByAttributes,
  scanByStringValues,
  scanByText,
  scanByCatalog,
}

local function scanServer()
  sleep(CONFIG.INITIAL_WAIT_S)
  local deadline = os.clock() + (CONFIG.SCAN_MS / 1000)

  repeat
    for _, strategy in ipairs(STRATEGIES) do
      local ok, result = pcall(strategy)
      if ok and type(result) == "table" and type(result.name) == "string" and result.name ~= "" then
        if type(result.rarity) == "string" and RARITIES[result.rarity] then
          result.players = #Players:GetPlayers()
          return result
        end
      end
    end
    task.wait(0.5)
  until os.clock() >= deadline

  return nil
end

-- ═════════════════════════════════════════════════════════════
-- 3b. LISTA DE SERVIDORES
-- ═════════════════════════════════════════════════════════════
local function listServers()
  local out = {}
  local seen = {}
  local cursor = ""

  for _ = 1, CONFIG.SERVER_PAGES do
    local cursorParam = (type(cursor) == "string" and cursor ~= "")
      and ("&cursor=" .. HttpService:UrlEncode(cursor))
      or ""

    local url = ("https://games.roblox.com/v1/games/%d/servers/Public?limit=100&sortOrder=Asc%s")
      :format(CONFIG.PLACE_ID, cursorParam)

    local ok, raw = pcall(function()
      return httpRequest("GET", url)
    end)
    if not ok or type(raw) ~= "string" or raw == "" then
      break
    end

    local ok2, data = pcall(function()
      return HttpService:JSONDecode(raw)
    end)
    if not ok2 or type(data) ~= "table" or type(data.data) ~= "table" then
      break
    end

    for _, s in ipairs(data.data) do
      if type(s) == "table" and type(s.id) == "string" and not seen[s.id] then
        seen[s.id] = true
        local playing = tonumber(s.playing) or 0
        local maxPlayers = tonumber(s.maxPlayers) or 0
        out[#out + 1] = {
          jobId      = s.id,
          playing    = playing,
          maxPlayers = maxPlayers,
          biome      = "Unknown",
          isFull     = (maxPlayers > 0 and playing >= maxPlayers),
        }
      end
    end

    cursor = data.nextPageCursor
    if type(cursor) ~= "string" or cursor == "" then
      break
    end
  end

  return out
end

local function pushServers()
  local servers = listServers()
  if #servers == 0 then
    log("la lista de servidores vino vacía o bloqueada")
    return
  end

  local ok, res = pcall(api, "/api/controller/servers", {
    botId   = CONFIG.BOT_ID,
    servers = servers,
  })

  if ok and type(res) == "table" then
    log("servidores enviados", {
      enviados  = #servers,
      added     = res.added,
      queueSize = res.queueSize,
    })
  else
    log("error enviando servidores", { error = tostring(res) })
  end
end

-- ═════════════════════════════════════════════════════════════
-- 4. BUCLE PRINCIPAL
-- ═════════════════════════════════════════════════════════════
if not game:IsLoaded() then
  game.Loaded:Wait()
end

local state = loadState()

if state.jobId and state.jobId == game.JobId then
  log("en el servidor asignado, escaneando", { jobId = game.JobId })

  local det = scanServer()
  if det then
    local ok, err = pcall(api, "/api/bot/detection", {
      botId    = CONFIG.BOT_ID,
      jobId    = game.JobId,
      name     = det.name,
      rarity   = det.rarity,
      mutation = det.mutation or "",
      rate     = det.rate or "$0/s",
      biome    = det.biome or "Unknown",
      players  = det.players or #Players:GetPlayers(),
      label    = "Bot " .. CONFIG.BOT_ID,
    })

    if ok then
      log("detección enviada", det)
    else
      log("error enviando detección", { error = tostring(err) })
    end

    -- Pausa breve después de reportar la detección antes de solicitar otro servidor.
    sleep(2)
  else
    log("nada relevante en este servidor")
  end

  clearState()
  sleep(1)
elseif state.jobId then
  log("asignación pendiente, yendo", { jobId = state.jobId })
  if goTo(state.jobId) then
    return
  end
end

local hops = 0
local lastPush = 0

while true do
  if os.clock() - lastPush >= (CONFIG.SERVER_PUSH_MS / 1000) then
    lastPush = os.clock()
    pcall(pushServers)
  end

  local ok, res = pcall(api, "/api/bot/next", { botId = CONFIG.BOT_ID })

  if not ok or type(res) ~= "table" then
    log("error consultando el controlador", { error = tostring(res) })
    sleep(5)
  elseif res.status == "cooldown" or res.status == "waiting" or type(res.task) ~= "table" then
    local waitMs = tonumber(res.retryAfterMs) or tonumber(res.stageRemainingMs) or CONFIG.POLL_MS
    log("esperando", { stage = res.stage or res.status, ms = waitMs })
    sleep(math.clamp(waitMs / 1000, 0.2, 15))
  else
    local targetJobId = res.task.jobId
    log("servidor asignado", { jobId = targetJobId, biome = res.task.biome })

    if tonumber(res.task.jitterMs) then
      sleep(math.clamp(tonumber(res.task.jitterMs) / 1000, 0, 10))
    end

    if goTo(targetJobId) then
      hops = hops + 1
      if hops >= CONFIG.MAX_HOPS then
        log("descanso tras varios saltos", { hops = hops })
        sleep(CONFIG.REST_S)
        hops = 0
      end
      return
    end
  end
end
