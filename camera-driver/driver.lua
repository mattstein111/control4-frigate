--[[
  Frigate Camera Driver for Control4
  Phase 3 — Streams + detection events + history + variables

  Streams:
    MJPEG:    http://<host>:1984/api/stream.mjpeg?src=<cam>[_sub]
    RTSP:     rtsp://<host>:8554/<cam>_sub  (H.264)
    Snapshot: http://<host>:5000/api/<cam>/latest.jpg

  Events received from NVR parent driver via C4:SendToDevice():
    SET_FRIGATE_CONFIG  { host, camera_name, use_sub_stream }
    FRIGATE_DETECTION   { object_type, count, zone, event_type }
    FRIGATE_MOTION      { active }
    FRIGATE_ZONE        { zone, object_type, count }
    FRIGATE_HEALTH      { online }

  Variables exposed for Composer programming:
    PERSON_DETECTED, CAR_DETECTED, DOG_DETECTED, CAT_DETECTED (bool)
    MOTION_DETECTED (bool), CAMERA_ONLINE (bool)
    PERSON_COUNT, CAR_COUNT (int)
    PERSON_LAST_SEEN, CAR_LAST_SEEN, DOG_LAST_SEEN, CAT_LAST_SEEN, MOTION_LAST_SEEN, LOITERING_LAST_SEEN (string)
    AUDIO_LAST_HEARD, SPEECH_LAST_HEARD, BARK_LAST_HEARD, etc. (string)
]]

-- Property name constants
local PROP_VERSION     = "Driver Version"
local PROP_HOST        = "Frigate Host"
local PROP_CAMERA      = "Camera Name"
local PROP_SUB_STREAM  = "Use Sub Stream"
local PROP_STREAM_SUFFIX = "Stream Suffix"
local PROP_INCLUDE_AUDIO = "Include Audio"
local PROP_STATUS      = "Camera Status"
local PROP_LAST_EVENT  = "Last Event"
local PROP_LAST_MOTION = "Last Motion"
local PROP_LOG_LEVEL   = "Log Level"
local PROP_NOTIFY_FRESHNESS = "Notification Image Freshness (seconds)"

-- History category switches. Frigate toggles frigate/<camera>/motion
-- constantly, so recording every transition buries the object detections the
-- history is there for; that one defaults off and the rest keep the previous
-- behaviour.
local PROP_HIST_REVIEWS = "Record Review Incidents"
local PROP_HIST_DESCRIBED = "Record GenAI Object Descriptions"
local PROP_HIST_OBJECTS = "Record Object Detections"
local PROP_HIST_MOTION  = "Record Motion Events"
local PROP_HIST_ZONES   = "Record Zone Events"
local PROP_HIST_AUDIO   = "Record Audio Events"
local PROP_HIST_STATUS  = "Record Camera Status"

local PROP_REVIEW_SEVERITY = "Review Severity"
local PROP_REVIEW_WAIT     = "Review Summary Wait (seconds)"
local PROP_HIST_IMAGES     = "Attach Detection Images"

local PROP_TIMELINE         = "Timeline Reporting"
local PROP_TIMELINE_OBJECTS = "Timeline Object Detections"
local PROP_TIMELINE_STATUS  = "Timeline Status"

-- The Timeline agent is a separate destination from the history: Navigator
-- renders it as its own scrubbing view. It is absent on systems whose dealer
-- never added it, so reporting is a no-op there rather than an error.
local TIMELINE_AGENT_FILE  = "agent-timeline.c4z"
-- Must match this driver's own package name, or the agent cannot associate
-- the events it is sent with the driver that sent them.
local TIMELINE_SOURCE_FILE = "frigate-camera.c4z"

-- Log levels
local LOG_FATAL   = 0
local LOG_ERROR   = 1
local LOG_WARNING = 2
local LOG_INFO    = 3
local LOG_DEBUG   = 4
local LOG_TRACE   = 5

local LOG_LEVEL_MAP = {
    ["0 - Fatal"]   = LOG_FATAL,
    ["1 - Error"]   = LOG_ERROR,
    ["2 - Warning"] = LOG_WARNING,
    ["3 - Info"]    = LOG_INFO,
    ["4 - Debug"]   = LOG_DEBUG,
    ["5 - Trace"]   = LOG_TRACE,
}

local PROP_LOG_MODE    = "Log Mode"

local function log(level, msg)
    local current = LOG_LEVEL_MAP[Properties[PROP_LOG_LEVEL] or "2 - Warning"] or LOG_WARNING
    if level > current then return end
    local mode = Properties[PROP_LOG_MODE] or "Off"
    if mode == "Off" then return end

    local cam = Properties[PROP_CAMERA] or "?"
    local fullMsg = "[Frigate Camera][" .. cam .. "] " .. msg

    if mode == "Print" or mode == "Print and Log" then
        print(fullMsg)
    end
    if mode == "Log" or mode == "Print and Log" then
        C4:ErrorLog(fullMsg)
    end
end

-- Ports
-- MJPEG and snapshots both served by Frigate API on port 5000
-- go2rtc MJPEG (1984) doesn't start sources on-demand — unusable for Control4
local PORT_HTTP     = 5000
local PORT_RTSP     = 8554

-- Proxy binding ID (must match driver.xml)
local PROXY_ID = 5001

-- Variable names. C4:SetVariable is called by name, NOT with the return
-- value of C4:AddVariable — that return is a boolean, not an identifier,
-- and passing it to SetVariable raises "identifier should be a
-- number/string" (issue #27).
local VAR = {
    -- Boolean
    PERSON_DETECTED    = "PERSON_DETECTED",
    CAR_DETECTED       = "CAR_DETECTED",
    DOG_DETECTED       = "DOG_DETECTED",
    CAT_DETECTED       = "CAT_DETECTED",
    MOTION_DETECTED    = "MOTION_DETECTED",
    CAMERA_ONLINE      = "CAMERA_ONLINE",

    -- Numeric
    PERSON_COUNT       = "PERSON_COUNT",
    CAR_COUNT          = "CAR_COUNT",

    -- State
    DETECTION_ENABLED  = "DETECTION_ENABLED",
    RECORDING_ENABLED  = "RECORDING_ENABLED",
    LOITERING_DETECTED = "LOITERING_DETECTED",

    -- Last-seen timestamps (object/motion/loitering)
    PERSON_LAST_SEEN    = "PERSON_LAST_SEEN",
    CAR_LAST_SEEN       = "CAR_LAST_SEEN",
    DOG_LAST_SEEN       = "DOG_LAST_SEEN",
    CAT_LAST_SEEN       = "CAT_LAST_SEEN",
    MOTION_LAST_SEEN    = "MOTION_LAST_SEEN",
    LOITERING_LAST_SEEN = "LOITERING_LAST_SEEN",

    -- Last-heard timestamps (audio)
    AUDIO_LAST_HEARD          = "AUDIO_LAST_HEARD",
    SPEECH_LAST_HEARD         = "SPEECH_LAST_HEARD",
    BARK_LAST_HEARD           = "BARK_LAST_HEARD",
    SCREAM_LAST_HEARD         = "SCREAM_LAST_HEARD",
    YELL_LAST_HEARD           = "YELL_LAST_HEARD",
    FIRE_ALARM_LAST_HEARD     = "FIRE_ALARM_LAST_HEARD",
    GLASS_BREAKING_LAST_HEARD = "GLASS_BREAKING_LAST_HEARD",
    CAR_ALARM_LAST_HEARD      = "CAR_ALARM_LAST_HEARD",

    -- Package (persistent, so boolean + last-seen like other objects)
    PACKAGE_DETECTED  = "PACKAGE_DETECTED",
    PACKAGE_LAST_SEEN = "PACKAGE_LAST_SEEN",
}

-- Last Frigate event seen for this camera, used to attach that event's
-- snapshot to push notifications (#25). In-memory only: a driver reload
-- falls back to the live snapshot until the next detection.
local lastEvent = { id = nil, timestamp = 0, hasSnapshot = false }

--- Test accessor. The driver's own code uses the local directly.
function __lastEvent() return lastEvent end

------------------------------------------------------------------------
-- Helpers
------------------------------------------------------------------------

--- The go2rtc stream this camera plays from.
---
--- Use Sub Stream picks Frigate's own <camera>_sub. Stream Suffix names any
--- other go2rtc entry instead, which is what a client that cannot decode the
--- camera's own stream needs: a Control4 T4 panel refuses H.264 Level 5.1
--- outright, and refuses full resolution even at 4.2, so it needs an entry
--- that re-encodes to 1080p Main@4.0. That entry is not a Frigate camera and
--- so never appears in the camera list -- it has to be named, not derived.
--- An explicit suffix wins, because it was typed and the checkbox was not.
local function streamName()
    local cam = Properties[PROP_CAMERA] or ""
    if cam == "" then return nil end
    local suffix = Properties[PROP_STREAM_SUFFIX] or ""
    if suffix ~= "" then return cam .. suffix end
    if Properties[PROP_SUB_STREAM] == "Yes" then
        return cam .. "_sub"
    end
    return cam
end

--- go2rtc serves H.264 on trackID=0 and the camera's audio on trackID=1.
--- "?video" returns the video track alone, so a client that will not play the
--- camera's audio codec -- Control4 takes G.711 but not the AAC these cameras
--- emit -- gets a stream it can render rather than silence or a stall. No SDP
--- rewriting needed; go2rtc does the selecting (#22).
local function rtspPath()
    local src = streamName()
    if not src then return nil end
    if (Properties[PROP_INCLUDE_AUDIO] or "Yes") == "No" then
        return src .. "?video"
    end
    return src
end

local function cameraName()
    local cam = Properties[PROP_CAMERA] or ""
    if cam == "" then return nil end
    return cam
end

local function setStatus(msg)
    C4:UpdateProperty(PROP_STATUS, msg)
end

--- Get a human-readable timestamp for history entries.
local function timestamp()
    return os.date("%Y-%m-%d %H:%M:%S")
end

--- Convert a Frigate object type to a friendly name.
--- e.g. "person" -> "Person", "car" -> "Car"
local function friendlyObject(objType)
    if not objType or objType == "" then return "Object" end
    return objType:sub(1, 1):upper() .. objType:sub(2)
end

--- Convert a Frigate zone name to a friendly name.
--- e.g. "illegal_parking" -> "Illegal Parking"
local function friendlyZone(zone)
    if not zone or zone == "" then return "" end
    return zone:gsub("_", " "):gsub("(%a)([%w]*)", function(first, rest)
        return first:upper() .. rest
    end)
end

------------------------------------------------------------------------
-- Variables (Composer conditionals)
------------------------------------------------------------------------

-- The value last given to each variable, so TestCondition can answer
-- Composer's conditionals without reading the variables back.
local varValues = {}

--- Create one variable and remember its value.
local function addVar(name, value, vtype)
    varValues[name] = value
    C4:AddVariable(name, value, vtype)
end

--- Create the driver variables with their initial values.
--- The return value of C4:AddVariable is deliberately ignored — see the
--- VAR table above. Variables are updated by name via setVar().
local function initVariables()
    -- Boolean variables
    addVar(VAR.PERSON_DETECTED,    "false", "BOOL")
    addVar(VAR.CAR_DETECTED,       "false", "BOOL")
    addVar(VAR.DOG_DETECTED,       "false", "BOOL")
    addVar(VAR.CAT_DETECTED,       "false", "BOOL")
    addVar(VAR.MOTION_DETECTED,    "false", "BOOL")
    addVar(VAR.CAMERA_ONLINE,      "true",  "BOOL")

    -- Numeric variables
    addVar(VAR.PERSON_COUNT, "0", "NUMBER")
    addVar(VAR.CAR_COUNT,    "0", "NUMBER")

    -- State variables
    addVar(VAR.DETECTION_ENABLED,  "true",  "BOOL")
    addVar(VAR.RECORDING_ENABLED,  "true",  "BOOL")
    addVar(VAR.LOITERING_DETECTED, "false", "BOOL")

    -- Last-seen timestamps (object/motion/loitering)
    addVar(VAR.PERSON_LAST_SEEN,    "", "STRING")
    addVar(VAR.CAR_LAST_SEEN,       "", "STRING")
    addVar(VAR.DOG_LAST_SEEN,       "", "STRING")
    addVar(VAR.CAT_LAST_SEEN,       "", "STRING")
    addVar(VAR.MOTION_LAST_SEEN,    "", "STRING")
    addVar(VAR.LOITERING_LAST_SEEN, "", "STRING")

    -- Last-heard timestamps (audio)
    addVar(VAR.AUDIO_LAST_HEARD,          "", "STRING")
    addVar(VAR.SPEECH_LAST_HEARD,         "", "STRING")
    addVar(VAR.BARK_LAST_HEARD,           "", "STRING")
    addVar(VAR.SCREAM_LAST_HEARD,         "", "STRING")
    addVar(VAR.YELL_LAST_HEARD,           "", "STRING")
    addVar(VAR.FIRE_ALARM_LAST_HEARD,     "", "STRING")
    addVar(VAR.GLASS_BREAKING_LAST_HEARD, "", "STRING")
    addVar(VAR.CAR_ALARM_LAST_HEARD,      "", "STRING")

    -- Package
    addVar(VAR.PACKAGE_DETECTED,  "false", "BOOL")
    addVar(VAR.PACKAGE_LAST_SEEN, "", "STRING")
end

--- Update a driver variable by name. Never let a bad variable name abort
--- the calling handler — a failed SetVariable must not stop events from
--- firing (issue #27).
local function setVar(varName, value)
    if type(varName) ~= "string" or varName == "" then
        log(LOG_ERROR, "setVar called with invalid variable name: " .. tostring(varName))
        return
    end
    varValues[varName] = tostring(value)
    local ok, err = pcall(function()
        C4:SetVariable(varName, tostring(value))
    end)
    if not ok then
        log(LOG_ERROR, "SetVariable failed for " .. varName .. ": " .. tostring(err))
    end
end

------------------------------------------------------------------------
-- History (visible in Control4 app + touchscreens)
------------------------------------------------------------------------

--- History category/subcategory. These MUST match the values registered with
--- C4:RegisterEvents() in registerNotificationEvents() below — the registration
--- declares which (category, subcategory, type) tuples this device emits, and
--- Navigator only surfaces recorded events that match a registration. Recording
--- under a different category is why history was invisible in the Control4 app
--- despite appearing in the History agent (issue #24).
local HISTORY_CATEGORY    = "Cameras"
-- Control4's own camera-history subcategory, not a name of our own. Navigator
-- renders this one with the attached image; a custom subcategory stores the
-- record and lists it, but without the picture, which is the point of
-- recording through the agent at all.
local HISTORY_SUBCATEGORY = "IP Camera"

-- Every event type that can reach the history, with the category that gates
-- it. RegisterEvents is generated from this list, so a type cannot be
-- recorded without also being registered -- previously the two were parallel
-- lists kept in step by hand.
-- Control4's standard camera event vocabulary. Navigator knows these names
-- and renders them with the picture; names of our own invention list as plain
-- rows. Frigate's labels are mapped onto this set rather than passed through.
local HISTORY_EVENTS = {
    -- Object detection
    { "Person",        "objects" },
    { "Vehicle",       "objects" },
    { "Animal",        "objects" },
    { "Package",       "objects" },
    { "Face",          "objects" },
    { "License Plate", "objects" },
    -- Motion and zones
    { "Motion",        "motion" },
    -- Audio detection
    { "Smoke Alarm",   "audio" },
    { "CO Alarm",      "audio" },
    { "Siren",         "audio" },
    { "Baby Cry",      "audio" },
    { "Speaking",      "audio" },
    { "Burglar Alarm", "audio" },
    { "Car Horn",      "audio" },
    { "Dog Bark",      "audio" },
    { "Glass Break",   "audio" },
    { "Porch Ring",    "audio" },
}

-- Frigate's object labels onto Control4's vocabulary. Anything unmapped is a
-- Person-shaped nothing, so it falls to Motion rather than being invented.
local OBJECT_TO_HISTORY_TYPE = {
    person = "Person", car = "Vehicle", truck = "Vehicle", bus = "Vehicle",
    motorcycle = "Vehicle", bicycle = "Vehicle", dog = "Animal",
    cat = "Animal", bird = "Animal", horse = "Animal", package = "Package",
    face = "Face", license_plate = "License Plate",
}

--- Frigate's object label as one of Control4's camera event types.
local function objectHistoryType(objType)
    if not objType or objType == "" then return "Motion" end
    return OBJECT_TO_HISTORY_TYPE[objType:lower()] or "Motion"
end

-- Frigate's audio labels onto the same.
local AUDIO_TO_HISTORY_TYPE = {
    speech = "Speaking", bark = "Dog Bark", scream = "Burglar Alarm",
    yell = "Burglar Alarm", fire_alarm = "Smoke Alarm",
    glass_breaking = "Glass Break", siren = "Siren", car_horn = "Car Horn",
    music = "Speaking", glass = "Glass Break", shatter = "Glass Break",
    car_alarm = "Burglar Alarm",
}

local HISTORY_CATEGORY_OF = {}
for _, e in ipairs(HISTORY_EVENTS) do HISTORY_CATEGORY_OF[e[1]] = e[2] end

local HISTORY_CATEGORY_PROP = {
    reviews      = PROP_HIST_REVIEWS,
    descriptions = PROP_HIST_DESCRIBED,
    objects = PROP_HIST_OBJECTS,
    motion  = PROP_HIST_MOTION,
    zones   = PROP_HIST_ZONES,
    audio   = PROP_HIST_AUDIO,
    status  = PROP_HIST_STATUS,
}

-- Default for a property Composer has not written yet. A review item is one
-- per incident and carries a picture, so it is on. Motion is off, because
-- frigate/<camera>/motion toggles constantly. The object-count and zone
-- topics fire on every transition too, so one walk up a drive becomes eight
-- rows that bury the review entry; those default off and reach the Timeline
-- instead. Audio detections and camera status are discrete and rare, so they
-- stay on.
-- A GenAI description is one per tracked object, not one per count
-- transition, so it has its own switch rather than the object-detection one.
-- It is still off: a review is built from several tracked objects, so one
-- delivery with descriptions on became four rows -- the review plus one per
-- car and person -- where Frigate shows one. The review's summary already
-- describes the incident.
local HISTORY_CATEGORY_DEFAULT = {
    reviews = true, descriptions = false, objects = false, motion = false,
    zones = false, audio = true, status = true,
}

--- Whether this event type should be written to the history.
--- An unknown type records, so adding one cannot silently lose it.
--- `category` overrides the one the event type belongs to. A review incident
--- is listed under an object type, because Navigator heads an entry with its
--- type and a type must be registered -- but it is a review, and must follow
--- the review switch rather than the object-detection one.
local function historyEnabled(eventType, category)
    category = category or HISTORY_CATEGORY_OF[eventType]
    if not category then return true end
    local value = Properties[HISTORY_CATEGORY_PROP[category]]
    if value == nil or value == "" then
        return HISTORY_CATEGORY_DEFAULT[category]
    end
    return value == "Yes"
end

------------------------------------------------------------------------
-- Timeline Agent
------------------------------------------------------------------------

local timelineId          = nil
local timelineResolveAfter = 0
local timelineFileOk      = nil

local function setTimelineStatus(text)
    pcall(C4.UpdateProperty, C4, PROP_TIMELINE_STATUS, tostring(text or ""))
end

--- Confirm the agent will see our events as coming from this driver.
--- A mismatch is not fatal, but the events will not be attributed, so it is
--- worth saying out loud rather than leaving as a silent oddity.
local function verifyTimelineSourceFile()
    local me = C4:GetDeviceID()
    local found = false
    pcall(function()
        for id in pairs(C4:GetDevicesByC4iName(TIMELINE_SOURCE_FILE) or {}) do
            if tonumber(id) == tonumber(me) then found = true end
        end
    end)
    timelineFileOk = found
    if not found then
        log(LOG_WARNING, "Timeline: source fileName '" .. TIMELINE_SOURCE_FILE
            .. "' does not match this driver's package — events may not be "
            .. "associated with it")
    end
    return found
end

--- Locate the Timeline agent, retrying at most once a minute while absent.
local function resolveTimeline(force)
    if not force and not timelineId and os.time() < timelineResolveAfter then
        return nil
    end
    local id
    pcall(function() id = next(C4:GetDevicesByC4iName(TIMELINE_AGENT_FILE)) end)
    timelineId = id
    timelineResolveAfter = id and 0 or (os.time() + 60)
    if id then
        log(LOG_INFO, "Timeline: agent at device " .. tostring(id))
        verifyTimelineSourceFile()
    else
        log(LOG_DEBUG, "Timeline: agent not present — skipping")
    end
    return id
end

local function tlEscape(v)
    v = tostring(v or ""):gsub("\\", "\\\\"):gsub('"', '\\"')
    return (v:gsub("[\r\n\t]", { ["\r"] = "\\r", ["\n"] = "\\n", ["\t"] = "\\t" }))
end

-- Unseeded, every camera runs from identical state and emits the same
-- sequence of "unique" ids. The device id is what makes each stream distinct.
local tlSeeded = false
local function tlSeedRandom()
    if tlSeeded then return end
    tlSeeded = true
    local entropy = os.time() * 1000
    pcall(function() entropy = entropy + (tonumber(C4:GetDeviceID()) or 0) * 7919 end)
    entropy = entropy + math.floor((os.clock() * 1000000) % 100000)
    math.randomseed(entropy % 2147483647)
    for _ = 1, 8 do math.random() end
end

local function tlUuid()
    tlSeedRandom()
    local t = {}
    for i = 1, 8 do t[i] = ("%04x"):format(math.random(0, 0xffff)) end
    return ("%s%s-%s-4%s-%s-%s%s%s"):format(t[1], t[2], t[3], t[4]:sub(2),
        t[5], t[6], t[7], t[8])
end

--- Report one event to the Timeline agent.
--- Gated by the same category switches as the history, so motion does not
--- flood the Timeline either, plus its own master switch.
local function reportTimeline(eventType, ts)
    if (Properties[PROP_TIMELINE] or "Yes") ~= "Yes" then return end
    if not timelineId then resolveTimeline() end
    if not timelineId then return end

    local disp = cameraName()
    if not disp or disp == "" then
        pcall(function() disp = C4:GetDeviceDisplayName(C4:GetDeviceID()) end)
    end

    local eventId = tlUuid()
    local json = table.concat({
        '{"source":{',
            '"deviceId":', tostring(C4:GetDeviceID()), ',',
            '"displayName":"', tlEscape(disp or "Camera"), '",',
            '"fileName":"', tlEscape(TIMELINE_SOURCE_FILE), '"',
        '},"event":{',
            '"id":"', eventId, '",',
            '"displayName":"', tlEscape(eventType), '",',
            '"timestamp":', tostring(math.floor(ts or os.time())),
        '}}',
    })

    local b64
    if not pcall(function() b64 = C4:Base64Encode(json) end) or not b64 then
        log(LOG_WARNING, "Timeline: Base64Encode failed")
        return
    end

    local reply
    pcall(function()
        reply = C4:SendToDevice(timelineId, "SetPastEvent", { payload = b64 })
    end)

    if tostring(reply) == "<success>true</success>" then
        log(LOG_DEBUG, "Timeline: reported " .. eventType)
        setTimelineStatus("Reported " .. eventType .. " (agent "
            .. tostring(timelineId) .. ")")
    else
        log(LOG_WARNING, "Timeline: agent rejected the event — " .. tostring(reply))
        setTimelineStatus("Agent " .. tostring(timelineId)
            .. " rejected the last event")
    end
end

--- Report an object detection to the Timeline.
--- The Timeline tolerates the per-object granularity that would clutter the
--- history, so it is gated separately rather than following the history
--- switches. Only arrivals: a "left" entry on a timeline says nothing.
local function reportTimelineDetection(friendly)
    if (Properties[PROP_TIMELINE_OBJECTS] or "Yes") ~= "Yes" then return end
    reportTimeline(friendly .. " detected")
end

--- Describe the Timeline setup in Composer without waiting for a detection.
local function refreshTimelineStatus()
    if (Properties[PROP_TIMELINE] or "Yes") ~= "Yes" then
        setTimelineStatus("Disabled")
        return
    end
    if not timelineId then resolveTimeline() end
    if not timelineId then
        setTimelineStatus("Enabled — but no Timeline agent is installed")
    elseif timelineFileOk == false then
        setTimelineStatus("Enabled — agent " .. tostring(timelineId)
            .. ", but this driver's fileName does not match")
    else
        setTimelineStatus("Enabled — agent " .. tostring(timelineId)
            .. ", waiting for a detection")
    end
end

------------------------------------------------------------------------
-- History agent (detection images)
------------------------------------------------------------------------
--
-- C4:RecordHistory writes a text row and offers no way to attach a picture.
-- The History agent does: RECORD_HISTORICAL_EVENT returns a record uuid, and
-- SET_METADATA_ON_RECORD attaches `media_filename` to it. That value is a
-- path on the controller's own filesystem, not a URL, so the image has to be
-- fetched to disk first -- which is the whole reason this pipeline exists
-- rather than simply handing Frigate's snapshot URL to Control4.

--- Frigate's REST API base, or "" when the host is not configured yet.
local function frigateBase()
    local host = Properties[PROP_HOST] or ""
    if host == "" then return "" end
    return "http://" .. host .. ":" .. PORT_HTTP
end

--- The camera proxy device the history is recorded against. Navigator matches
--- a stored record to a registration by this id, so both must use the same
--- one, and it has to be the bound camera proxy rather than whatever
--- GetProxyDevices happens to return first -- Director rejects a registration
--- against the driver's own device id.
local function proxyDeviceIdForHistory()
    local id
    pcall(function()
        local bound = C4:GetBoundConsumerDevices(C4:GetDeviceID(), PROXY_ID)
        if type(bound) == "table" then id = next(bound) end
    end)
    if id then return id end
    -- Older firmware, or a driver whose binding reports nothing: fall back to
    -- the proxy list rather than giving up on history entirely.
    local proxyDevices = C4:GetProxyDevices()
    if type(proxyDevices) == "table" then
        for pid in pairs(proxyDevices) do return pid end
    elseif type(proxyDevices) == "number" then
        return proxyDevices
    end
    return nil
end

local HISTORY_AGENT_NAMES = {
    "history.c4i", "history.c4z",
    "agent_history.c4i", "agent_history.c4z",
    "control4_agent_history.c4i", "control4_agent_history.c4z",
    "agent-history.c4z",
}

local historyAgentId    = nil
local historyAgentAfter = 0

local function resolveHistoryAgent(force)
    if not force and not historyAgentId and os.time() < historyAgentAfter then
        return nil
    end
    for _, fn in ipairs(HISTORY_AGENT_NAMES) do
        local id
        pcall(function() id = next(C4:GetDevicesByC4iName(fn)) end)
        if id then
            historyAgentId, historyAgentAfter = id, 0
            log(LOG_INFO, "History agent: found '" .. fn .. "' at device " .. tostring(id))
            return id
        end
    end
    for _, nm in ipairs({ "History", "History Agent" }) do
        local id
        pcall(function()
            for devId, devName in pairs(C4:GetDevicesByName(nm) or {}) do
                if tostring(devName) == nm then id = devId end
            end
        end)
        if id then
            historyAgentId, historyAgentAfter = id, 0
            log(LOG_INFO, "History agent: found by name '" .. nm .. "' at device " .. tostring(id))
            return id
        end
    end
    historyAgentAfter = os.time() + 60
    log(LOG_DEBUG, "History agent: not found — entries will be text only")
    return nil
end

-- Images are written to a small ring of files rather than accumulating: a
-- busy camera would otherwise fill the controller's disk over months.
local IMAGE_SLOTS   = 20
local IMAGE_MAX     = 2 * 1024 * 1024
local imageSlot     = 0
local imageInFlight = 0
local IMAGE_IN_FLIGHT_MAX = 4

--- Fetch a JPEG to a local file and hand its path to `cb`, or nil.
local function fetchImage(url, cb)
    if imageInFlight >= IMAGE_IN_FLIGHT_MAX then
        log(LOG_DEBUG, "Image fetch skipped — " .. imageInFlight .. " already in flight")
        cb(nil)
        return
    end

    imageSlot = (imageSlot % IMAGE_SLOTS) + 1
    local name = ("detection_%02d.jpg"):format(imageSlot)
    local dir
    pcall(function() dir = C4:GetDriverFileDirectory() end)
    local path = (dir and dir ~= "") and (dir .. "/" .. name) or name

    imageInFlight = imageInFlight + 1
    local done = false
    local function finish(result)
        if done then return end
        done = true
        imageInFlight = math.max(0, imageInFlight - 1)
        cb(result)
    end

    local ok = pcall(function()
        C4:urlGet(url, { ["Accept"] = "image/jpeg" }, false,
            function(ticket, data, code, headers, err)
                if code ~= 200 or not data or #data < 200 then
                    log(LOG_DEBUG, "Image fetch failed: code=" .. tostring(code)
                        .. " err=" .. tostring(err))
                    finish(nil); return
                end
                if #data > IMAGE_MAX then
                    log(LOG_DEBUG, "Image is " .. #data .. " bytes, over the cap — ignoring")
                    finish(nil); return
                end
                -- A Frigate error page returns 200 with HTML; only a real JPEG
                -- is worth attaching, and the magic bytes are the cheap check.
                if data:byte(1) ~= 0xff or data:byte(2) ~= 0xd8 then
                    log(LOG_DEBUG, "Response is not a JPEG — ignoring")
                    finish(nil); return
                end
                local f = io.open(path, "wb")
                if not f then
                    log(LOG_WARNING, "Cannot write " .. path)
                    finish(nil); return
                end
                f:write(data); f:close()
                log(LOG_DEBUG, "Wrote " .. path .. " (" .. #data .. " bytes)")
                finish(path)
            end)
    end)
    if not ok then finish(nil) end
end

--- Record through the History agent so an image can be attached.
--- Returns the record uuid, or nil when the agent is unavailable.
local function recordViaAgent(severity, eventType, description)
    if not historyAgentId then resolveHistoryAgent() end
    if not historyAgentId then return nil end

    local reply
    local ok = pcall(function()
        reply = C4:SendUIRequest(historyAgentId, "RECORD_HISTORICAL_EVENT", {
            DEVICE_ID   = proxyDeviceIdForHistory(),
            SEVERITY    = severity,
            CATEGORY    = HISTORY_CATEGORY,
            SUBCATEGORY = HISTORY_SUBCATEGORY,
            TYPE        = eventType,
            DESCRIPTION = description,
        })
    end)
    if not ok or not reply then
        log(LOG_DEBUG, "History agent: RECORD_HISTORICAL_EVENT failed")
        return nil
    end

    local uuid
    pcall(function()
        local parsed = C4:ParseXml(reply)
        if parsed and parsed.Name == "uuid" then uuid = parsed.Value end
    end)
    if not uuid then uuid = tostring(reply):match("<uuid>([^<]+)</uuid>") end
    return uuid
end

--- Attach a already-downloaded image to a record the agent returned.
local function attachImage(uuid, path)
    if not uuid or not path or path == "" or not historyAgentId then return end
    pcall(function()
        C4:SendToDevice(historyAgentId, "SET_METADATA_ON_RECORD", {
            RECORD_UUID    = uuid,
            METADATA_NAME  = "media_filename",
            METADATA_VALUE = path,
        })
    end)
    log(LOG_DEBUG, "Attached " .. path .. " to record " .. uuid)
end

-- Forward declaration: a review incident is recorded in the history, but
-- recordHistory needs the agent helpers above, so it is defined after this.
local recordHistory

------------------------------------------------------------------------
-- Review segments
------------------------------------------------------------------------
--
-- A review segment is one incident. Object-count topics fire several times
-- per incident, so they make a poor history: a single "Person taking out
-- trash" beats eight rows of "Person Detected". Frigate ends a segment
-- before its GenAI summary exists, so an ended segment is held briefly to
-- see whether a title arrives before its history entry is written. The
-- Timeline entry is stamped with the segment's own start time, so the wait
-- does not move it.

-- Reported ids are remembered only to suppress the duplicate that arrives
-- when a held review's timer fires after its summary already did. A driver
-- runs for months, so the set is bounded rather than left to grow.
local REVIEW_SEEN_MAX = 200
local reviewSeen      = {}   -- review id -> sequence number
local reviewSeenCount = 0
local reviewSeenSeq   = 0
local reviewPending   = {}   -- review id -> { timer, params }

local function rememberReview(id)
    if reviewSeen[id] then return end
    reviewSeenSeq   = reviewSeenSeq + 1
    reviewSeen[id]  = reviewSeenSeq
    reviewSeenCount = reviewSeenCount + 1
    if reviewSeenCount <= REVIEW_SEEN_MAX then return end
    -- Drop the oldest half, so trimming is occasional rather than per-event.
    local cutoff = reviewSeenSeq - (REVIEW_SEEN_MAX / 2)
    for k, seq in pairs(reviewSeen) do
        if seq <= cutoff then
            reviewSeen[k] = nil
            reviewSeenCount = reviewSeenCount - 1
        end
    end
end

local function reviewWaitSeconds()
    local raw = Properties[PROP_REVIEW_WAIT]
    if raw == nil or raw == "" then return 45 end
    if raw == "Off" then return 0 end
    return tonumber(raw) or 45
end

-- Test seam: the harness asserts the set stays bounded over a long run.
function reviewSeenForTest() return reviewSeen end

--- What to call this incident: the Timeline entry's title, and the history
--- entry's text when it has no summary of its own.
--- The GenAI title when there is one. A summary is not always generated --
--- the provider can fail or decline -- so the fallback is read as often as
--- the title and gets the same tidying the rest of the driver applies.
local function reviewLabel(p)
    local title = p.title
    if title and title ~= "" then return title end

    local objects = p.objects
    if objects and objects ~= "" then
        local friendly = {}
        for word in objects:gmatch("[^,%s][^,]*") do
            friendly[#friendly + 1] = friendlyObject((word:gsub("%s+$", "")))
        end
        local list = table.concat(friendly, ", ")
        local subs = p.sub_labels
        if subs and subs ~= "" then return subs .. " (" .. list .. ")" end
        return list
    end
    return "Activity"
end

--- Navigator lists a history entry by its event TYPE, and a type has to be
--- one of the registered set, so a GenAI title cannot be the heading -- it is
--- free text. Naming the objects gives a list that reads like the detections
--- it describes rather than a column of identical "Review Alert" rows, and
--- the title goes in the description.
---
--- A review lists its labels in no useful order -- a delivery arrives as
--- `amazon, car, person` -- and `amazon` is an attribute Frigate attaches to a
--- car or a person, not an object. Heading by the first label filed that
--- delivery as Motion. The type is the most telling label present instead: a
--- person first, since that is what the history is for. A carrier logo with
--- nothing else beside it still means a delivery.
local REVIEW_TYPE_RANK = {
    "Person", "Package", "Vehicle", "Animal", "Face", "License Plate",
}
local CARRIER_LABELS = {
    amazon = true, ups = true, fedex = true, usps = true, dhl = true,
    dpd = true, gls = true, an_post = true, purolator = true, postnl = true,
    nzpost = true, postnord = true,
}
local function reviewHistoryType(p)
    local present, carrier = {}, false
    for word in (p.objects or ""):gmatch("[^,%s]+") do
        local label = word:lower()
        local t = OBJECT_TO_HISTORY_TYPE[label]
        if t then present[t] = true end
        if CARRIER_LABELS[label] then carrier = true end
    end
    for _, t in ipairs(REVIEW_TYPE_RANK) do
        if present[t] then return t end
    end
    if carrier then return "Package" end
    return "Motion"
end

local function emitReview(id, p)
    if reviewSeen[id] then return end
    rememberReview(id)
    reviewPending[id] = nil

    local label = reviewLabel(p)
    reportTimeline(label, tonumber(p.start_time))

    -- A replayed review already happened, sometimes days ago. The Timeline
    -- takes a timestamp and places it correctly; RECORD_HISTORICAL_EVENT has
    -- no timestamp we know of, so a history entry for it would be stamped
    -- now. Twenty-seven incidents all dated this minute is worse than none,
    -- so a replay fills the Timeline only.
    if p.replay == "true" then
        log(LOG_DEBUG, "Review " .. id .. " replayed to the Timeline only")
        return
    end

    -- Live incidents are worth a history entry too, and unlike the Timeline
    -- the history can carry the picture. The review names the tracked objects
    -- it was built from, so the first one's snapshot is the image for the
    -- whole incident.
    local description = p.summary
    if not description or description == "" then description = label end
    recordHistory(description,
                  (tonumber(p.threat_level) or 0) >= 2 and "Warning" or "Info",
                  reviewHistoryType(p), (p.detections or ""):match("^[^,]+"),
                  "reviews")
end

--- Handle a review segment forwarded by the NVR.
--- tParams: { id, review_type, severity, start_time, end_time,
---            objects, sub_labels, zones, title, summary, threat_level }
local function handleReview(tParams)
    local id = tParams.id or ""
    if id == "" then return end

    local wanted = Properties[PROP_REVIEW_SEVERITY] or "Alerts only"
    local severity = tParams.severity or ""
    if wanted == "Alerts only" and severity ~= "alert" then
        log(LOG_DEBUG, "Review " .. id .. " is a " .. severity .. " — skipping")
        return
    end

    -- The summary landed: report now with the title, cancelling any wait.
    if (tParams.review_type or "") == "genai" then
        local pending = reviewPending[id]
        if pending and pending.timer then pcall(C4.KillTimer, C4, pending.timer) end
        emitReview(id, tParams)
        return
    end

    if reviewSeen[id] or reviewPending[id] then return end

    local wait = reviewWaitSeconds()
    if wait <= 0 then
        emitReview(id, tParams)
        return
    end

    -- Hold for a summary. If none arrives, the object list is a fair label.
    local entry = { params = tParams }
    reviewPending[id] = entry
    entry.timer = C4:SetTimer(wait * 1000, function()
        local held = reviewPending[id]
        if held then
            log(LOG_DEBUG, "Review " .. id .. ": no summary after "
                .. wait .. "s — reporting the object list")
            emitReview(id, held.params)
        end
    end)
end

--- Record an event in the history database.
---
--- Signature per the DriverWorks API reference (Helper Interface, 1.6.0+):
---   C4:RecordHistory(severity, eventType, category, subcategory, metadata)
---     severity     "Critical" | "Warning" | "Info"
---     eventType    the specific event, e.g. "Person Detected" — this is the
---                  text Navigator displays, and must match a registered type
---     category     "Cameras"
---     subcategory  optional — "Frigate"
---     metadata     optional table of name-value pairs (NOT a description string)
---
--- Returns the UUID of the stored record, or nil if it was not recorded — so
--- the return value is a reliable success check. Matches the call pattern used
--- by shipping third-party camera drivers.
--- The four-argument form is the one used by shipping third-party camera
--- drivers and is treated as authoritative. The optional metadata table is
--- documented but was observed to stop records being stored on OS 3.4.3
--- (v0.8.14-beta regression), so it is attempted only as an enhancement and
--- immediately falls back to the plain form if it does not return a UUID.
--- `eventId` is a Frigate event id; when one is given and images are on, the
--- entry is recorded through the History agent so its snapshot can be
--- attached. Everything else goes the plain C4:RecordHistory route.
function recordHistory(message, severity, eventType, eventId, category)
    severity = severity or "Info"
    if severity ~= "Info" and severity ~= "Warning" and severity ~= "Critical" then
        severity = "Info"
    end
    eventType = eventType or "Camera Event"

    if not historyEnabled(eventType, category) then
        log(LOG_DEBUG, "History suppressed by settings: " .. eventType)
        return
    end

    -- An entry with a picture is worth far more than one without, but only the
    -- agent route can carry one. Fall through to the API when the agent is
    -- missing or declines, so a missing agent costs the image, not the entry.
    if eventId and eventId ~= "" and (Properties[PROP_HIST_IMAGES] or "Yes") == "Yes" then
        local uuid = recordViaAgent(severity, eventType, tostring(message))
        if uuid then
            local base = frigateBase()
            if base ~= "" then
                fetchImage(base .. "/api/events/" .. eventId
                           .. "/snapshot.jpg?bbox=1&height=480",
                    function(path) attachImage(uuid, path) end)
            end
            log(LOG_DEBUG, "History recorded via agent: " .. eventType .. " (" .. uuid .. ")")
            return
        end
        log(LOG_DEBUG, "History agent unavailable — recording " .. eventType
            .. " through the API, without an image")
    end

    local function record(...)
        local ok, uuid = pcall(C4.RecordHistory, C4, ...)
        if not ok then return nil, tostring(uuid) end
        if uuid == nil or uuid == "" then return nil, nil end
        return uuid, nil
    end

    -- Plain four-argument form first: proven, and the one that matters.
    local uuid, err = record(severity, eventType, HISTORY_CATEGORY, HISTORY_SUBCATEGORY)

    if uuid then
        log(LOG_DEBUG, "History recorded: " .. eventType .. " (" .. uuid .. ")")
        return
    end

    -- Only if the plain form failed, try with the documented metadata table —
    -- covers firmware where the extra argument is required rather than fatal.
    local uuid2, err2 = record(severity, eventType, HISTORY_CATEGORY, HISTORY_SUBCATEGORY,
                               { Description = tostring(message),
                                 Camera      = cameraName() or "" })
    if uuid2 then
        log(LOG_DEBUG, "History recorded (with metadata): " .. eventType .. " (" .. uuid2 .. ")")
        return
    end

    log(LOG_WARNING, "RecordHistory did not store '" .. tostring(message)
        .. "' — plain form: " .. (err or "nil UUID")
        .. "; with metadata: " .. (err2 or "nil UUID")
        .. ". Check the History agent is installed and running.")
end

--- Handle a GenAI description of a tracked object, forwarded by the NVR.
--- It arrives long after the detection, so it is its own history entry
--- rather than an amendment to one already written.
local function handleObjectDescription(tParams)
    local description = tParams.description or ""
    if description == "" then return end
    recordHistory(description, "Info", "Person", tParams.id, "descriptions")
end

------------------------------------------------------------------------
-- Event Firing (for Composer programming)
------------------------------------------------------------------------

--- Event name to numeric ID mapping (must match driver.xml <event><id>).
local EVENT_IDS = {
    ["Person Detected"]      = 1,
    ["Person Left"]          = 2,
    ["Car Detected"]         = 3,
    ["Car Left"]             = 4,
    ["Dog Detected"]         = 5,
    ["Cat Detected"]         = 6,
    ["Object Detected"]      = 7,
    ["Object Left"]          = 8,
    ["Motion Detected"]      = 9,
    ["Motion Stopped"]  = 10,
    ["Zone Entered"]         = 11,
    ["Zone Exited"]          = 12,
    ["Loitering Detected"]   = 13,
    ["Camera Online"]        = 14,
    ["Camera Offline"]       = 15,
    ["Audio: Speech"]        = 16,
    ["Audio: Bark"]          = 17,
    ["Audio: Scream"]        = 18,
    ["Audio: Yell"]          = 19,
    ["Audio: Fire Alarm"]    = 20,
    ["Audio: Glass Breaking"] = 21,
    -- 22-24 vacant: Audio: Siren / Car Horn / Music removed (#28, #29) —
    -- Frigate has never emitted these labels. Ids left unassigned rather
    -- than reused so no existing event identity moves.
    ["Audio Detected"]       = 25,
    ["Detection Enabled"]    = 26,
    ["Detection Disabled"]   = 27,
    ["Recording Enabled"]    = 28,
    ["Recording Disabled"]   = 29,
    ["Package Detected"]     = 30,
    ["Package Left"]         = 31,
    ["Audio: Car Alarm"]     = 32,
    ["Classification Changed"] = 33,
}

--- Fire a named event declared in driver.xml <events>.
local function fireEvent(eventName)
    local eventId = EVENT_IDS[eventName]
    if eventId then
        -- A failed FireEvent must not abort the handler that called it.
        local ok, err = pcall(function() C4:FireEvent(eventName) end)
        if ok then
            log(LOG_DEBUG, "Fired event: " .. eventName .. " (id=" .. eventId .. ")")
        else
            log(LOG_ERROR, "FireEvent failed for " .. eventName .. ": " .. tostring(err))
        end
    end
end

------------------------------------------------------------------------
-- Detection Event Handlers (called by NVR driver via SendToDevice)
------------------------------------------------------------------------

--- Handle object detection count changes from MQTT.
--- tParams: { object_type="person", count=1, event_type="new"|"update"|"end" }
local function handleDetection(tParams)
    local objType = tParams.object_type or "object"
    local count = tonumber(tParams.count) or 0
    local eventType = tParams.event_type or ""
    local cam = cameraName() or "camera"
    local friendly = friendlyObject(objType)
    local ts = timestamp()
    -- Object detections are gated by the objects switch whatever type they
    -- map onto: an unmapped label is recorded as Motion, and must not vanish
    -- because the motion switch is off.

    if objType == "person" then
        setVar(VAR.PERSON_COUNT, count)
        setVar(VAR.PERSON_DETECTED, count > 0 and "true" or "false")
        if count > 0 then setVar(VAR.PERSON_LAST_SEEN, ts) end
        if count > 0 and eventType == "new" then
            fireEvent("Person Detected")
            fireEvent("Object Detected")
            recordHistory(friendly .. " detected", "Info", objectHistoryType(objType), nil, "objects")
        elseif count == 0 then
            fireEvent("Person Left")
            fireEvent("Object Left")
            recordHistory(friendly .. " left", "Info", objectHistoryType(objType), nil, "objects")
        end
    elseif objType == "car" then
        setVar(VAR.CAR_COUNT, count)
        setVar(VAR.CAR_DETECTED, count > 0 and "true" or "false")
        if count > 0 then setVar(VAR.CAR_LAST_SEEN, ts) end
        if count > 0 and eventType == "new" then
            fireEvent("Car Detected")
            fireEvent("Object Detected")
            recordHistory(friendly .. " detected", "Info", objectHistoryType(objType), nil, "objects")
        elseif count == 0 then
            fireEvent("Car Left")
            fireEvent("Object Left")
            recordHistory(friendly .. " left", "Info", objectHistoryType(objType), nil, "objects")
        end
    elseif objType == "dog" then
        setVar(VAR.DOG_DETECTED, count > 0 and "true" or "false")
        if count > 0 then setVar(VAR.DOG_LAST_SEEN, ts) end
        if count > 0 and eventType == "new" then
            fireEvent("Dog Detected")
            fireEvent("Object Detected")
            recordHistory(friendly .. " detected", "Info", objectHistoryType(objType), nil, "objects")
        elseif count == 0 then
            fireEvent("Object Left")
            recordHistory(friendly .. " left", "Info", objectHistoryType(objType), nil, "objects")
        end
    elseif objType == "cat" then
        setVar(VAR.CAT_DETECTED, count > 0 and "true" or "false")
        if count > 0 then setVar(VAR.CAT_LAST_SEEN, ts) end
        if count > 0 and eventType == "new" then
            fireEvent("Cat Detected")
            fireEvent("Object Detected")
            recordHistory(friendly .. " detected", "Info", objectHistoryType(objType), nil, "objects")
        elseif count == 0 then
            fireEvent("Object Left")
            recordHistory(friendly .. " left", "Info", objectHistoryType(objType), nil, "objects")
        end
    elseif objType == "package" then
        setVar(VAR.PACKAGE_DETECTED, count > 0 and "true" or "false")
        if count > 0 then setVar(VAR.PACKAGE_LAST_SEEN, ts) end
        if count > 0 and eventType == "new" then
            fireEvent("Package Detected")
            fireEvent("Object Detected")
            recordHistory(friendly .. " detected", "Info", objectHistoryType(objType), nil, "objects")
        elseif count == 0 then
            fireEvent("Package Left")
            fireEvent("Object Left")
            recordHistory(friendly .. " left", "Info", objectHistoryType(objType), nil, "objects")
        end
    else
        local info = labelInfo(objType, "object")
        if count > 0 and eventType == "new" then
            fireEvent("Object Detected")
            recordHistory(info.detected, "Info", objectHistoryType(objType), nil, "objects")
        elseif count == 0 then
            fireEvent("Object Left")
            recordHistory(info.left, "Info", objectHistoryType(objType), nil, "objects")
        end
    end

    if count > 0 and eventType == "new" then
        reportTimelineDetection(friendly)
    end

    C4:UpdateProperty(PROP_LAST_EVENT, friendly .. (count > 0 and " detected" or " left") .. " — " .. ts)
end

--- Handle motion on/off from MQTT.
--- tParams: { active=true|false }
local function handleMotion(tParams)
    local raw = tParams.active
    log(LOG_DEBUG, "handleMotion: active = " .. tostring(raw) .. " (type: " .. type(raw) .. ")")
    local active = (raw ~= false and raw ~= "false" and raw ~= "False" and raw ~= 0 and raw ~= "0" and raw ~= nil)
    setVar(VAR.MOTION_DETECTED, active and "true" or "false")

    if active then
        local ts = timestamp()
        setVar(VAR.MOTION_LAST_SEEN, ts)
        C4:UpdateProperty(PROP_LAST_MOTION, ts)
        fireEvent("Motion Detected")
        recordHistory("Motion detected", "Info", "Motion")
    else
        fireEvent("Motion Stopped")
        recordHistory("Motion stopped", "Info", "Motion")
    end
end

--- Handle zone events from MQTT.
--- tParams: { zone="zone_name", object_type="person", count=1 }
local function handleZone(tParams)
    local zone = tParams.zone or ""
    local objType = tParams.object_type or "object"
    local count = tonumber(tParams.count) or 0
    local friendly = friendlyObject(objType)
    local friendlyZ = friendlyZone(zone)

    if count > 0 then
        fireEvent("Zone Entered")
        recordHistory(friendly .. " entered zone: " .. friendlyZ, "Info",
                      objectHistoryType(objType), nil, "zones")
    else
        -- Reset loitering when zone clears
        setVar(VAR.LOITERING_DETECTED, "false")
        fireEvent("Zone Exited")
        recordHistory(friendly .. " left zone: " .. friendlyZ, "Info",
                      objectHistoryType(objType), nil, "zones")
    end
end

--- Handle loitering events from MQTT.
--- tParams: { zone="zone_name", object_type="person" }
local function handleLoitering(tParams)
    local zone = tParams.zone or ""
    local objType = tParams.object_type or "object"
    local friendly = friendlyObject(objType)
    local friendlyZ = friendlyZone(zone)

    setVar(VAR.LOITERING_DETECTED, "true")
    setVar(VAR.LOITERING_LAST_SEEN, timestamp())

    fireEvent("Loitering Detected")
    recordHistory(friendly .. " loitering in zone: " .. friendlyZ, "Warning",
                  objectHistoryType(objType), nil, "zones")
    C4:UpdateProperty(PROP_LAST_EVENT, friendly .. " loitering in " .. friendlyZ .. " — " .. timestamp())
end

--- Handle camera health status.
--- tParams: { online=true|false }
local function handleHealth(tParams)
    local raw = tParams.online
    local online = (raw ~= false and raw ~= "false" and raw ~= "False" and raw ~= 0 and raw ~= "0" and raw ~= nil)
    setVar(VAR.CAMERA_ONLINE, online and "true" or "false")

    if online then
        fireEvent("Camera Online")
        setStatus("Online — " .. (cameraName() or ""))
        recordHistory("Camera came online", "Info", "Motion", nil, "status")
    else
        fireEvent("Camera Offline")
        setStatus("Offline")
        recordHistory("Camera went offline", "Warning", "Motion", nil, "status")
    end
end

------------------------------------------------------------------------
-- Audio Detection Handler
------------------------------------------------------------------------

--- Title-case a Frigate label: "fire_hydrant" -> "Fire Hydrant".
function friendlyLabel(label)
    if not label or label == "" then return "Object" end
    local words = {}
    for w in tostring(label):gmatch("[^_%s]+") do
        words[#words + 1] = w:sub(1, 1):upper() .. w:sub(2)
    end
    return table.concat(words, " ")
end

--- Canonical mapping from Frigate label to friendly name, event and variable.
--- This is the ONLY source for the fired event, the recorded history type and
--- the registration, so those three cannot disagree (#28, #29).
OBJECT_LABELS = {
    person  = { friendly = "Person",  detected = "Person Detected",  left = "Person Left",
                var_bool = "PERSON_DETECTED",  var_seen = "PERSON_LAST_SEEN",  var_count = "PERSON_COUNT" },
    car     = { friendly = "Car",     detected = "Car Detected",     left = "Car Left",
                var_bool = "CAR_DETECTED",     var_seen = "CAR_LAST_SEEN",     var_count = "CAR_COUNT" },
    dog     = { friendly = "Dog",     detected = "Dog Detected",     left = "Object Left",
                var_bool = "DOG_DETECTED",     var_seen = "DOG_LAST_SEEN" },
    cat     = { friendly = "Cat",     detected = "Cat Detected",     left = "Object Left",
                var_bool = "CAT_DETECTED",     var_seen = "CAT_LAST_SEEN" },
    package = { friendly = "Package", detected = "Package Detected", left = "Package Left",
                var_bool = "PACKAGE_DETECTED", var_seen = "PACKAGE_LAST_SEEN" },
}

AUDIO_LABELS = {
    speech     = { friendly = "Speech",         event = "Audio: Speech",         var = "SPEECH_LAST_HEARD" },
    bark       = { friendly = "Bark",           event = "Audio: Bark",           var = "BARK_LAST_HEARD" },
    scream     = { friendly = "Scream",         event = "Audio: Scream",         var = "SCREAM_LAST_HEARD" },
    yell       = { friendly = "Yell",           event = "Audio: Yell",           var = "YELL_LAST_HEARD" },
    fire_alarm = { friendly = "Fire Alarm",     event = "Audio: Fire Alarm",     var = "FIRE_ALARM_LAST_HEARD" },
    glass      = { friendly = "Glass Breaking", event = "Audio: Glass Breaking", var = "GLASS_BREAKING_LAST_HEARD" },
    shatter    = { friendly = "Glass Breaking", event = "Audio: Glass Breaking", var = "GLASS_BREAKING_LAST_HEARD" },
    car_alarm  = { friendly = "Car Alarm",      event = "Audio: Car Alarm",      var = "CAR_ALARM_LAST_HEARD" },
}

--- Look up a label. Never returns nil: unmapped labels get a generated entry
--- routed to the generic event, so a detection is never silently dropped.
function labelInfo(label, kind)
    if kind == "audio" then
        local e = AUDIO_LABELS[label]
        if e then return e end
        return { friendly = friendlyLabel(label), event = "Audio Detected" }
    end
    local e = OBJECT_LABELS[label]
    if e then return e end
    local f = friendlyLabel(label)
    return { friendly = f, detected = f .. " Detected", left = f .. " Left" }
end

--- Handle audio detection from Frigate.
--- tParams: { audio_type="speech" }
local function handleAudio(tParams)
    local audioType = tParams.audio_type or "unknown"
    local info = labelInfo(audioType, "audio")
    local ts = timestamp()

    setVar(VAR.AUDIO_LAST_HEARD, ts)
    if info.var and VAR[info.var] then setVar(VAR[info.var], ts) end

    if info.event ~= "Audio Detected" then fireEvent(info.event) end
    fireEvent("Audio Detected")
    local friendly = info.friendly
    recordHistory("Audio: " .. friendly, "Info",
                  AUDIO_TO_HISTORY_TYPE[audioType] or "Speaking", nil, "audio")
    C4:UpdateProperty(PROP_LAST_EVENT, "Audio: " .. friendly .. " — " .. ts)
end

------------------------------------------------------------------------
-- State Change Handlers
------------------------------------------------------------------------

--- Handle detection/recording/audio state changes from Frigate.
--- tParams: { setting="detect"|"recordings"|"audio", enabled=true|false }
local function handleStateChange(tParams)
    local setting = tParams.setting or ""
    local raw_enabled = tParams.enabled
    local enabled = (raw_enabled ~= false and raw_enabled ~= "false" and raw_enabled ~= "False" and raw_enabled ~= 0 and raw_enabled ~= "0" and raw_enabled ~= nil)

    if setting == "detect" then
        setVar(VAR.DETECTION_ENABLED, enabled and "true" or "false")
        if enabled then
            fireEvent("Detection Enabled")
            recordHistory("Detection enabled", "Info", "Motion", nil, "status")
        else
            fireEvent("Detection Disabled")
            recordHistory("Detection disabled", "Warning", "Motion", nil, "status")
        end
    elseif setting == "recordings" then
        setVar(VAR.RECORDING_ENABLED, enabled and "true" or "false")
        if enabled then
            fireEvent("Recording Enabled")
            recordHistory("Recording enabled", "Info", "Motion", nil, "status")
        else
            fireEvent("Recording Disabled")
            recordHistory("Recording disabled", "Warning", "Motion", nil, "status")
        end
    end
end

------------------------------------------------------------------------
-- Notification Attachment (snapshot for push notifications)
------------------------------------------------------------------------

--- Called by the Notification Agent when a push notification fires.
--- Returns the URL to the current snapshot JPEG.
function GetNotificationAttachmentURL(idBinding, tParams)
    local host = Properties[PROP_HOST] or ""
    local cam = cameraName()
    log(LOG_DEBUG, "GetNotificationAttachmentURL called (binding=" .. tostring(idBinding)
        .. " cam=" .. tostring(cam) .. ")")
    if host == "" or not cam then return "" end

    local base = "http://" .. host .. ":" .. PORT_HTTP

    -- "Off" disables event snapshots; an absent or unparseable value defaults
    -- to 60s. Composer does not enforce type constraints, so parse defensively.
    local raw = Properties[PROP_NOTIFY_FRESHNESS]
    local window = (raw == "Off") and 0 or (tonumber(raw) or 60)

    if window > 0 and lastEvent.id and lastEvent.hasSnapshot
       and (os.time() - lastEvent.timestamp) <= window then
        -- height, not h: Frigate has no `h` parameter and silently returns
        -- the full-size frame, so this was attaching a full-resolution JPEG.
        local url = base .. "/api/events/" .. lastEvent.id
                    .. "/snapshot.jpg?bbox=1&height=480"
        log(LOG_DEBUG, "Notification image: event snapshot " .. url)
        return url
    end

    local url = base .. "/api/" .. cam .. "/latest.jpg"
    log(LOG_DEBUG, "Notification image: live snapshot " .. url)
    return url
end

--- Register detection events with the History Agent for push notifications.
local historyRegistered = false
local historyRegisterRetry = nil

local function registerNotificationEvents()
    if historyRegistered then return end
    local proxyDeviceId = proxyDeviceIdForHistory()
    if not proxyDeviceId then
        -- The camera proxy binding is routinely not up at LateInit. Retrying
        -- is the difference between history working and not, so this is not
        -- a warning-and-give-up.
        if not historyRegisterRetry then
            log(LOG_DEBUG, "Camera proxy binding not up yet — "
                .. "registering history in 5s")
            historyRegisterRetry = C4:SetTimer(5000, function()
                historyRegisterRetry = nil
                registerNotificationEvents()
            end)
        end
        return
    end

    -- Registered from HISTORY_EVENTS, so a type that can be recorded is always
    -- one Navigator can match a stored record against. Every type is
    -- registered whatever the category switches say: the switches decide what
    -- gets written, not what Navigator is able to display, so turning one back
    -- on needs no re-registration.
    local typeList = ""
    for _, e in ipairs(HISTORY_EVENTS) do
        typeList = typeList .. '<type name="' .. C4:XmlEscapeString(e[1]) .. '"/>'
    end

    local xml = '<events>'
        .. '<device id="' .. proxyDeviceId .. '"/>'
        .. '<categories><category name="' .. HISTORY_CATEGORY .. '">'
        .. '<subcategories><subcategory name="' .. HISTORY_SUBCATEGORY .. '">'
        .. '<types>' .. typeList .. '</types>'
        .. '</subcategory></subcategories>'
        .. '</category></categories></events>'

    local result = C4:RegisterEvents(xml)
    if result == 0 or result == true then
        historyRegistered = true
        log(LOG_INFO, "Registered history events for camera proxy "
            .. tostring(proxyDeviceId) .. " under " .. HISTORY_CATEGORY
            .. "/" .. HISTORY_SUBCATEGORY)
    else
        log(LOG_WARNING, "RegisterEvents returned: " .. tostring(result))
    end
end

------------------------------------------------------------------------
-- Dynamic Stream URL Handlers
------------------------------------------------------------------------

function UIRequest(sCommand, tParams)
    log(LOG_DEBUG, "UIRequest: " .. tostring(sCommand))
    if sCommand == "GET_STREAM_URLS" then
        return getStreamURLs(tParams)
    end
    if sCommand == "GET_SNAPSHOT_QUERY_STRING" then
        return getSnapshotQueryString(tParams)
    end
    if sCommand == "GET_MJPEG_QUERY_STRING" then
        return getMJPEGQueryString(tParams)
    end
    if sCommand == "GET_RTSP_H264_QUERY_STRING" then
        return getRTSPH264QueryString()
    end
end

function getStreamURLs(tParams)
    local host = Properties[PROP_HOST] or ""
    local cam = cameraName()
    local src = streamName()

    if host == "" or cam == nil then
        setStatus("Not Configured")
        return ""
    end

    local mjpegURL    = "http://" .. host .. ":" .. PORT_HTTP .. "/api/" .. cam
    local snapshotURL = "http://" .. host .. ":" .. PORT_HTTP .. "/api/" .. cam .. "/latest.jpg"
    local rtspURL     = "rtsp://" .. host .. ":" .. PORT_RTSP .. "/" .. (rtspPath() or cam)

    local key = tParams and tParams["KEY"] or "1"

    local xml = '<streams key="' .. key .. '" camera_address="' .. host .. '">'
    xml = xml .. '<stream url="' .. C4:XmlEscapeString(snapshotURL) .. '" codec="jpeg" />'
    xml = xml .. '<stream url="' .. C4:XmlEscapeString(mjpegURL) .. '" codec="mjpeg" />'
    xml = xml .. '<stream url="' .. C4:XmlEscapeString(rtspURL) .. '" codec="h264" />'
    xml = xml .. '</streams>'

    setStatus("Online — " .. cam)
    return xml
end

------------------------------------------------------------------------
-- Legacy Query String Handlers (fallback for older navigators)
------------------------------------------------------------------------

--- Frigate resizes on `height`. `h` is not one of its parameters and is
--- silently ignored, returning the full-size frame -- which is why asking for
--- a thumbnail used to deliver a 2K JPEG. bbox and timestamp suppress the
--- debug overlays Frigate would otherwise draw on it.
local function frigateImageParams(sizeY, extra)
    local h = tonumber(sizeY)
    if not h or h <= 0 then return extra or "" end
    h = math.floor(h)
    if h < 120 then h = 120 elseif h > 1080 then h = 1080 end
    return "?height=" .. h .. "&bbox=0&timestamp=0" .. (extra or "")
end

function getMJPEGQueryString(tParams)
    local cam = cameraName()
    if not cam then return "" end
    tParams = tParams or {}
    -- Frigate serves MJPEG at /api/<camera_name> (multipart/x-mixed-replace).
    -- DELAY is the gap between frames in ms; Frigate wants frames per second.
    local fps
    local delay = tonumber(tParams.DELAY)
    if delay and delay > 0 then
        fps = math.floor(1000 / delay)
        if fps < 1 then fps = 1 elseif fps > 10 then fps = 10 end
    end
    local path = "api/" .. cam
        .. frigateImageParams(tParams.SIZE_Y, fps and ("&fps=" .. fps) or nil)
    return "<mjpeg_query_string>" .. C4:XmlEscapeString(path) .. "</mjpeg_query_string>"
end

function getRTSPH264QueryString()
    local src = rtspPath()
    if not src then return "" end
    return "<rtsp_h264_query_string>" .. C4:XmlEscapeString(src) .. "</rtsp_h264_query_string>"
end

--- Navigator asks for the size it is about to draw. The camera list asks for
--- a thumbnail of every camera at once, so honouring that is the difference
--- between a page that loads and one that spins.
function getSnapshotQueryString(tParams)
    local cam = cameraName()
    if not cam then return "" end
    tParams = tParams or {}
    local path = "api/" .. cam .. "/latest.jpg"
        .. frigateImageParams(tParams.SIZE_Y, "&quality=70")
    log(LOG_DEBUG, "Snapshot requested at "
        .. tostring(tParams.SIZE_X) .. "x" .. tostring(tParams.SIZE_Y)
        .. " -> " .. path)
    return "<snapshot_query_string>" .. C4:XmlEscapeString(path) .. "</snapshot_query_string>"
end

------------------------------------------------------------------------
-- Proxy Command Handlers
------------------------------------------------------------------------

function PRX_CMD(idBinding, sCommand, tParams)
    -- Ignore standard camera proxy setup commands — we use our own properties
end

------------------------------------------------------------------------
-- Proxy Update Helper
------------------------------------------------------------------------

--- Check if the camera's snapshot URL is reachable from the controller.
local function checkCameraHealth()
    local host = Properties[PROP_HOST] or ""
    local cam = cameraName()
    if host == "" or not cam then return end

    local snapshotURL = "http://" .. host .. ":" .. PORT_HTTP .. "/api/" .. cam .. "/latest.jpg"
    local mjpegURL = "http://" .. host .. ":" .. PORT_HTTP .. "/api/stream.mjpeg?src=" .. (streamName() or cam)

    log(LOG_DEBUG, "Health check: " .. snapshotURL)

    C4:urlGet(snapshotURL, {}, false, function(ticketId, strData, responseCode, tHeaders, strError)
        if responseCode == 200 and (not strError or strError == "") then
            setStatus("Online — " .. cam)
            log(LOG_INFO, cam .. " snapshot OK (HTTP 200, " .. tostring(#(strData or "")) .. " bytes)")
        else
            local err = (strError and strError ~= "") and strError or ("HTTP " .. tostring(responseCode))
            setStatus("Offline — " .. cam .. " (" .. err .. ")")
            log(LOG_ERROR, cam .. " snapshot FAILED: " .. err)
        end

        log(LOG_DEBUG, "Health check MJPEG: " .. mjpegURL)
    end)
end

--- Update the camera proxy with current address, ports, and stream URLs.
--- Must be called whenever host, camera name, or sub-stream changes.
local function updateProxy()
    local host = Properties[PROP_HOST] or ""
    local cam = cameraName()

    if host ~= "" and cam then
        -- Update proxy address and ports (try both DEFAULT and active notifications)
        C4:SendToProxy(PROXY_ID, "ADDRESS_CHANGED", { ADDRESS = host })
        C4:SendToProxy(PROXY_ID, "HTTP_PORT_CHANGED", { PORT = tostring(PORT_HTTP) })
        C4:SendToProxy(PROXY_ID, "RTSP_PORT_CHANGED", { PORT = tostring(PORT_RTSP) })
        C4:SendToProxy(PROXY_ID, "DEFAULT_HTTP_PORT_CHANGED", { PORT = tostring(PORT_HTTP) })
        C4:SendToProxy(PROXY_ID, "DEFAULT_RTSP_PORT_CHANGED", { PORT = tostring(PORT_RTSP) })
        C4:SendToProxy(PROXY_ID, "AUTHENTICATION_REQUIRED_CHANGED", { REQUIRED = "False" })
        C4:SendToProxy(PROXY_ID, "DEFAULT_AUTHENTICATION_REQUIRED_CHANGED", { REQUIRED = "False" })
        C4:SendToProxy(PROXY_ID, "STREAM_URLS_READY", {})
        log(LOG_INFO, "Proxy updated: " .. host .. ":" .. PORT_HTTP .. "/" .. PORT_RTSP .. " / " .. cam)

        -- Run health check to verify streams are reachable
        checkCameraHealth()
    else
        setStatus("Not Configured")
    end
end

------------------------------------------------------------------------
-- State classification (Frigate custom state models)
------------------------------------------------------------------------
-- Frigate publishes frigate/<camera>/classification/<model> = <state> when a
-- state model's verified state changes, and only then: the messages are not
-- retained and not repeated. The NVR forwards them here as
-- FRIGATE_CLASSIFICATION, and on each config fetch it sends
-- FRIGATE_CLASSIFICATION_MODEL with the model's classes.
--
-- Each model gets a variable named after it holding the state, and one
-- <model>_updated holding when that state arrived. Composer refers to a
-- variable by an ID assigned in the order variables are added, so the
-- models are kept in a persisted, append-only list and re-added in that
-- order on every start, after the fixed variables. A model removed from
-- Frigate keeps its variable for the same reason.

local PERSIST_CLASSIFICATIONS = "classifications"

-- { order = { model, ... }, models = { [model] = { state, updated, states } } }
local classifications = { order = {}, models = {} }

-- Conditional IDs for models start here, clear of driver.xml's.
local CLASSIFICATION_CONDITIONAL_BASE = 100
local CLASSIFICATION_PREFIX = "CLASSIFICATION:"

local function saveClassifications()
    C4:PersistSetValue(PERSIST_CLASSIFICATIONS, classifications)
end

local function classificationUpdatedVar(model)
    return model .. "_updated"
end

--- A model name is used as a variable name, so it must not clash with the
--- driver's own variables.
local function usableModelName(model)
    return type(model) == "string" and model ~= "" and VAR[model] == nil
        and VAR[model:upper()] == nil
end

--- Add a state to a model's known classes, kept sorted. True if it was new.
local function rememberState(entry, state)
    state = tostring(state):gsub(",", "")
    if state == "" then return false end
    for _, s in ipairs(entry.states) do
        if s == state then return false end
    end
    entry.states[#entry.states + 1] = state
    table.sort(entry.states)
    return true
end

--- The model's entry, creating it and its variables on first sight.
local function ensureModel(model)
    local entry = classifications.models[model]
    if entry then return entry end
    entry = { state = "", updated = "", states = {} }
    classifications.models[model] = entry
    classifications.order[#classifications.order + 1] = model
    addVar(model, "", "STRING")
    addVar(classificationUpdatedVar(model), "", "STRING")
    log(LOG_INFO, "New classification model: " .. model)
    return entry
end

--- Re-create the model variables from the persisted list, in their original
--- order and with their last values. Nothing fires: these are old readings.
local function restoreClassifications()
    local saved = C4:PersistGetValue(PERSIST_CLASSIFICATIONS)
    if type(saved) ~= "table" or type(saved.order) ~= "table"
       or type(saved.models) ~= "table" then
        return
    end
    classifications = { order = {}, models = {} }
    for _, model in ipairs(saved.order) do
        local old = saved.models[model]
        if usableModelName(model) and type(old) == "table"
           and not classifications.models[model] then
            local entry = {
                state   = tostring(old.state or ""),
                updated = tostring(old.updated or ""),
                states  = type(old.states) == "table" and old.states or {},
            }
            classifications.models[model] = entry
            classifications.order[#classifications.order + 1] = model
            addVar(model, entry.state, "STRING")
            addVar(classificationUpdatedVar(model), entry.updated, "STRING")
        end
    end
end

--- Handle a state from frigate/<camera>/classification/<model>.
--- tParams: { model="pool_shade_main", state="Open" }
local function handleClassification(tParams)
    local model = tParams.model
    local state = tostring(tParams.state or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if not usableModelName(model) then
        log(LOG_WARNING, "Ignoring classification model name: " .. tostring(model))
        return
    end
    if state == "" then return end

    local entry = ensureModel(model)
    log(LOG_DEBUG, "Classification message " .. model .. " = '" .. state
        .. "' (was '" .. tostring(entry.state) .. "')")
    rememberState(entry, state)
    if entry.state == state then
        saveClassifications()
        return
    end

    entry.state = state
    entry.updated = timestamp()
    setVar(model, state)
    setVar(classificationUpdatedVar(model), entry.updated)
    saveClassifications()
    log(LOG_INFO, "Classification " .. model .. " = " .. state)
    fireEvent("Classification Changed")
end

--- Learn a model and its classes from Frigate's config, before any state.
--- tParams: { model="pool_shade_main", states="Closed,Invalid,Open" }
local function handleClassificationModel(tParams)
    local model = tParams.model
    if not usableModelName(model) then return end
    local entry = ensureModel(model)
    for state in tostring(tParams.states or ""):gmatch("[^,]+") do
        rememberState(entry, (state:gsub("^%s+", ""):gsub("%s+$", "")))
    end
    saveClassifications()
end

--- Dynamic conditionals: one dropdown per model, listing its classes.
--- Composer calls this when it builds the driver's conditional list.
function GetConditionals()
    local t = {}
    for i, model in ipairs(classifications.order) do
        local entry = classifications.models[model]
        if entry and #entry.states > 0 then
            local statement = friendlyZone(model)
            t[tostring(CLASSIFICATION_CONDITIONAL_BASE + i)] = {
                name                = CLASSIFICATION_PREFIX .. model,
                type                = "LIST",
                condition_statement = statement,
                description         = "NAME " .. statement .. " is LOGIC STRING",
                list_items          = table.concat(entry.states, ","),
            }
        end
    end
    return t
end

--- Test accessor.
function __classifications() return classifications end

------------------------------------------------------------------------
-- Composer conditionals
------------------------------------------------------------------------

-- The static conditionals in driver.xml, by name. Each is answered from the
-- variable of the same name. A BOOL entry carries the true_text Composer
-- shows, because Composer may pass the chosen text back as VALUE.
local STATIC_CONDITIONALS = {
    PERSON_DETECTED    = { type = "BOOL", trueText = "Yes" },
    CAR_DETECTED       = { type = "BOOL", trueText = "Yes" },
    DOG_DETECTED       = { type = "BOOL", trueText = "Yes" },
    CAT_DETECTED       = { type = "BOOL", trueText = "Yes" },
    MOTION_DETECTED    = { type = "BOOL", trueText = "Yes" },
    LOITERING_DETECTED = { type = "BOOL", trueText = "Yes" },
    PACKAGE_DETECTED   = { type = "BOOL", trueText = "Yes" },
    CAMERA_ONLINE      = { type = "BOOL", trueText = "Online" },
    DETECTION_ENABLED  = { type = "BOOL", trueText = "Enabled" },
    RECORDING_ENABLED  = { type = "BOOL", trueText = "Enabled" },
    PERSON_COUNT       = { type = "NUMBER" },
    CAR_COUNT          = { type = "NUMBER" },
}

local TRUE_WORDS = { ["true"] = true, yes = true, on = true, ["1"] = true }

--- Whether a BOOL conditional's VALUE asks for the true side. Control4's
--- docs disagree on what VALUE holds for BOOL (nothing, the true_text, or
--- "True"), so all of them are accepted; no VALUE means "is true".
local function wantsTrue(value, trueText)
    if value == nil or value == "" then return true end
    local v = tostring(value):lower()
    if trueText and v == trueText:lower() then return true end
    return TRUE_WORDS[v] == true
end

local function compareNumbers(logic, a, b)
    if logic == "NOT_EQUAL" then return a ~= b
    elseif logic == "LESS_THAN" then return a < b
    elseif logic == "LESS_THAN_OR_EQUAL" then return a <= b
    elseif logic == "GREATER_THAN" then return a > b
    elseif logic == "GREATER_THAN_OR_EQUAL" then return a >= b
    end
    return a == b
end

--- Answer one of this driver's conditionals for Composer programming.
function TestCondition(name, tParams)
    tParams = tParams or {}
    log(LOG_DEBUG, "TestCondition " .. tostring(name) .. " VALUE=" .. tostring(tParams.VALUE)
        .. " LOGIC=" .. tostring(tParams.LOGIC))

    if type(name) == "string" and name:sub(1, #CLASSIFICATION_PREFIX) == CLASSIFICATION_PREFIX then
        local entry = classifications.models[name:sub(#CLASSIFICATION_PREFIX + 1)]
        local current = entry and entry.state or ""
        local result = current:lower() == tostring(tParams.VALUE or ""):lower()
        if tParams.LOGIC == "NOT_EQUAL" then result = not result end
        return result
    end

    local cond = STATIC_CONDITIONALS[name]
    if not cond then
        log(LOG_WARNING, "TestCondition: unknown conditional " .. tostring(name))
        return false
    end

    local current = varValues[name]
    if cond.type == "NUMBER" then
        return compareNumbers(tParams.LOGIC, tonumber(current) or 0, tonumber(tParams.VALUE) or 0)
    end

    local result = ((current == "true") == wantsTrue(tParams.VALUE, cond.trueText))
    if tParams.LOGIC == "NOT_EQUAL" then result = not result end
    return result
end

------------------------------------------------------------------------
-- Inter-Driver Command Handler (from NVR parent driver)
------------------------------------------------------------------------

function ExecuteCommand(sCommand, tParams)
    if sCommand == "SET_FRIGATE_CONFIG" then
        if tParams then
            local cam = tParams.camera_name or "(unknown)"
            local sub = tParams.use_sub_stream or "(nil)"
            log(LOG_DEBUG, "SET_FRIGATE_CONFIG: cam=" .. cam .. " sub=" .. sub .. " host=" .. (tParams.host or ""))
            if tParams.host and tParams.host ~= "" then
                C4:UpdateProperty(PROP_HOST, tParams.host)
            end
            if tParams.camera_name and tParams.camera_name ~= "" then
                C4:UpdateProperty(PROP_CAMERA, tParams.camera_name)
            end
            if tParams.use_sub_stream ~= nil then
                C4:UpdateProperty(PROP_SUB_STREAM, tParams.use_sub_stream)
            end
            updateProxy()
        end
    elseif sCommand == "FRIGATE_DETECTION" then
        handleDetection(tParams or {})
    elseif sCommand == "FRIGATE_EVENT" then
        local p = tParams or {}
        if p.event_id and p.event_id ~= "" then
            -- SendToDevice serialises booleans as strings; "false" is truthy
            -- in Lua, so check explicitly (see c4-conventions §2).
            local raw = p.has_snapshot
            local hasSnapshot = (raw ~= false and raw ~= "false" and raw ~= "False"
                                 and raw ~= 0 and raw ~= "0" and raw ~= nil)
            lastEvent.id          = p.event_id
            lastEvent.hasSnapshot = hasSnapshot
            lastEvent.timestamp   = os.time()
            log(LOG_DEBUG, "Cached event " .. p.event_id
                .. " (snapshot=" .. tostring(hasSnapshot) .. ")")
        end
    elseif sCommand == "FRIGATE_MOTION" then
        handleMotion(tParams or {})
    elseif sCommand == "FRIGATE_ZONE" then
        handleZone(tParams or {})
    elseif sCommand == "FRIGATE_LOITERING" then
        handleLoitering(tParams or {})
    elseif sCommand == "FRIGATE_HEALTH" then
        handleHealth(tParams or {})
    elseif sCommand == "FRIGATE_AUDIO" then
        handleAudio(tParams or {})
    elseif sCommand == "FRIGATE_REVIEW" then
        handleReview(tParams)
    elseif sCommand == "FRIGATE_OBJECT_DESCRIPTION" then
        handleObjectDescription(tParams)
    elseif sCommand == "FRIGATE_STATE" then
        handleStateChange(tParams or {})
    elseif sCommand == "FRIGATE_CLASSIFICATION" then
        handleClassification(tParams or {})
    elseif sCommand == "FRIGATE_CLASSIFICATION_MODEL" then
        handleClassificationModel(tParams or {})
    elseif sCommand == "IDENTIFY_CAMERA" then
        -- NVR driver is asking us what camera we are (for orphan adoption)
        local parentId = tParams and tonumber(tParams.parent_device_id) or nil
        local cam = Properties[PROP_CAMERA] or ""
        if parentId and cam ~= "" then
            C4:SendToDevice(parentId, "ADOPT_RESPONSE", {
                camera_name = cam,
                device_id = C4:GetDeviceID()
            })
        end
    end
end

------------------------------------------------------------------------
-- Property Change Handler
------------------------------------------------------------------------

function OnPropertyChanged(sProperty)
    if sProperty == PROP_HOST or sProperty == PROP_CAMERA or sProperty == PROP_SUB_STREAM then
        updateProxy()
    elseif sProperty == PROP_STREAM_SUFFIX or sProperty == PROP_INCLUDE_AUDIO then
        updateProxy()
    elseif sProperty == PROP_TIMELINE then
        refreshTimelineStatus()
    end
end

------------------------------------------------------------------------
-- Lifecycle
------------------------------------------------------------------------

function OnDriverLateInit()
    C4:UpdateProperty(PROP_VERSION, C4:GetDriverConfigInfo("version") or "23")

    -- Initialize variables for Composer programming
    initVariables()
    -- After the fixed variables, so each model keeps its variable ID.
    restoreClassifications()

    -- Register events for push notification support
    registerNotificationEvents()

    -- Update proxy with current config (address, ports, stream URLs)
    updateProxy()

    -- Agents are not always up when a driver loads, so look again shortly
    -- after rather than reporting "not installed" for the rest of the session.
    -- This applies to the History agent as much as the Timeline one: without
    -- it, every entry silently loses its picture for the rest of the session.
    refreshTimelineStatus()
    C4:SetTimer(15000, function()
        resolveTimeline(true)
        refreshTimelineStatus()
        resolveHistoryAgent(true)
    end)
end

function OnDriverDestroyed()
    -- Variables are cleaned up automatically by the system
end
