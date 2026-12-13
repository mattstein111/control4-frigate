--[[
  Frigate NVR Controller Driver for Control4
  Auto-discovery + MQTT detection events + camera lifecycle

  Queries the Frigate REST API to discover cameras, spawns Frigate Camera
  driver instances, subscribes to MQTT for real-time detection/motion/zone
  events, and routes them to the appropriate camera driver for history,
  events, and variables.

  MQTT subscriptions:
    frigate/available              — Frigate online/offline status
    frigate/events                 — full event JSON (for loitering detection)
    frigate/+/person|car|dog|cat   — object count per camera
    frigate/+/motion               — motion ON/OFF per camera
    frigate/<zone>/<object> — zone object counts (same shape as cameras)
    frigate/+/audio/<type>         — audio detection events (explicit whitelist — excludes rms/dBFS telemetry)
    frigate/+/detect/state         — detection enable/disable
    frigate/+/recordings/state     — recording enable/disable

  Orphan adoption:
    On init and via "Adopt Existing Cameras" action, finds frigate-camera
    devices not tracked by this NVR. Sends IDENTIFY_CAMERA; cameras respond
    with ADOPT_RESPONSE containing their camera_name and device_id.

  Persistent storage (survives reboots):
    "managed_cameras" table: { camera_name = { deviceId, proxyId } }
]]

-- Property name constants
local PROP_VERSION     = "Driver Version"
local PROP_HOST        = "Frigate Host"
local PROP_PORT        = "Frigate Port"
local PROP_USER        = "Frigate Username"
local PROP_PASS        = "Frigate Password"
local PROP_MQTT_HOST   = "MQTT Broker"
local PROP_MQTT_PORT   = "MQTT Port"
local PROP_MQTT_USER   = "MQTT Username"
local PROP_MQTT_PASS   = "MQTT Password"
local PROP_SUB         = "Use Sub Streams"
local PROP_STATUS        = "Frigate Status"
local PROP_MQTT_STATUS   = "MQTT Status"
local PROP_FRIGATE_COUNT = "Cameras in Frigate"
local PROP_C4_COUNT      = "Cameras in Control4"
local PROP_MANAGED       = "Managed Cameras"
local PROP_UNMATCHED     = "Unmatched Cameras"
local PROP_LOG_LEVEL   = "Log Level"
local PROP_LOG_MODE    = "Log Mode"
local PROP_AUTO_UPDATE   = "Auto Update"
local PROP_DRIVER_RELEASE = "Driver Release"
local PROP_LATEST        = "Latest Available Version"
local PROP_UPDATE_URL    = "Update Download URL"

-- The camera driver filename (must be loaded on the controller)
local CAMERA_DRIVER   = "frigate-camera.c4z"

-- This driver's own .c4z filename — used by the auto-installer to write
-- the downloaded release into C4Z_ROOT under the right name.
local NVR_DRIVER_FILENAME = "frigate-nvr.c4z"

-- Persist key for anti-loop guard: timestamp of last self-install attempt.
-- If init runs within 5 min of an attempt AND we're still on the same version,
-- skip the auto-update check so a failing install can't loop.
local PERSIST_LAST_INSTALL = "last_install_attempt"

-- Current release tag for this driver build. Bumped per release alongside <version>.
-- Used as the comparison baseline for the update checker.
local DRIVER_RELEASE  = "v1.0.1"

-- GitHub repo for auto-update checks
local UPDATE_REPO     = "mattstein111/control4-frigate"

-- Persistence keys
local PERSIST_CAMERAS = "managed_cameras"

-- MQTT client handle (C4:MQTT API, OS 3.3+)
local mqttClient = nil

-- Track previous object counts to detect new vs update events
local prevCounts = {}  -- { "camera/object" = count }

-- Frigate publishes zone counts on frigate/<zone>/<object>, the same shape
-- as frigate/<camera>/<object>. The topic alone cannot tell them apart, so
-- the zone names are read from the config and the owning camera remembered.
-- Without this a zone looks like a camera that does not exist.
zoneToCamera = {}

-- Forward declaration: the MQTT router refreshes status when Frigate comes
-- back, but checkStatus needs the API helpers and so is defined below it.
-- Without this the call resolves to a global that is never set, and
-- frigate/available = online raises instead of refreshing.
local checkStatus

-- Track camera names seen via MQTT that aren't in managed_cameras
local unmatchedCameras = {}  -- { camera_name = true }

-- Reconnect timer
local MQTT_RECONNECT_TIMER = nil
local MQTT_RECONNECT_INTERVAL = 30  -- seconds

-- Periodic health-check timer (recovers Frigate Status if MQTT availability msg missed)
local HEALTH_CHECK_TIMER = nil
local HEALTH_CHECK_INTERVAL = 60  -- seconds

-- Periodic update-check timer (GitHub releases poll; notification-only, no self-install)
local UPDATE_CHECK_TIMER = nil
local UPDATE_CHECK_INTERVAL = 24 * 60 * 60  -- 24 hours in seconds

-- Log levels
local LOG_FATAL   = 0
local LOG_ERROR   = 1
local LOG_WARNING = 2
local LOG_INFO    = 3
local LOG_DEBUG   = 4
local LOG_TRACE   = 5

------------------------------------------------------------------------
-- Logging
------------------------------------------------------------------------

--- Get the current log level from the property.
local function getLogLevel()
    local val = Properties[PROP_LOG_LEVEL] or "2 - Warning"
    return tonumber(val:match("^(%d+)")) or LOG_WARNING
end

--- Get the current log mode from the property.
local function getLogMode()
    return Properties[PROP_LOG_MODE] or "Off"
end

--- Log a message at the given level.
local function log(level, msg)
    if level > getLogLevel() then return end
    local mode = getLogMode()
    if mode == "Off" then return end

    local prefix = "[Frigate NVR] "
    local fullMsg = prefix .. msg

    if mode == "Print" or mode == "Print and Log" then
        print(fullMsg)
    end
    if mode == "Log" or mode == "Print and Log" then
        C4:ErrorLog(fullMsg)
    end
end

------------------------------------------------------------------------
-- Helpers
------------------------------------------------------------------------

local function getManagedCameras()
    local cameras = C4:PersistGetValue(PERSIST_CAMERAS)
    if type(cameras) ~= "table" then cameras = {} end
    return cameras
end

local function saveManagedCameras(cameras)
    C4:PersistSetValue(PERSIST_CAMERAS, cameras)
    updateManagedDisplay(cameras)
end

function updateManagedDisplay(cameras)
    local count = 0
    local names = {}
    for name, _ in pairs(cameras) do
        count = count + 1
        table.insert(names, name)
    end
    table.sort(names)
    C4:UpdateProperty(PROP_C4_COUNT, tostring(count))
    C4:UpdateProperty(PROP_MANAGED, table.concat(names, ", "))
end

local function friendlyName(camName)
    return camName:gsub("_", " "):gsub("(%a)([%w]*)", function(first, rest)
        return first:upper() .. rest
    end)
end

local function setStatus(msg)
    C4:UpdateProperty(PROP_STATUS, msg)
end

local mqttConnected = false

local function setMQTTStatus(msg)
    C4:UpdateProperty(PROP_MQTT_STATUS, msg)
end

local function apiBaseURL()
    local host = Properties[PROP_HOST] or ""
    local port = Properties[PROP_PORT] or "5000"
    if host == "" then return nil end
    return "http://" .. host .. ":" .. port
end

--- Build HTTP headers for Frigate API requests.
local function apiHeaders()
    local headers = {}
    local user = Properties[PROP_USER] or ""
    local pass = Properties[PROP_PASS] or ""
    if user ~= "" then
        local credentials = C4:Base64Encode(user .. ":" .. pass)
        headers["Authorization"] = "Basic " .. credentials
    end
    return headers
end

--- Find the device ID for a managed camera by name.
local function deviceIdForCamera(camName)
    local managed = getManagedCameras()
    local info = managed[camName]
    if info and info.deviceId and info.deviceId > 0 then
        return info.deviceId
    end
    return nil
end

--- Update the Unmatched Cameras property display.
local function updateUnmatchedDisplay()
    local names = {}
    for name, _ in pairs(unmatchedCameras) do
        table.insert(names, name)
    end
    table.sort(names)
    C4:UpdateProperty(PROP_UNMATCHED, #names > 0 and table.concat(names, ", ") or "")
end

--- Send a command to a camera driver instance.
local function sendToCamera(camName, command, params)
    local devId = deviceIdForCamera(camName)
    if devId then
        -- Clear from unmatched if it was previously unmatched
        if unmatchedCameras[camName] then
            unmatchedCameras[camName] = nil
            updateUnmatchedDisplay()
        end
        C4:SendToDevice(devId, command, params)
        log(LOG_DEBUG, "Sent " .. command .. " to " .. tostring(camName) .. " (device " .. devId .. ")")
    else
        if not unmatchedCameras[camName] then
            unmatchedCameras[camName] = true
            updateUnmatchedDisplay()
            log(LOG_WARNING, "No device ID for camera '" .. tostring(camName) .. "' — events will be dropped until synced")
        end
    end
end

------------------------------------------------------------------------
-- Minimal JSON value extractor
------------------------------------------------------------------------

local function jsonString(json, key)
    local pattern = '"' .. key .. '"%s*:%s*"([^"]*)"'
    return json:match(pattern)
end

local function jsonNumber(json, key)
    local pattern = '"' .. key .. '"%s*:%s*([%d%.%-]+)'
    local val = json:match(pattern)
    return val and tonumber(val) or nil
end

local function jsonBool(json, key)
    local pattern = '"' .. key .. '"%s*:%s*(true)'
    return json:match(pattern) ~= nil
end

--- The balanced {...} object that `key` maps to, or nil.
local function jsonObjectFor(text, key)
    local escaped = key:gsub("(%W)", "%%%1")
    local _, e = text:find('"' .. escaped .. '"%s*:%s*')
    if not e then return nil end
    return text:match("^%b{}", e + 1)
end

--- Top-level keys of a JSON object, in order. Values are skipped by brace
--- and bracket depth, so only the object's own keys are returned.
local function jsonKeysOf(obj)
    if not obj or #obj < 2 then return {} end
    local body, keys = obj:sub(2, -2), {}
    local depth, pos = 0, 1
    while pos <= #body do
        local ch = body:sub(pos, pos)
        if ch == "{" or ch == "[" then
            depth = depth + 1
        elseif ch == "}" or ch == "]" then
            depth = depth - 1
        elseif ch == '"' then
            local keyEnd = body:find('"', pos + 1)
            if not keyEnd then break end
            -- A quoted token is a key only at depth 0 and only when a colon
            -- follows; otherwise it is a string value.
            if depth == 0 and body:match("^%s*:", keyEnd + 1) then
                keys[#keys + 1] = body:sub(pos + 1, keyEnd - 1)
            end
            pos = keyEnd
        end
        pos = pos + 1
    end
    return keys
end

--- Extract a JSON array of strings as a comma-separated list. Not to be
--- confused with jsonStringArray below, which returns a Lua array.
local function jsonStringList(json, key)
    local body = json:match('"' .. key .. '"%s*:%s*%[([^%]]*)%]')
    if not body then return "" end
    local out = {}
    for v in body:gmatch('"([^"]*)"') do out[#out + 1] = v end
    return table.concat(out, ", ")
end

--- Extract a nested JSON object by key, or nil.
local function jsonObject(json, key)
    return json:match('"' .. key .. '"%s*:%s*(%b{})')
end

--- Extract the `after` object from a frigate/events payload.
--- Event payloads carry both `before` and `after`; fields that change as the
--- event matures (notably has_snapshot) must be read from `after`. The plain
--- json* helpers match the FIRST occurrence, which falls inside `before`.
local function jsonAfterObject(json)
    return json:match('"after"%s*:%s*(%b{})')
end

--- Extract a JSON string array like "listen":["a","b"] into a Lua array.
local function jsonStringArray(json, key)
    local body = json:match('"' .. key .. '"%s*:%s*%[([^%]]*)%]')
    if not body then return nil end
    local out = {}
    for v in body:gmatch('"([^"]+)"') do out[#out + 1] = v end
    return out
end

--- Parse the detection labels Frigate is configured to produce.
--- Returns objectUnion, audioUnion, perCamera — unions are sorted arrays;
--- perCamera maps camera name to { objects = {...}, audio = {...} }.
--- Returns nil if the payload has no parseable cameras block (#28, #29).
function parseDetectionLabels(payload)
    if type(payload) ~= "string" or payload == "" then return nil end

    local camerasBlock = payload:match('"cameras"%s*:%s*(%b{})')
    if not camerasBlock then return nil end

    local objSet, audSet, perCamera = {}, {}, {}

    for camName, camBody in camerasBlock:gmatch('"([%w_%-]+)"%s*:%s*(%b{})') do
        local objBlock = camBody:match('"objects"%s*:%s*(%b{})')
        local audBlock = camBody:match('"audio"%s*:%s*(%b{})')
        local objs = objBlock and jsonStringArray(objBlock, "track") or {}
        local auds = audBlock and jsonStringArray(audBlock, "listen") or {}

        for _, l in ipairs(objs) do objSet[l] = true end
        for _, l in ipairs(auds) do audSet[l] = true end
        perCamera[camName] = { objects = objs, audio = auds }
    end

    local function sortedKeys(set)
        local out = {}
        for k in pairs(set) do out[#out + 1] = k end
        table.sort(out)
        return out
    end

    for _, info in pairs(perCamera) do
        table.sort(info.objects)
        table.sort(info.audio)
    end

    return sortedKeys(objSet), sortedKeys(audSet), perCamera
end

------------------------------------------------------------------------
-- MQTT Client (C4:MQTT API — OS 3.3+)
------------------------------------------------------------------------

-- Audio telemetry that must never be subscribed to: Frigate publishes these
-- ~1/second per camera and they would flood Last Event (issue #23).
local AUDIO_TELEMETRY = { rms = true, dBFS = true, state = true }

-- Fallback label sets, used when the Frigate config cannot be read. This is
-- the widest safe set for that failure case — we have no idea what the
-- system actually detects, so err toward over-subscribing rather than
-- silently dropping detections (the bug this change exists to fix). Do not
-- narrow these; they mirror the canonical labels the camera driver maps.
-- The four legacy labels (glass_breaking, siren, car_horn, music) are
-- deliberately excluded — Frigate's /api/labels shows it has never emitted
-- them.
local FALLBACK_OBJECT_LABELS = { "person", "car", "dog", "cat", "package" }
local FALLBACK_AUDIO_LABELS  = { "speech", "bark", "scream", "yell", "fire_alarm",
                                 "glass", "shatter", "car_alarm" }

--- Test accessor: expose the fallback label sets without making them global state.
function getFallbackLabels()
    return FALLBACK_OBJECT_LABELS, FALLBACK_AUDIO_LABELS
end

RESOLVED_OBJECT_LABELS = FALLBACK_OBJECT_LABELS
RESOLVED_AUDIO_LABELS  = FALLBACK_AUDIO_LABELS

-- Derived from RESOLVED_AUDIO_LABELS by setResolvedLabels(); never edited
-- directly, so it cannot drift from the subscription list.
AUDIO_DETECTION_TYPES = {}

-- Forward declaration — subscribeFrigateTopics is defined later in this
-- file (it needs mqttClient, which is declared even earlier), but
-- setResolvedLabels below must call it to re-subscribe when the resolved
-- label set changes after MQTT is already connected. Without this, a
-- Discover Cameras that picks up a new label never reaches the broker
-- subscription list until an unrelated MQTT reconnect (final-fix Finding A).
local subscribeFrigateTopics

--- Join a label list into a sorted, comma-joined string for cheap
--- before/after comparison — good enough to detect "did the resolved set
--- actually change" without needing a deep table diff.
local function sortedJoin(list)
    local copy = {}
    for i, v in ipairs(list) do copy[i] = v end
    table.sort(copy)
    return table.concat(copy, ",")
end

--- Assign the resolved label sets and rebuild the derived whitelist.
--- Re-subscribes to MQTT when the resolved set actually changed and a
--- connected client exists, so the broker subscription list can never drift
--- from the whitelist this function also maintains (final-fix Finding A).
function setResolvedLabels(objectLabels, audioLabels)
    local prevObj, prevAud = RESOLVED_OBJECT_LABELS, RESOLVED_AUDIO_LABELS
    if objectLabels and #objectLabels > 0 then RESOLVED_OBJECT_LABELS = objectLabels end
    if audioLabels  and #audioLabels  > 0 then RESOLVED_AUDIO_LABELS  = audioLabels  end
    AUDIO_DETECTION_TYPES = {}
    for _, l in ipairs(RESOLVED_AUDIO_LABELS) do
        if not AUDIO_TELEMETRY[l] then AUDIO_DETECTION_TYPES[l] = true end
    end

    local changed = sortedJoin(RESOLVED_OBJECT_LABELS) ~= sortedJoin(prevObj)
        or sortedJoin(RESOLVED_AUDIO_LABELS) ~= sortedJoin(prevAud)

    if changed and mqttClient and mqttConnected then
        subscribeFrigateTopics()
    end
end
setResolvedLabels(FALLBACK_OBJECT_LABELS, FALLBACK_AUDIO_LABELS)

-- Per-camera resolved labels, populated during discovery. Keyed by camera name.
RESOLVED_PER_CAMERA = {}

--- Build the full MQTT topic list for the given resolved labels.
function buildSubscriptionTopics(objectLabels, audioLabels)
    local topics = {
        "frigate/available",
        "frigate/events",
        "frigate/+/motion",
        -- Review segments: one per incident, with a GenAI summary attached in
        -- a later message when review summaries are configured.
        "frigate/reviews",
        -- GenAI object descriptions, delivered well after the detection.
        "frigate/tracked_object_update",
        "frigate/+/detect/state",
        "frigate/+/recordings/state",
        -- State classification models: frigate/<camera>/classification/<model>
        "frigate/+/classification/+",
    }
    for _, l in ipairs(objectLabels or {}) do
        -- Object counts. Zone counts arrive on frigate/<zone>/<object> too, so
        -- this one subscription covers both. There is no
        -- frigate/<camera>/<zone>/<object> topic; subscribing to it matched
        -- nothing, which is why zone events never fired.
        topics[#topics + 1] = "frigate/+/" .. l
    end
    for _, l in ipairs(audioLabels or {}) do
        if not AUDIO_TELEMETRY[l] then
            topics[#topics + 1] = "frigate/+/audio/" .. l
        end
    end
    return topics
end

--- Subscribe to all Frigate MQTT topics.
function subscribeFrigateTopics()
    if not mqttClient then return end

    local topics = buildSubscriptionTopics(RESOLVED_OBJECT_LABELS, RESOLVED_AUDIO_LABELS)

    for _, topic in ipairs(topics) do
        mqttClient:Subscribe(topic, 1)
        log(LOG_DEBUG, "Subscribed to: " .. topic)
    end

    log(LOG_INFO, "Subscribed to all Frigate MQTT topics")
    log(LOG_INFO, "Subscribed to objects: " .. table.concat(RESOLVED_OBJECT_LABELS, ", ")
        .. " | audio: " .. table.concat(RESOLVED_AUDIO_LABELS, ", "))
end

--- Parse MQTT topic into segments.
local function splitTopic(topic)
    local segments = {}
    for seg in topic:gmatch("[^/]+") do
        table.insert(segments, seg)
    end
    return segments
end

--- Handle the full event JSON from frigate/events topic.
function handleEventJSON(payload)
    if not payload or payload == "" then return end

    local camera = jsonString(payload, "camera")
    local label = jsonString(payload, "label")
    local loitering = jsonBool(payload, "loitering")

    if not camera then
        log(LOG_DEBUG, "Event JSON missing 'camera' field — discarding")
        return
    end

    local zonesStr = payload:match('"current_zones"%s*:%s*%[([^%]]*)%]')
    local zones = {}
    if zonesStr then
        for zone in zonesStr:gmatch('"([^"]+)"') do
            table.insert(zones, zone)
        end
    end

    -- Forward the Frigate event id so the camera driver can attach this
    -- event's snapshot to push notifications (#25).
    local eventId = jsonString(payload, "id")
    if eventId then
        local after = jsonAfterObject(payload)
        local hasSnapshot = after and jsonBool(after, "has_snapshot") or false
        sendToCamera(camera, "FRIGATE_EVENT", {
            event_id     = eventId,
            has_snapshot = hasSnapshot,
            label        = label or "object",
        })
        log(LOG_TRACE, "Event " .. eventId .. " on " .. camera
            .. " (snapshot=" .. tostring(hasSnapshot) .. ")")
    end

    if loitering and #zones > 0 then
        for _, zone in ipairs(zones) do
            sendToCamera(camera, "FRIGATE_LOITERING", {
                zone = zone,
                object_type = label or "object"
            })
            log(LOG_DEBUG, "Loitering: " .. (label or "object") .. " in " .. zone .. " on " .. camera)
        end
    end
end

--- Forward one review object to the camera it belongs to.
--- `obj` is a review segment: the `after` of an MQTT message, or a row from
--- /api/review, which returns the same shape.
function forwardReview(obj, msgType, isReplay)
    local camera = jsonString(obj, "camera")
    if not camera then
        log(LOG_DEBUG, "Review has no 'camera' — discarding")
        return false
    end

    local data     = jsonObject(obj, "data") or "{}"
    local metadata = jsonObject(data, "metadata")

    sendToCamera(camera, "FRIGATE_REVIEW", {
        id          = jsonString(obj, "id") or "",
        review_type = msgType,
        -- A replayed incident already happened; the child writes it to the
        -- Timeline, which is timestamped, and not to the history, which is not.
        replay      = isReplay and "true" or "false",
        severity    = jsonString(obj, "severity") or "",
        start_time  = jsonNumber(obj, "start_time") or 0,
        end_time    = jsonNumber(obj, "end_time") or 0,
        objects     = jsonStringList(data, "objects"),
        sub_labels  = jsonStringList(data, "sub_labels"),
        zones       = jsonStringList(data, "zones"),
        -- The tracked objects this incident was built from; the first one's
        -- snapshot is the picture for the incident.
        detections  = jsonStringList(data, "detections"),
        -- Present only once the GenAI summary has been generated.
        title        = metadata and (jsonString(metadata, "title") or "") or "",
        summary      = metadata and (jsonString(metadata, "shortSummary") or "") or "",
        threat_level = metadata and (jsonNumber(metadata, "potential_threat_level") or 0) or 0,
    })
    return true
end

--- Handle a review segment from frigate/reviews.
---
--- Frigate publishes `new`, then `update`s, then `end` for each segment, and
--- a further `genai` message carrying the summary when review summaries are
--- configured. Only the terminal ones are forwarded: a review is one incident,
--- and the camera driver decides how long to wait for the summary before
--- settling for the object list.
function handleReviewJSON(payload)
    if not payload or payload == "" then return end

    local msgType = jsonString(payload, "type") or ""
    if msgType ~= "end" and msgType ~= "genai" then return end

    local after = payload:match('"after"%s*:%s*(%b{})')
    if not after then
        log(LOG_DEBUG, "Review payload has no 'after' object — discarding")
        return
    end
    forwardReview(after, msgType)
end

--- Handle a GenAI object description from frigate/tracked_object_update.
--- Arrives long after the detection it describes, so it is forwarded as its
--- own event rather than being folded into the original detection.
function handleObjectDescription(payload)
    if not payload or payload == "" then return end
    if (jsonString(payload, "type") or "") ~= "description" then return end

    local camera      = jsonString(payload, "camera")
    local description = jsonString(payload, "description")
    if not camera or not description or description == "" then return end

    sendToCamera(camera, "FRIGATE_OBJECT_DESCRIPTION", {
        id          = jsonString(payload, "id") or "",
        description = description,
    })
end

--- Send recent review items to the camera children, for the Timeline.
---
--- The Timeline is a record of what has already happened, and SetPastEvent
--- stamps each entry with the review's own start time, so there is nothing
--- odd about filling it from history. Without this, a freshly installed
--- driver shows an empty Timeline until new activity happens, while Frigate
--- already holds weeks of it.
---
--- Not done automatically at startup: that would replay the same incidents
--- on every driver reload. The children deduplicate by review id, so running
--- it twice in a session is harmless.
function replayReviews(limit)
    limit = tonumber(limit) or 50
    if limit < 1 then limit = 1 end
    if limit > 200 then limit = 200 end

    local base = apiBaseURL()
    if not base then
        log(LOG_WARNING, "Cannot replay reviews — set Frigate Host first")
        return
    end

    local url = base .. "/api/review?limit=" .. limit
    C4:urlGet(url, apiHeaders(), false, function(ticket, data, code, headers, err)
        if code ~= 200 or not data or data == "" then
            log(LOG_WARNING, "Replay failed: HTTP " .. tostring(code)
                .. " " .. tostring(err))
            return
        end

        -- Oldest first, so the Timeline is written in the order things
        -- happened rather than newest-first as the API returns them.
        local rows = {}
        for obj in data:gmatch("%b{}") do rows[#rows + 1] = obj end

        local sentCount = 0
        for i = #rows, 1, -1 do
            -- genai, not end: these are finished, so there is no summary
            -- still to wait for. Whatever metadata they have is final.
            if forwardReview(rows[i], "genai", true) then
                sentCount = sentCount + 1
            end
        end
        log(LOG_INFO, "Replayed " .. sentCount .. " of " .. #rows
            .. " review item(s) to the Timeline")
    end)
end

--- State classification models and the cameras each runs on, from
--- classification.custom.<model>.state_config.cameras in Frigate's config.
--- Returns { { model = name, cameras = { cam, ... } }, ... }.
function classificationModelsFrom(configJson)
    -- "classification" may appear elsewhere in the config, so use the
    -- occurrence whose object holds "custom".
    local custom
    local from = 1
    while true do
        local _, e = configJson:find('"classification"%s*:%s*', from)
        if not e then break end
        local obj = configJson:match("^%b{}", e + 1)
        custom = obj and jsonObjectFor(obj, "custom")
        if custom then break end
        from = e + 1
    end
    if not custom then return {} end

    local models = {}
    for _, model in ipairs(jsonKeysOf(custom)) do
        local cams = jsonKeysOf(jsonObjectFor(jsonObjectFor(jsonObjectFor(custom, model) or "",
                                                            "state_config") or "", "cameras"))
        if #cams > 0 then
            models[#models + 1] = { model = model, cameras = cams }
        end
    end
    return models
end

--- Tell each camera driver about its state models and their classes. The
--- classes are the model's dataset folders, from
--- /api/classification/<model>/dataset.
function sendClassificationModels(configJson)
    local base = apiBaseURL()
    if not base then return end
    for _, m in ipairs(classificationModelsFrom(configJson)) do
        C4:urlGet(base .. "/api/classification/" .. m.model .. "/dataset", apiHeaders(), false,
            function(ticketId, strData, responseCode, tHeaders, strError)
                local states = {}
                if responseCode == 200 and strData then
                    states = jsonKeysOf(jsonObjectFor(strData, "categories"))
                else
                    log(LOG_WARNING, "Could not read classes for model " .. m.model
                        .. ": HTTP " .. tostring(responseCode))
                end
                for _, cam in ipairs(m.cameras) do
                    -- Only cameras with a driver; this is not an MQTT topic,
                    -- so a camera without one is not "unmatched".
                    if deviceIdForCamera(cam) then
                        sendToCamera(cam, "FRIGATE_CLASSIFICATION_MODEL", {
                            model = m.model, states = table.concat(states, ","),
                        })
                    end
                end
                log(LOG_INFO, "Classification model " .. m.model .. ": "
                    .. (#states > 0 and table.concat(states, ", ") or "no classes")
                    .. " on " .. table.concat(m.cameras, ", "))
            end)
    end
end

--- Map each configured zone to the camera that owns it.
--- Zones live at cameras.<camera>.zones.<zone> in Frigate's config.
function buildZoneMap(configJson, cameraNames)
    local camerasObj = jsonObjectFor(configJson, "cameras")
    if not camerasObj then return end

    local map, count = {}, 0
    for _, cam in ipairs(cameraNames or {}) do
        local camObj = jsonObjectFor(camerasObj, cam)
        if camObj then
            for _, zone in ipairs(jsonKeysOf(jsonObjectFor(camObj, "zones"))) do
                -- A zone name shared by two cameras is ambiguous on the wire,
                -- because the topic names only the zone. First camera wins and
                -- the clash is logged rather than silently resolved.
                if map[zone] and map[zone] ~= cam then
                    log(LOG_WARNING, "Zone '" .. zone .. "' is on both "
                        .. map[zone] .. " and " .. cam
                        .. " — its events will be attributed to " .. map[zone])
                else
                    map[zone] = cam
                    count = count + 1
                end
            end
        end
    end

    zoneToCamera = map

    -- MQTT connects before this fetch returns, and Frigate's zone counts are
    -- retained, so zones usually arrive first and are recorded as unmatched
    -- cameras. Nothing would ever clear them: unmatched entries are only
    -- cleared when a name resolves to a camera device, which a zone never
    -- does. Drop them here, now that they are known to be zones.
    local cleared = false
    for zone in pairs(map) do
        if unmatchedCameras[zone] then
            unmatchedCameras[zone] = nil
            cleared = true
            log(LOG_INFO, "'" .. zone .. "' is a zone, not an unmatched camera")
        end
    end
    if cleared then updateUnmatchedDisplay() end

    log(LOG_INFO, "Mapped " .. count .. " zone(s) to their cameras")
end

--- Main MQTT message handler. Routes messages to camera drivers.
local function onMQTTMessage(obj, msgId, topic, payload, qos, retain)
    log(LOG_TRACE, "MQTT msg: " .. topic .. " = " .. tostring(payload))

    local segments = splitTopic(topic)
    if #segments < 2 or segments[1] ~= "frigate" then return end

    -- frigate/available — Frigate process health (don't overwrite API status)
    if segments[2] == "available" then
        local online = (payload == "online")
        local managed = getManagedCameras()
        for camName, _ in pairs(managed) do
            sendToCamera(camName, "FRIGATE_HEALTH", { online = online })
        end
        if online then
            -- Frigate came back — refresh status via REST to get version info
            checkStatus()
        else
            setStatus("Frigate unavailable (MQTT)")
        end
        log(LOG_INFO, "Frigate available: " .. tostring(payload))
        return
    end

    -- frigate/events
    if segments[2] == "events" then
        handleEventJSON(payload)
        return
    end

    -- frigate/reviews — one message per incident, not per object transition
    if segments[2] == "reviews" then
        handleReviewJSON(payload)
        return
    end

    -- frigate/tracked_object_update — GenAI object descriptions
    if segments[2] == "tracked_object_update" then
        handleObjectDescription(payload)
        return
    end

    local camName = segments[2]

    -- frigate/<zone>/<object> is indistinguishable from frigate/<camera>/<object>
    -- by shape alone, so the configured zone names decide. A name that is both
    -- a camera and a zone is treated as the camera, which is what the rest of
    -- the driver assumes.
    local zoneOwner = zoneToCamera[camName]
    if zoneOwner and not getManagedCameras()[camName] then
        if #segments == 3 then
            local objType = segments[3]
            local tracked = false
            for _, l in ipairs(RESOLVED_OBJECT_LABELS) do
                if l == objType then tracked = true break end
            end
            if tracked then
                sendToCamera(zoneOwner, "FRIGATE_ZONE", {
                    zone = camName, object_type = objType,
                    count = tonumber(payload) or 0,
                })
                log(LOG_DEBUG, "Zone " .. camName .. "/" .. objType
                    .. " = " .. tostring(payload) .. " on " .. zoneOwner)
            end
        end
        -- frigate/<zone>/<object>/active and anything else under a zone is
        -- not acted on, but it is a zone topic, so it must not fall through
        -- and be reported as an unmatched camera.
        return
    end

    -- frigate/<camera>/classification/<model> = <state>. Checked before the
    -- detect/recordings state topics, so a model named "state" is not lost.
    if #segments == 4 and segments[3] == "classification" then
        sendToCamera(camName, "FRIGATE_CLASSIFICATION", {
            model = segments[4], state = tostring(payload or ""),
        })
        log(LOG_DEBUG, "Classification " .. segments[4] .. " = "
            .. tostring(payload) .. " on " .. camName)
        return
    end

    -- frigate/<camera>/detect/state or frigate/<camera>/recordings/state
    if #segments == 4 and segments[4] == "state" then
        local setting = segments[3]
        if setting == "detect" or setting == "recordings" then
            local enabled = (payload == "ON")
            sendToCamera(camName, "FRIGATE_STATE", { setting = setting, enabled = enabled })
            log(LOG_DEBUG, setting .. " " .. (enabled and "ON" or "OFF") .. " on " .. camName)
        end
        return
    end

    -- frigate/<camera>/audio/<type> (audio detection events)
    -- Whitelist detection types; Frigate also publishes rms/dBFS telemetry on this tree
    -- that would otherwise flood Last Event with bogus "Audio: Rms" entries.
    if #segments == 4 and segments[3] == "audio" and segments[4] ~= "state" then
        local audioType = segments[4]
        if not AUDIO_DETECTION_TYPES[audioType] then
            return
        end
        local val = tonumber(payload) or 0
        if val > 0 then
            sendToCamera(camName, "FRIGATE_AUDIO", { audio_type = audioType })
            log(LOG_TRACE, "Audio: " .. audioType .. " on " .. camName)
        end
        return
    end

    -- frigate/<camera>/motion
    if #segments == 3 and segments[3] == "motion" then
        local active = (payload == "ON")
        sendToCamera(camName, "FRIGATE_MOTION", { active = active })
        log(LOG_DEBUG, "Motion " .. (active and "ON" or "OFF") .. " on " .. camName)
        return
    end

    -- frigate/<camera>/<object>
    if #segments == 3 then
        local objType = segments[3]
        local tracked = false
        for _, l in ipairs(RESOLVED_OBJECT_LABELS) do
            if l == objType then tracked = true break end
        end
        if tracked then
            local count = tonumber(payload) or 0
            local key = camName .. "/" .. objType
            local prevCount = prevCounts[key] or 0

            local eventType = "update"
            if prevCount == 0 and count > 0 then
                eventType = "new"
            elseif count == 0 and prevCount > 0 then
                eventType = "end"
            end
            prevCounts[key] = count

            sendToCamera(camName, "FRIGATE_DETECTION", {
                object_type = objType,
                count = count,
                event_type = eventType
            })
            log(LOG_DEBUG, objType .. " " .. eventType .. " (" .. count .. ") on " .. camName)
        end
        return
    end

    -- frigate/<camera>/<zone>/<object>
    if #segments == 4 then
        local zone = segments[3]
        local objType = segments[4]
        local tracked = false
        for _, l in ipairs(RESOLVED_OBJECT_LABELS) do
            if l == objType then tracked = true break end
        end
        if tracked then
            local count = tonumber(payload) or 0
            local zoneKey = camName .. "/" .. zone .. "/" .. objType
            local prevCount = prevCounts[zoneKey] or 0
            prevCounts[zoneKey] = count

            sendToCamera(camName, "FRIGATE_ZONE", {
                zone = zone,
                object_type = objType,
                count = count
            })
            log(LOG_DEBUG, objType .. " in zone " .. zone .. " (" .. count .. ") on " .. camName)
        end
        return
    end
end

-- Test seam: a zone wrongly listed as a camera is the visible symptom, so
-- the suite asserts on the list itself.
function unmatchedForTest() return unmatchedCameras end

-- Test seam: the zone/camera ambiguity lives in the routing itself, so the
-- suite drives whole topics through it rather than the handlers beneath.
function onMQTTMessageForTest(topic, payload)
    return onMQTTMessage(nil, 0, topic, payload, 0, false)
end

--- Connect (or reconnect) the MQTT client using C4:MQTT() API.
local function connectMQTT()
    -- Disconnect existing client if any
    if mqttClient then
        mqttClient:Disconnect()
        mqttClient = nil
        mqttConnected = false
    end

    local mqttHost = Properties[PROP_MQTT_HOST] or ""
    local mqttPort = tonumber(Properties[PROP_MQTT_PORT]) or 1883

    if mqttHost == "" then
        setMQTTStatus("Not Configured — set MQTT Broker")
        return
    end

    setMQTTStatus("Connecting...")
    log(LOG_INFO, "Connecting to MQTT at " .. mqttHost .. ":" .. mqttPort)

    -- Create MQTT client using C4:MQTT() API (OS 3.3+)
    local clientId = "control4-frigate-" .. tostring(C4:GetDeviceID())

    local ok, client = pcall(function()
        return C4:MQTT(clientId)
    end)

    if not ok or not client then
        setMQTTStatus("Error: C4:MQTT() not available")
        log(LOG_ERROR, "C4:MQTT() failed — OS 3.3+ required. Error: " .. tostring(client))
        return
    end

    mqttClient = client

    -- Set credentials if configured
    local mqttUser = Properties[PROP_MQTT_USER] or ""
    local mqttPass = Properties[PROP_MQTT_PASS] or ""
    if mqttUser ~= "" then
        mqttClient:SetUsernameAndPassword(mqttUser, mqttPass or "")
    end

    -- Set callbacks using C4:MQTT() API style
    mqttClient:OnConnect(function(obj, reasonCode, flags, message)
        if reasonCode == 0 then
            mqttConnected = true
            setMQTTStatus("Connected")
            log(LOG_INFO, "MQTT connected")

            if MQTT_RECONNECT_TIMER then
                C4:KillTimer(MQTT_RECONNECT_TIMER)
                MQTT_RECONNECT_TIMER = nil
            end

            subscribeFrigateTopics()
        else
            local reason = ""
            if mqttClient and mqttClient.ReasonCodeToString then
                reason = mqttClient:ReasonCodeToString(reasonCode) or tostring(reasonCode)
            else
                reason = tostring(reasonCode)
            end
            setMQTTStatus("Connect failed: " .. reason)
            log(LOG_ERROR, "MQTT connect failed: " .. reason)
            -- Schedule retry on connect failure (not just disconnect)
            if not MQTT_RECONNECT_TIMER then
                MQTT_RECONNECT_TIMER = C4:AddTimer(MQTT_RECONNECT_INTERVAL, "SECONDS", false)
                log(LOG_INFO, "Scheduled MQTT reconnect in " .. MQTT_RECONNECT_INTERVAL .. "s")
            end
        end
    end)

    mqttClient:OnDisconnect(function(obj, reasonCode)
        mqttConnected = false
        setMQTTStatus("Disconnected")
        log(LOG_WARNING, "MQTT disconnected (reason: " .. tostring(reasonCode) .. ")")

        if not MQTT_RECONNECT_TIMER then
            MQTT_RECONNECT_TIMER = C4:AddTimer(MQTT_RECONNECT_INTERVAL, "SECONDS", false)
            log(LOG_INFO, "Scheduled MQTT reconnect in " .. MQTT_RECONNECT_INTERVAL .. "s")
        end
    end)

    mqttClient:OnMessage(onMQTTMessage)

    -- Connect
    mqttClient:Connect(mqttHost, mqttPort, 60)
    log(LOG_DEBUG, "MQTT Connect() called")
end

------------------------------------------------------------------------
-- Frigate API
------------------------------------------------------------------------

local function fetchCameras(callback)
    local base = apiBaseURL()
    if not base then
        setStatus("Not Configured — set Frigate Host")
        if callback then callback(false, {}) end
        return
    end
    local url = base .. "/api/config"

    C4:urlGet(url, apiHeaders(), false, function(ticketId, strData, responseCode, tHeaders, strError)
        if responseCode ~= 200 or (strError and strError ~= "") then
            setStatus("API Error: " .. ((strError and strError ~= "") and strError or ("HTTP " .. tostring(responseCode))))
            if callback then callback(false, {}) end
            return
        end

        local objU, audU, perCam = parseDetectionLabels(strData)
        if objU then
            setResolvedLabels(objU, audU)
            RESOLVED_PER_CAMERA = perCam or {}
        else
            log(LOG_WARNING, "Could not read detection labels from Frigate config — "
                .. "falling back to the built-in label list; some detections may not reach Control4")
        end

        local cameraNames = {}
        local camerasBlock = strData:match('"cameras"%s*:%s*{(.+)')
        if camerasBlock then
            local depth = 0
            local pos = 1
            while pos <= #camerasBlock do
                local ch = camerasBlock:sub(pos, pos)
                if ch == "{" then
                    depth = depth + 1
                elseif ch == "}" then
                    if depth == 0 then break end
                    depth = depth - 1
                elseif ch == '"' and depth == 0 then
                    local keyEnd = camerasBlock:find('"', pos + 1)
                    if keyEnd then
                        local key = camerasBlock:sub(pos + 1, keyEnd - 1)
                        table.insert(cameraNames, key)
                        pos = keyEnd
                    end
                end
                pos = pos + 1
            end
        end

        -- Zone names, so a frigate/<zone>/<object> message can be told from
        -- a camera's and routed to the camera the zone belongs to.
        buildZoneMap(strData, cameraNames)

        -- State classification models, so each camera can offer a model's
        -- classes in programming before the model first reports.
        sendClassificationModels(strData)

        -- Update Frigate camera count
        C4:UpdateProperty(PROP_FRIGATE_COUNT, tostring(#cameraNames))

        if #cameraNames == 0 then
            log(LOG_WARNING, "API returned config but no cameras found")
            if callback then callback(true, cameraNames, {}) end
            return
        end

        log(LOG_INFO, "Found " .. #cameraNames .. " cameras in Frigate")

        -- Query go2rtc runtime API to detect which cameras have sub-streams
        local host = Properties[PROP_HOST] or ""
        local go2rtcURL = "http://" .. host .. ":1984/api/streams"

        C4:urlGet(go2rtcURL, {}, false, function(t2, go2rtcData, rc2, h2, err2)
            local hasSubStream = {}
            if rc2 == 200 and go2rtcData and go2rtcData ~= "" then
                for _, camName in ipairs(cameraNames) do
                    if go2rtcData:find('"' .. camName .. '_sub"') then
                        hasSubStream[camName] = true
                    else
                        hasSubStream[camName] = false
                        log(LOG_INFO, camName .. " has no sub-stream — will use main stream")
                    end
                end
            else
                log(LOG_WARNING, "Could not query go2rtc API — defaulting all to sub-stream")
                for _, camName in ipairs(cameraNames) do
                    hasSubStream[camName] = true
                end
            end

            if callback then callback(true, cameraNames, hasSubStream) end
        end)
    end)
end

--- Auto-populate MQTT broker from Frigate's config if not already set.
local function autoPopulateMQTT()
    local mqttHost = Properties[PROP_MQTT_HOST] or ""
    if mqttHost ~= "" then return end  -- already configured

    local base = apiBaseURL()
    if not base then return end

    local url = base .. "/api/config"
    C4:urlGet(url, apiHeaders(), false, function(ticketId, strData, responseCode, tHeaders, strError)
        if responseCode ~= 200 or not strData then
            log(LOG_WARNING, "Failed to auto-populate MQTT broker: HTTP " .. tostring(responseCode))
            return
        end

        local host = jsonString(strData, "host")
        local port = jsonNumber(strData, "port")

        -- The "host" key appears in multiple sections — find the one under "mqtt"
        local mqttBlock = strData:match('"mqtt"%s*:%s*({.-})')
        if mqttBlock then
            host = jsonString(mqttBlock, "host")
            port = jsonNumber(mqttBlock, "port")
        end

        if host and host ~= "" then
            C4:UpdateProperty(PROP_MQTT_HOST, host)
            log(LOG_INFO, "Auto-populated MQTT Broker from Frigate: " .. host)
            if port then
                C4:UpdateProperty(PROP_MQTT_PORT, tostring(port))
            end
            -- Trigger MQTT connection
            connectMQTT()
        end
    end)
end

function checkStatus()
    local base = apiBaseURL()
    if not base then
        setStatus("Not Configured — set Frigate Host")
        return
    end
    local url = base .. "/api/version"

    C4:urlGet(url, apiHeaders(), false, function(ticketId, strData, responseCode, tHeaders, strError)
        if responseCode == 200 and (not strError or strError == "") then
            local version = strData:match("[%d%.]+") or strData
            setStatus("Online — Frigate " .. version)
            log(LOG_INFO, "Frigate online: v" .. version)
        else
            setStatus("Offline — " .. ((strError and strError ~= "") and strError or ("HTTP " .. tostring(responseCode))))
            log(LOG_ERROR, "Frigate offline: " .. ((strError and strError ~= "") and strError or ("HTTP " .. tostring(responseCode))))
        end
    end)
end

------------------------------------------------------------------------
-- Adopt Orphan Cameras
------------------------------------------------------------------------

--- Find existing frigate-camera devices not tracked by this NVR and adopt them.
--- Sends IDENTIFY_CAMERA to each untracked camera; they respond asynchronously
--- via ADOPT_RESPONSE with their camera_name.
local function adoptOrphanCameras()
    local managed = getManagedCameras()
    local existingDevices = C4:GetDevicesByC4iName(CAMERA_DRIVER)

    if type(existingDevices) ~= "table" then return end

    -- Build set of already-managed device IDs
    local managedDeviceIds = {}
    for _, info in pairs(managed) do
        if info.deviceId then
            managedDeviceIds[info.deviceId] = true
        end
    end

    local myDeviceId = C4:GetDeviceID()
    local orphanCount = 0

    for rawId, _ in pairs(existingDevices) do
        local devId = tonumber(rawId)
        if devId and not managedDeviceIds[devId] then
            -- Ask this camera to identify itself
            C4:SendToDevice(devId, "IDENTIFY_CAMERA", {
                parent_device_id = tostring(myDeviceId)
            })
            orphanCount = orphanCount + 1
        end
    end

    if orphanCount > 0 then
        log(LOG_INFO, "Sent IDENTIFY_CAMERA to " .. orphanCount .. " untracked camera(s)")
    end
end

--- Send configuration to a camera driver, including that camera's own
--- detection labels. SendToDevice serialises params as strings, so the
--- label lists cross as comma-separated strings, not tables.
--- useSub, if given, overrides the global "Use Sub Streams" property (the
--- discovery loop auto-detects per camera whether a sub-stream exists).
local function sendCameraConfig(camName, devId, useSub)
    local info = RESOLVED_PER_CAMERA[camName] or { objects = {}, audio = {} }
    C4:SendToDevice(devId, "SET_FRIGATE_CONFIG", {
        host           = Properties[PROP_HOST] or "",
        camera_name    = camName,
        use_sub_stream = useSub or Properties[PROP_SUB] or "Yes",
        object_labels  = table.concat(info.objects or {}, ","),
        audio_labels   = table.concat(info.audio   or {}, ","),
    })
end

--- Test accessor.
function sendCameraConfigForTest(camName, devId, useSub) return sendCameraConfig(camName, devId, useSub) end

--- Handle ADOPT_RESPONSE from a camera identifying itself.
local function handleAdoptResponse(tParams)
    local camName = tParams and tParams.camera_name or ""
    local devId = tParams and tonumber(tParams.device_id) or nil

    if camName == "" or not devId then
        log(LOG_WARNING, "Invalid ADOPT_RESPONSE: camName=" .. tostring(camName) .. " devId=" .. tostring(devId))
        return
    end

    local managed = getManagedCameras()
    if managed[camName] then
        log(LOG_DEBUG, "Camera " .. camName .. " already managed, skipping adopt")
        return
    end

    managed[camName] = {
        deviceId = devId,
        proxyId = nil
    }
    saveManagedCameras(managed)

    -- Send current config to the adopted camera
    sendCameraConfig(camName, devId)

    log(LOG_INFO, "Adopted orphan camera: " .. camName .. " (device " .. devId .. ")")
end

------------------------------------------------------------------------
-- Camera Discovery
------------------------------------------------------------------------

local function discoverCameras()
    setStatus("Discovering...")
    print("[Frigate NVR] discoverCameras() called")

    -- Adopt any orphan cameras first (e.g. from a previous NVR driver instance)
    adoptOrphanCameras()

    fetchCameras(function(success, cameraNames, hasSubStream)
        print("[Frigate NVR] fetchCameras callback: success=" .. tostring(success) .. " cameras=" .. tostring(#cameraNames))
        if not success then return end

        hasSubStream = hasSubStream or {}
        local managed = getManagedCameras()
        local globalUseSub = Properties[PROP_SUB] or "Yes"
        local added = 0
        local skipped = 0

        for _, camName in ipairs(cameraNames) do
            -- Auto-detect sub-stream: use sub if available AND global setting is Yes
            local useSub = globalUseSub
            if hasSubStream[camName] == false then
                useSub = "No"
                log(LOG_INFO, camName .. " — no sub-stream, setting Use Sub Stream = No")
            end

            if managed[camName] then
                local devId = managed[camName].deviceId
                if devId and devId > 0 then
                    sendCameraConfig(camName, devId, useSub)
                end
                skipped = skipped + 1
            else
                local displayName = "Frigate — " .. friendlyName(camName)
                local roomId = C4:RoomGetId()
                C4:AddDevice(CAMERA_DRIVER, roomId, displayName, function(deviceId, tDeviceInfo)
                    if deviceId == 0 then
                        log(LOG_ERROR, "Failed to add camera: " .. camName)
                        return
                    end

                    managed[camName] = {
                        deviceId = deviceId,
                        proxyId = nil
                    }

                    if type(tDeviceInfo) == "table" then
                        for k, v in pairs(tDeviceInfo) do
                            if type(v) == "number" and v ~= deviceId then
                                managed[camName].proxyId = v
                                break
                            end
                        end
                    end

                    saveManagedCameras(managed)

                    sendCameraConfig(camName, deviceId, useSub)

                    log(LOG_INFO, "Added camera: " .. camName .. " (device " .. deviceId .. ")")
                end)
                added = added + 1
            end
        end

        -- Clear unmatched list since managed cameras may have changed
        unmatchedCameras = {}
        updateUnmatchedDisplay()

        local msg = "Discovery complete — " .. added .. " added, " .. skipped .. " existing"
        setStatus(msg)
        log(LOG_INFO, msg)
    end)
end

------------------------------------------------------------------------
-- Camera Rename
------------------------------------------------------------------------

local function renameCameras()
    local managed = getManagedCameras()
    local count = 0

    for camName, info in pairs(managed) do
        local id = info.proxyId or info.deviceId
        if id and id > 0 then
            local displayName = friendlyName(camName)
            C4:RenameDevice(id, displayName)
            count = count + 1
            log(LOG_INFO, "Renamed device " .. id .. " to: " .. displayName)
        end
    end

    setStatus("Renamed " .. count .. " cameras")
end

------------------------------------------------------------------------
-- Camera Removal
------------------------------------------------------------------------

local function removeAllCameras()
    local managed = getManagedCameras()
    local count = 0
    for _ in pairs(managed) do count = count + 1 end

    C4:PersistSetValue(PERSIST_CAMERAS, {})
    updateManagedDisplay({})

    setStatus("Cleared tracking of " .. count .. " cameras (remove drivers manually in Composer)")
    log(LOG_INFO, "Cleared tracking of " .. count .. " cameras")
end

------------------------------------------------------------------------
-- Reconciliation
------------------------------------------------------------------------

local function reconcileCameras()
    local managed = getManagedCameras()
    local changed = false

    local existingDevices = C4:GetDevicesByC4iName(CAMERA_DRIVER)
    local existingSet = {}
    if type(existingDevices) == "table" then
        for devId, _ in pairs(existingDevices) do
            existingSet[tonumber(devId)] = true
        end
    end

    for camName, info in pairs(managed) do
        if info.deviceId and not existingSet[info.deviceId] then
            log(LOG_WARNING, "Removing stale tracking for: " .. camName .. " (device " .. info.deviceId .. " gone)")
            managed[camName] = nil
            changed = true
        end
    end

    if changed then
        saveManagedCameras(managed)
    else
        updateManagedDisplay(managed)
    end
end

------------------------------------------------------------------------
-- Auto-update check (notification-only — see c4-conventions §3a)
------------------------------------------------------------------------

--- Parse a semver-ish tag like "v0.8.7-beta" into {major, minor, patch, suffix}.
local function parseVersion(tag)
    if not tag or tag == "" then return nil end
    tag = tag:gsub("^v", "")
    local core, suffix = tag:match("^([%d%.]+)(.*)$")
    if not core then return nil end
    suffix = suffix:gsub("^%-", "")
    local parts = {}
    for n in core:gmatch("(%d+)") do
        table.insert(parts, tonumber(n))
    end
    while #parts < 3 do table.insert(parts, 0) end
    return { parts[1], parts[2], parts[3], suffix ~= "" and suffix or nil }
end

--- Returns -1 / 0 / 1 for a < b / a == b / a > b. A release tag (no suffix)
--- outranks a prerelease tag with the same numeric core (semver rule).
local function compareVersions(a, b)
    local va, vb = parseVersion(a), parseVersion(b)
    if not va or not vb then return 0 end
    for i = 1, 3 do
        if va[i] < vb[i] then return -1 end
        if va[i] > vb[i] then return 1 end
    end
    if va[4] == vb[4] then return 0 end
    if va[4] == nil then return 1 end
    if vb[4] == nil then return -1 end
    if va[4] < vb[4] then return -1 end
    if va[4] > vb[4] then return 1 end
    return 0
end

--- Walk the GitHub releases JSON array and return the first release matching
--- the channel. Releases are newest-first per the GitHub API default.
--- Channel "Beta" includes prereleases; "Release" excludes them. Drafts are
--- always skipped.
local function selectRelease(body, channel)
    local includePrerelease = (channel == "Beta")
    local pos = 1
    while true do
        local tagStart, tagEnd, tag = body:find('"tag_name"%s*:%s*"([^"]+)"', pos)
        if not tag then return nil end
        -- string.find returns (start, end). Take the START of the next
        -- release's tag_name: resuming from its end skipped that release
        -- whenever this one was rejected (#34).
        local nextTagStart = body:find('"tag_name"%s*:', tagEnd) or (#body + 1)
        local window = body:sub(tagEnd, nextTagStart)
        local draft = window:match('"draft"%s*:%s*(%w+)') == "true"
        local prerelease = window:match('"prerelease"%s*:%s*(%w+)') == "true"
        if not draft and (includePrerelease or not prerelease) then
            -- Construct the canonical release URL from repo + tag rather than
            -- trying to locate the release's own html_url in the JSON — the
            -- release's html_url sits before "tag_name" in GitHub's output,
            -- so a forward window from tag_name picks up the next release's
            -- author html_url instead.
            local htmlUrl = "https://github.com/" .. UPDATE_REPO .. "/releases/tag/" .. tag
            -- Walk the assets array within this release window and collect
            -- browser_download_url values keyed by asset name.
            local assets = {}
            local assetsStart = window:find('"assets"%s*:%s*%[', 1, false)
            if assetsStart then
                local assetsBlock = window:sub(assetsStart)
                for chunk in assetsBlock:gmatch("(%b{})") do
                    local n = chunk:match('"name"%s*:%s*"([^"]+)"')
                    local u = chunk:match('"browser_download_url"%s*:%s*"([^"]+)"')
                    if n and u then assets[n] = u end
                end
            end
            return {
                tag = tag,
                prerelease = prerelease,
                html_url = htmlUrl,
                assets = assets,
            }
        end
        pos = nextTagStart
    end
end

--- Test accessor.
function selectReleaseForTest(body, channel) return selectRelease(body, channel) end

local function recentInstallAttempt()
    local val = C4:PersistGetValue(PERSIST_LAST_INSTALL)
    local ts = tonumber(val)
    if not ts then return false end
    return (os.time() - ts) < 300
end

local function recordInstallAttempt()
    C4:PersistSetValue(PERSIST_LAST_INSTALL, tostring(os.time()))
end

--- Send the local Director SOAP envelope that triggers a hot-reload of a
--- .c4z sitting in C4Z_ROOT. See c4-conventions §3.
local function sendInstallSoap(filename)
    local client = C4:CreateTCPClient()
    client:OnConnect(function(cli)
        local soap = string.format(
            '<c4soap name="UpdateProjectC4i" session="0" operation="RWX" category="composer" async="0">'
            .. '<param name="name" type="string">%s</param></c4soap>\0',
            filename)
        cli:Write(soap)
        cli:Close()
        log(LOG_INFO, "Install SOAP sent for " .. filename)
    end)
    client:OnError(function(cli, errCode, errMsg)
        log(LOG_ERROR, string.format("Install SOAP error %s: %s for %s",
            tostring(errCode), tostring(errMsg), filename))
        cli:Close()
    end)
    client:Connect("127.0.0.1", 5020)
end

--- Write `body` to `filename` in C4Z_ROOT. Caller must have invoked the
--- shared-secret FileSetDir handshake from OnDriverLateInit first.
local function writeC4zToRoot(filename, body)
    local okSetDir, errSetDir = pcall(function() C4:FileSetDir("C4Z_ROOT") end)
    if not okSetDir then
        log(LOG_ERROR, "FileSetDir(C4Z_ROOT) failed: " .. tostring(errSetDir))
        return false
    end
    if C4:FileExists(filename) then
        pcall(function() C4:FileDelete(filename) end)
    end
    local okOpen, fileId = pcall(function() return C4:FileOpen(filename) end)
    if not (okOpen and type(fileId) == "number" and fileId ~= -1) then
        log(LOG_ERROR, string.format("FileOpen(%s) failed: ok=%s id=%s",
            filename, tostring(okOpen), tostring(fileId)))
        return false
    end
    pcall(function() C4:FileSetPos(fileId, 0) end)
    local okWrite, errWrite = pcall(function() C4:FileWrite(fileId, #body, body) end)
    pcall(function() C4:FileClose(fileId) end)
    if not okWrite then
        log(LOG_ERROR, "FileWrite failed for " .. filename .. ": " .. tostring(errWrite))
        return false
    end
    return true
end

--- Download a release asset and write it to C4Z_ROOT. cb(success) on completion.
local function downloadAsset(filename, url, cb)
    log(LOG_INFO, "Downloading " .. filename .. " from " .. url)
    local headers = {
        ["User-Agent"] = "control4-frigate-driver/" .. DRIVER_RELEASE,
        ["Accept"]     = "application/octet-stream",
    }
    C4:urlGet(url, headers, false, function(ticketId, strData, responseCode, tHeaders, strError)
        if strError and strError ~= "" then
            log(LOG_ERROR, "Download failed for " .. filename .. ": " .. tostring(strError))
            return cb(false)
        end
        -- GitHub's release CDN returns 302 → final body; urlGet surfaces the
        -- initial code but follows the redirect. Accept 2xx/3xx + verify zip.
        local httpOk = type(responseCode) == "number" and responseCode >= 200 and responseCode < 400
        local n = strData and #strData or 0
        local looksZip = n >= 4 and strData:sub(1, 4) == "PK\3\4"
        if not (httpOk and looksZip) then
            log(LOG_ERROR, string.format("Download %s rejected: status=%s bytes=%d zip=%s",
                filename, tostring(responseCode), n, tostring(looksZip)))
            return cb(false)
        end
        log(LOG_INFO, string.format("Downloaded %s: %d bytes (http %s)",
            filename, n, tostring(responseCode)))
        if not writeC4zToRoot(filename, strData) then return cb(false) end
        cb(true)
    end)
end

--- Download both .c4z assets, then install camera first and NVR last.
--- The NVR install will reload this driver's Lua VM, so it must be the last
--- SOAP we send. Records an install-attempt timestamp before triggering.
local function downloadAndInstall(rel)
    local nvrUrl    = rel.assets and rel.assets[NVR_DRIVER_FILENAME]
    local cameraUrl = rel.assets and rel.assets[CAMERA_DRIVER]
    if not (nvrUrl and cameraUrl) then
        log(LOG_WARNING, string.format(
            "Release %s missing required assets — nvr=%s camera=%s; skipping install",
            rel.tag, tostring(nvrUrl ~= nil), tostring(cameraUrl ~= nil)))
        return
    end

    downloadAsset(CAMERA_DRIVER, cameraUrl, function(camOk)
        if not camOk then
            log(LOG_ERROR, "Aborting install — camera download/write failed")
            return
        end
        downloadAsset(NVR_DRIVER_FILENAME, nvrUrl, function(nvrOk)
            if not nvrOk then
                log(LOG_ERROR, "Aborting install — NVR download/write failed (camera was already staged)")
                return
            end
            recordInstallAttempt()
            -- Install camera first, then NVR. The NVR SOAP triggers our own
            -- reload, so it must be last.
            sendInstallSoap(CAMERA_DRIVER)
            sendInstallSoap(NVR_DRIVER_FILENAME)
        end)
    end)
end

--- Poll GitHub Releases and update the three read-only update properties.
--- channelOverride lets the manual "Check for Updates Now" action probe even
--- when Auto Update is Off; pass nil to use the dropdown value.
--- silent = true suppresses the "no update" log line (used for timer polls).
function checkForUpdates(silent, channelOverride)
    local channel = channelOverride or Properties[PROP_AUTO_UPDATE] or "Off"
    if channel == "Off" then
        C4:UpdateProperty(PROP_LATEST, "")
        C4:UpdateProperty(PROP_UPDATE_URL, "")
        if not silent then
            log(LOG_INFO, "Auto Update is Off — not checking")
        end
        return
    end

    local url = "https://api.github.com/repos/" .. UPDATE_REPO .. "/releases"
    local headers = {
        ["User-Agent"] = "control4-frigate-driver/" .. DRIVER_RELEASE,
        ["Accept"]     = "application/vnd.github+json",
    }

    log(LOG_DEBUG, "Checking for updates — channel=" .. channel .. " current=" .. DRIVER_RELEASE)

    C4:urlGet(url, headers, false, function(ticketId, strData, responseCode, tHeaders, strError)
        if strError and strError ~= "" then
            log(LOG_WARNING, "Update check failed: " .. tostring(strError))
            return
        end
        if responseCode ~= 200 then
            log(LOG_WARNING, "Update check HTTP " .. tostring(responseCode))
            return
        end
        if not strData or strData == "" then
            log(LOG_WARNING, "Update check returned empty body")
            return
        end

        local rel = selectRelease(strData, channel)
        if not rel then
            log(LOG_INFO, "No matching release found on channel " .. channel)
            C4:UpdateProperty(PROP_LATEST, "(none)")
            C4:UpdateProperty(PROP_UPDATE_URL, "")
            return
        end

        local cmp = compareVersions(DRIVER_RELEASE, rel.tag)
        C4:UpdateProperty(PROP_LATEST, rel.tag)
        if cmp < 0 then
            local dl = rel.html_url
            C4:UpdateProperty(PROP_UPDATE_URL, dl)
            log(LOG_INFO, string.format(
                "Update available: %s (installed %s). Download: %s",
                rel.tag, DRIVER_RELEASE, dl))
            -- Auto-install when the configured channel (not the manual probe
            -- override) is on. Manual "Check for Updates Now" while Auto Update
            -- is Off only reports availability; it does not install.
            local configuredChannel = Properties[PROP_AUTO_UPDATE] or "Off"
            if configuredChannel ~= "Off" then
                log(LOG_INFO, "Auto-installing " .. rel.tag)
                downloadAndInstall(rel)
            end
        else
            C4:UpdateProperty(PROP_UPDATE_URL, "")
            if not silent then
                log(LOG_INFO, string.format(
                    "Up to date — installed %s, latest on %s channel is %s",
                    DRIVER_RELEASE, channel, rel.tag))
            end
        end
    end)
end

--- Start the periodic update-check timer if a channel is selected.
--- Safe to call repeatedly — replaces any existing timer.
local function startUpdateCheckTimer()
    if UPDATE_CHECK_TIMER then
        C4:KillTimer(UPDATE_CHECK_TIMER)
        UPDATE_CHECK_TIMER = nil
    end
    local channel = Properties[PROP_AUTO_UPDATE] or "Off"
    if channel == "Off" then
        log(LOG_DEBUG, "Auto Update Off — update check timer not started")
        return
    end
    UPDATE_CHECK_TIMER = C4:AddTimer(UPDATE_CHECK_INTERVAL, "SECONDS", true)
    log(LOG_INFO, "Started update check timer (" .. UPDATE_CHECK_INTERVAL .. "s, channel=" .. channel .. ")")
end

------------------------------------------------------------------------
-- Timer Handler (MQTT reconnect)
------------------------------------------------------------------------

function OnTimerExpired(timerId)
    if timerId == MQTT_RECONNECT_TIMER then
        MQTT_RECONNECT_TIMER = nil
        log(LOG_INFO, "MQTT reconnect timer fired")
        connectMQTT()
    elseif timerId == HEALTH_CHECK_TIMER then
        log(LOG_DEBUG, "Health check timer fired")
        checkStatus()
        if not mqttConnected then
            log(LOG_INFO, "MQTT not connected — reconnecting from health check")
            connectMQTT()
        end
    elseif timerId == UPDATE_CHECK_TIMER then
        log(LOG_DEBUG, "Update check timer fired")
        checkForUpdates(true)
    end
end

------------------------------------------------------------------------
-- Command Handlers
------------------------------------------------------------------------

function ExecuteCommand(sCommand, tParams)
    -- Actions from Composer arrive as LUA_ACTION with the command in tParams
    local cmd = sCommand
    if sCommand == "LUA_ACTION" and tParams then
        cmd = tParams.ACTION or tParams.action or ""
        print("[Frigate NVR] Action: " .. cmd)
    else
        print("[Frigate NVR] ExecuteCommand: " .. tostring(sCommand))
    end

    if cmd == "ADOPT_RESPONSE" then
        handleAdoptResponse(tParams)
        return
    end

    if cmd == "CreateCameras" or cmd == "DiscoverCameras" then
        discoverCameras()
    elseif cmd == "RenameCameras" or cmd == "SyncCameraNames" then
        -- Sync = re-discover (updates config on all existing cameras) + rename
        discoverCameras()
        renameCameras()
    elseif cmd == "RemoveAllCameras" then
        removeAllCameras()
    elseif cmd == "CheckStatus" then
        checkStatus()
        if not mqttConnected then
            log(LOG_INFO, "MQTT not connected — reconnecting as part of status check")
            connectMQTT()
        end
    elseif cmd == "ReconnectMQTT" then
        connectMQTT()
    elseif cmd == "ReplayReviews" then
        replayReviews((tParams or {}).LIMIT or (tParams or {}).limit)
    elseif cmd == "AdoptCameras" then
        adoptOrphanCameras()
    elseif cmd == "CheckUpdates" then
        -- Manual trigger — always runs, even when Auto Update is Off.
        -- When Off, probe against the Release channel so users see what
        -- stable release is available without enabling polling.
        local channel = Properties[PROP_AUTO_UPDATE] or "Off"
        if channel == "Off" then channel = "Release" end
        checkForUpdates(false, channel)
    end
end

------------------------------------------------------------------------
-- Property Change Handler
------------------------------------------------------------------------

function OnPropertyChanged(sProperty)
    if sProperty == PROP_HOST or sProperty == PROP_PORT then
        checkStatus()
        autoPopulateMQTT()
    end
    if sProperty == PROP_MQTT_HOST or sProperty == PROP_MQTT_PORT
       or sProperty == PROP_MQTT_USER or sProperty == PROP_MQTT_PASS then
        connectMQTT()
    end
    if sProperty == PROP_USER or sProperty == PROP_PASS then
        checkStatus()
    end
    if sProperty == PROP_AUTO_UPDATE then
        startUpdateCheckTimer()
        checkForUpdates(false)
    end
end

------------------------------------------------------------------------
-- Lifecycle
------------------------------------------------------------------------

--- Query Frigate for camera count (no creation, just updates the property).
local function refreshFrigateCameraCount()
    fetchCameras(function(success, cameraNames)
        -- fetchCameras already updates PROP_FRIGATE_COUNT
        -- Nothing else to do here
    end)
end

function OnDriverLateInit()
    -- Shared-secret handshake that unlocks C4:FileSetDir for C4Z_ROOT etc. on
    -- unsigned community drivers (see c4-conventions §3a). Must precede any
    -- file ops in C4Z_ROOT done by the auto-installer.
    pcall(function() C4:FileSetDir("c29tZXNwZWNpYWxrZXk=++11") end)

    C4:UpdateProperty(PROP_VERSION, C4:GetDriverConfigInfo("version") or "27")
    C4:UpdateProperty(PROP_DRIVER_RELEASE, DRIVER_RELEASE)
    log(LOG_INFO, "Driver initializing — release " .. DRIVER_RELEASE)
    reconcileCameras()
    adoptOrphanCameras()
    -- Properties persist in the project database but unmatchedCameras does
    -- not survive a reload, so the list on screen was whatever the previous
    -- run last wrote -- including names a newer driver no longer considers
    -- unmatched. Put the two back in step before anything else writes it.
    updateUnmatchedDisplay()
    checkStatus()
    refreshFrigateCameraCount()
    connectMQTT()

    -- Start periodic health check so status self-corrects if MQTT availability msg is missed
    HEALTH_CHECK_TIMER = C4:AddTimer(HEALTH_CHECK_INTERVAL, "SECONDS", true)
    log(LOG_INFO, "Started health check timer (" .. HEALTH_CHECK_INTERVAL .. "s)")

    -- Start update-check timer (silent by design when Auto Update is Off) and
    -- run an initial poll so property values populate immediately. Skip the
    -- initial poll if we just attempted a self-install — guards against an
    -- install that fails in a way that leaves the same version running, which
    -- would otherwise re-attempt the install on every restart.
    startUpdateCheckTimer()
    if recentInstallAttempt() then
        log(LOG_WARNING, "Skipping initial update check — install attempted within the last 5 min. Use Check for Updates Now to retry manually.")
    else
        checkForUpdates(true)
    end
end

function OnDriverDestroyed()
    if mqttClient then
        mqttClient:Disconnect()
        mqttClient = nil
    end
    if MQTT_RECONNECT_TIMER then
        C4:KillTimer(MQTT_RECONNECT_TIMER)
        MQTT_RECONNECT_TIMER = nil
    end
    if HEALTH_CHECK_TIMER then
        C4:KillTimer(HEALTH_CHECK_TIMER)
        HEALTH_CHECK_TIMER = nil
    end
    if UPDATE_CHECK_TIMER then
        C4:KillTimer(UPDATE_CHECK_TIMER)
        UPDATE_CHECK_TIMER = nil
    end
end

--- Test accessor: route a raw MQTT message the way the broker callback does.
function handleMQTTForTest(topic, payload)
    return onMQTTMessage(nil, 0, topic, payload, 1, false)
end
