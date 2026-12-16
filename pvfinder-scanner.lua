--[[
  Escáner reactivo con server-hop controlado -> PVFINDER Feed
  - Vigila el servidor actual hasta detectar una rareza objetivo.
  - Al detectar, reporta a https://pvfinder.onrender.com/api/feed y hace server hop seguro.
]]

local CONFIG = {
  PLACE_ID   = 107778070777162,
  SCRIPT_URL = "https://raw.githubusercontent.com/pachecoyuli244-arch/Kinzarogg-bot/main/pvfinder-scanner.lua", -- URL raw para reanudar tras teleport

  -- API de destino
  API = {
    ENABLED   = true,
    FEED_URL  = "https://pvfinder.onrender.com/api/feed",
    API_KEY   = "", -- opcional: si tu endpoint requiere key, ponla aquí
    TIMEOUT_S = 8,
  },

  -- Rarezas que disparan el reporte y el server hop
  TARGET_RARITIES = {
    Divine  = true,
    Secret  = true,
    Eternal = true,
  },

  MUTATIONS = { "Rainbow", "Golden", "Silver" },

  -- Ritmo de escaneo y server hop para evitar límites y bloqueos
  WATCH_INTERVAL_S   = 0.75, -- cada cuánto revisa el servidor actual mientras vigila
  POST_DETECT_WAIT   = 0.4,  -- breve pausa tras detectar antes del primer hop
  HOP_COOLDOWN_S     = 4.5,  -- espera mínima entre saltos de servidor
  HOP_JITTER_S       = 2.0,  -- variación aleatoria extra para no parecer bot automático
  MAX_HOPS_PER_CYCLE = 8,    -- saltos por ráfaga antes de descansar
  CYCLE_REST_S       = 25,   -- descanso entre ráfagas para bajar presión

  SERVER_PAGES = 2, -- páginas públicas de Roblox al buscar servidores alternativos
}

local Players         = game:GetService("Players")
local TeleportService = game:GetService("TeleportService")
local HttpService     = game:GetService("HttpService")
local LocalPlayer     = Players.LocalPlayer

-- ═════════════════════════════════════════════════════════════
-- 1. UTILIDADES Y ENVÍO AL FEED
-- ═════════════════════════════════════════════════════════════
local function log(msg, payload)
  local line = ("[%s] %s"):format(os.date("%H:%M:%S"), msg)
  if payload ~= nil then
    local ok, encoded = pcall(function()
      return HttpService:JSONEncode(payload)
    end)
    if ok then
      line = line .. " " .. encoded
    end
  end
  print(line)
end

local function waitSafe(seconds)
  if not seconds or seconds <= 0 then return end
  local target = os.clock() + seconds
  repeat
    task.wait(0.05)
  until os.clock() >= target
end

local function getHttpFunc()
  return request
    or http_request
    or (syn and syn.request)
    or (http and http.request)
    or (fluxus and fluxus.request)
end

local function postFeed(bodyTable)
  if not CONFIG.API.ENABLED or CONFIG.API.FEED_URL == "" then
    return false, "Feed desactivado o FEED_URL vacío"
  end

  local headers = {
    ["Content-Type"] = "application/json",
  }
  if CONFIG.API.API_KEY ~= "" then
    headers["Authorization"] = "Bearer " .. CONFIG.API.API_KEY
    headers["x-api-key"] = CONFIG.API.API_KEY
  end

  local encodedBody = HttpService:JSONEncode(bodyTable or {})
  local req = getHttpFunc()

  if req then
    local ok, res = pcall(function()
      return req({
        Url = CONFIG.API.FEED_URL,
        Method = "POST",
        Headers = headers,
        Body = encodedBody,
      })
    end)
    if not ok then
      return false, tostring(res)
    end
    if type(res) ~= "table" then
      return false, "Respuesta HTTP inválida del feed"
    end

    local status = tonumber(res.StatusCode or res.Status or res.status_code)
    local raw = (res.Body or res.body or "")

    -- No marcar como enviado si el servidor respondió con error (401, 403, 404, 500, etc.).
    if status and (status < 200 or status >= 300) then
      return false, ("HTTP %d: %s"):format(status, tostring(raw):sub(1, 300))
    end

    if raw == "" then
      return true, { status = status or "accepted" }
    end

    local decOk, decoded = pcall(function()
      return HttpService:JSONDecode(raw)
    end)
    return true, decOk and decoded or raw
  end

  return false, "Executor sin función HTTP compatible (falta request/http_request)"
end

local lastSentSignature = nil

local function sendDetection(det)
  local sig = table.concat({
    tostring(CONFIG.PLACE_ID),
    tostring(game.JobId),
    tostring(det.name),
    tostring(det.rarity),
    tostring(det.mutation or ""),
  }, "|")

  if lastSentSignature == sig then
    log("detección ya enviada en este servidor; omitiendo duplicado", { name = det.name, rarity = det.rarity })
    return
  end

  local payload = {
    placeId  = CONFIG.PLACE_ID,
    jobId    = game.JobId,
    name     = det.name,
    rarity   = det.rarity,
    mutation = det.mutation or "",
    rate     = det.rate or "$0/s",
    biome    = det.biome or "Unknown",
    players  = #Players:GetPlayers(),
    ts       = os.time(),
  }

  local ok, resp = postFeed(payload)
  if ok then
    lastSentSignature = sig
    log("enviado a /api/feed", { name = det.name, rarity = det.rarity, jobId = game.JobId })
  else
    log("error enviando a /api/feed", { reason = tostring(resp) })
  end
end

-- ═════════════════════════════════════════════════════════════
-- 2. DETECTOR DE RAREZAS OBJETIVO
-- ═════════════════════════════════════════════════════════════
local function splitMutation(raw)
  if type(raw) ~= "string" then return "", "" end
  for _, m in ipairs(CONFIG.MUTATIONS) do
    local pfx = m .. " "
    if raw:sub(1, #pfx) == pfx then
      return m, raw:sub(#pfx + 1)
    end
    local sfx = " (" .. m .. ")"
    if raw:sub(-#sfx) == sfx then
      return m, raw:sub(1, #raw - #sfx)
    end
  end
  return "", raw
end

local function findTargetRarity(text)
  if type(text) ~= "string" then return nil end
  for rarity in pairs(CONFIG.TARGET_RARITIES) do
    if text:find(rarity, 1, true) then
      return rarity
    end
  end
  return nil
end

local function findRate(text)
  if type(text) ~= "string" then return nil end
  return text:match("%$%s*[%d,%.]+%s*[KMBTkmbt]?%s*/%s*s")
end

local function readAttr(inst, ...)
  for _, key in ipairs({ ... }) do
    local ok, val = pcall(function()
      return inst:GetAttribute(key)
    end)
    if ok and val ~= nil then
      return val
    end
  end
  return nil
end

local function scanOnce()
  -- 1) Atributos en instancias del workspace
  for _, obj in ipairs(workspace:GetDescendants()) do
    local rarity = readAttr(obj, "Rarity", "Tier", "RarityName")
    if type(rarity) == "string" and CONFIG.TARGET_RARITIES[rarity] then
      local rawName = readAttr(obj, "Name", "EggName", "CreatureName", "DisplayName") or obj.Name
      if type(rawName) == "string" and #rawName > 1 then
        local mut, clean = splitMutation(rawName)
        local rateAttr = readAttr(obj, "Rate", "Income", "MoneyPerSec", "PerSec")
        local rate = "$0/s"
        if type(rateAttr) == "string" and rateAttr ~= "" then
          rate = rateAttr
        elseif type(rateAttr) == "number" then
          rate = "$" .. tostring(rateAttr) .. "/s"
        end
        return {
          name     = clean,
          rarity   = rarity,
          mutation = readAttr(obj, "Mutation", "Mut", "Variant") or mut,
          rate     = rate,
          biome    = readAttr(obj, "Biome", "Zone") or "Unknown",
        }
      end
    end
  end

  -- 2) StringValue llamado Rarity o Tier
  for _, obj in ipairs(workspace:GetDescendants()) do
    if obj:IsA("StringValue") and (obj.Name == "Rarity" or obj.Name == "Tier") then
      if CONFIG.TARGET_RARITIES[obj.Value] and obj.Parent then
        local mut, clean = splitMutation(obj.Parent.Name)
        local rate = nil
        for _, d in ipairs(obj.Parent:GetDescendants()) do
          if d:IsA("StringValue") then
            rate = rate or findRate(d.Value)
          elseif d:IsA("TextLabel") then
            rate = rate or findRate(d.Text)
          end
        end
        return {
          name     = clean,
          rarity   = obj.Value,
          mutation = mut,
          rate     = rate or "$0/s",
          biome    = readAttr(obj.Parent, "Biome", "Zone") or "Unknown",
        }
      end
    end
  end

  -- 3) Etiquetas de texto visibles
  for _, obj in ipairs(workspace:GetDescendants()) do
    if obj:IsA("TextLabel") and type(obj.Text) == "string" and #obj.Text > 1 then
      local rarity = findTargetRarity(obj.Text)
      if rarity then
        local rate = findRate(obj.Text)
        local mut, clean = splitMutation(obj.Text:gsub("%s*%b()", ""))
        clean = clean:gsub("%s*%$.*$", ""):gsub("^%s+", ""):gsub("%s+$", "")
        if #clean > 1 then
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

  return nil
end

-- ═════════════════════════════════════════════════════════════
-- 3. SERVER HOP CONTROLADO (TRAS DETECTAR)
-- ═════════════════════════════════════════════════════════════
local visitedJobs = { [game.JobId] = true }

local function queueSelfOnTeleport()
  local q = queue_on_teleport or queueonteleport or (syn and syn.queue_on_teleport)
  if not q or CONFIG.SCRIPT_URL == "" then return end
  pcall(function()
    q(("loadstring(game:HttpGet(%q))()"):format(CONFIG.SCRIPT_URL))
  end)
end

local function fetchCandidateServerIds()
  local ids = {}
  local cursor = ""

  for _ = 1, CONFIG.SERVER_PAGES do
    local qCursor = cursor ~= "" and ("&cursor=" .. HttpService:UrlEncode(cursor)) or ""
    local url = ("https://games.roblox.com/v1/games/%d/servers/Public?limit=100&sortOrder=Desc%s")
      :format(CONFIG.PLACE_ID, qCursor)

    local ok, raw = pcall(function()
      return game:HttpGet(url)
    end)
    if not ok or type(raw) ~= "string" or raw == "" then
      break
    end

    local okJson, data = pcall(function()
      return HttpService:JSONDecode(raw)
    end)
    if not okJson or type(data) ~= "table" or type(data.data) ~= "table" then
      break
    end

    for _, srv in ipairs(data.data) do
      if type(srv) == "table" and type(srv.id) == "string" then
        local playing = tonumber(srv.playing) or 0
        local maxP = tonumber(srv.maxPlayers) or 0
        local hasSpace = (maxP == 0) or (playing < maxP)
        if hasSpace and not visitedJobs[srv.id] and srv.id ~= game.JobId then
          ids[#ids + 1] = srv.id
        end
      end
    end

    cursor = data.nextPageCursor
    if type(cursor) ~= "string" or cursor == "" then
      break
    end
  end

  return ids
end

local function performSingleHop()
  local candidates = fetchCandidateServerIds()
  if #candidates == 0 then
    log("sin servidores nuevos disponibles; reintentando luego")
    return false
  end

  local chosen = candidates[math.random(1, #candidates)]
  visitedJobs[chosen] = true

  local jitter = math.random() * CONFIG.HOP_JITTER_S
  local totalWait = CONFIG.HOP_COOLDOWN_S + jitter
  log("esperando antes de hop seguro", { targetJobId = chosen, waitS = tonumber(("%.2f"):format(totalWait)) })
  waitSafe(totalWait)

  queueSelfOnTeleport()

  local ok, err = pcall(function()
    TeleportService:TeleportToPlaceInstance(CONFIG.PLACE_ID, chosen, LocalPlayer)
  end)
  if not ok then
    log("error al teletransportar", { error = tostring(err) })
    return false
  end
  return true
end

-- ═════════════════════════════════════════════════════════════
-- 4. FLUJO PRINCIPAL: VIGILAR -> DETECTAR -> SERVER HOP
-- ═════════════════════════════════════════════════════════════
if not game:IsLoaded() then
  game.Loaded:Wait()
end

log("iniciado en modo vigilancia; esperando rareza objetivo")

local detected = nil
while not detected do
  local ok, found = pcall(scanOnce)
  if ok and found then
    detected = found
    break
  end
  waitSafe(CONFIG.WATCH_INTERVAL_S)
end

log("rareza detectada, reportando a pvfinder y activando server hop", detected)
sendDetection(detected)
waitSafe(CONFIG.POST_DETECT_WAIT)

local hopsDone = 0
while true do
  if hopsDone >= CONFIG.MAX_HOPS_PER_CYCLE then
    log("descanso de ciclo para evitar rate limit / ban", { restS = CONFIG.CYCLE_REST_S })
    waitSafe(CONFIG.CYCLE_REST_S)
    hopsDone = 0
  end

  local hopped = performSingleHop()
  hopsDone = hopsDone + 1

  if hopped then
    return
  end

  waitSafe(CONFIG.HOP_COOLDOWN_S)
end
