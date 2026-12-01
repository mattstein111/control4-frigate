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
local PROP_HIST_OBJECTS = "Record Object Detections"
local PROP_HIST_MOTION  = "Record Motion Events"
local PROP_HIST_ZONES   = "Record Zone Events"
local PROP_HIST_AUDIO   = "Record Audio Events"
local PROP_HIST_STATUS  = "Record Camera Status"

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

--- Create the driver variables with their initial values.
--- The return value of C4:AddVariable is deliberately ignored — see the
--- VAR table above. Variables are updated by name via setVar().
local function initVariables()
    -- Boolean variables
    C4:AddVariable(VAR.PERSON_DETECTED,    "false", "BOOL")
    C4:AddVariable(VAR.CAR_DETECTED,       "false", "BOOL")
    C4:AddVariable(VAR.DOG_DETECTED,       "false", "BOOL")
    C4:AddVariable(VAR.CAT_DETECTED,       "false", "BOOL")
    C4:AddVariable(VAR.MOTION_DETECTED,    "false", "BOOL")
    C4:AddVariable(VAR.CAMERA_ONLINE,      "true",  "BOOL")

    -- Numeric variables
    C4:AddVariable(VAR.PERSON_COUNT, "0", "NUMBER")
    C4:AddVariable(VAR.CAR_COUNT,    "0", "NUMBER")

    -- State variables
    C4:AddVariable(VAR.DETECTION_ENABLED,  "true",  "BOOL")
    C4:AddVariable(VAR.RECORDING_ENABLED,  "true",  "BOOL")
    C4:AddVariable(VAR.LOITERING_DETECTED, "false", "BOOL")

    -- Last-seen timestamps (object/motion/loitering)
    C4:AddVariable(VAR.PERSON_LAST_SEEN,    "", "STRING")
    C4:AddVariable(VAR.CAR_LAST_SEEN,       "", "STRING")
    C4:AddVariable(VAR.DOG_LAST_SEEN,       "", "STRING")
    C4:AddVariable(VAR.CAT_LAST_SEEN,       "", "STRING")
    C4:AddVariable(VAR.MOTION_LAST_SEEN,    "", "STRING")
    C4:AddVariable(VAR.LOITERING_LAST_SEEN, "", "STRING")

    -- Last-heard timestamps (audio)
    C4:AddVariable(VAR.AUDIO_LAST_HEARD,          "", "STRING")
    C4:AddVariable(VAR.SPEECH_LAST_HEARD,         "", "STRING")
    C4:AddVariable(VAR.BARK_LAST_HEARD,           "", "STRING")
    C4:AddVariable(VAR.SCREAM_LAST_HEARD,         "", "STRING")
    C4:AddVariable(VAR.YELL_LAST_HEARD,           "", "STRING")
    C4:AddVariable(VAR.FIRE_ALARM_LAST_HEARD,     "", "STRING")
    C4:AddVariable(VAR.GLASS_BREAKING_LAST_HEARD, "", "STRING")
    C4:AddVariable(VAR.CAR_ALARM_LAST_HEARD,      "", "STRING")

    -- Package
    C4:AddVariable(VAR.PACKAGE_DETECTED,  "false", "BOOL")
    C4:AddVariable(VAR.PACKAGE_LAST_SEEN, "", "STRING")
end

--- Update a driver variable by name. Never let a bad variable name abort
--- the calling handler — a failed SetVariable must not stop events from
--- firing (issue #27).
local function setVar(varName, value)
    if type(varName) ~= "string" or varName == "" then
        log(LOG_ERROR, "setVar called with invalid variable name: " .. tostring(varName))
        return
    end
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
local HISTORY_SUBCATEGORY = "Frigate"

--- Persisted copy of the label set the NVR last sent us (#30).
--- The NVR sends SET_FRIGATE_CONFIG only on adoption or a manual Composer
--- action, so a solo camera-driver restart -- a hot-reload, a controller
--- reboot, or this project's own auto-update self-install -- would otherwise
--- come back with no labels at all and fall back to the canonical set, losing
--- every non-canonical label (bicycle, truck, Frigate+ amazon/ups/fedex) until
--- someone intervened in Composer. Persisting here keeps the exact per-camera
--- set across a restart without any new cross-driver protocol.
local PERSIST_OBJECT_LABELS = "frigate_object_labels"
local PERSIST_AUDIO_LABELS  = "frigate_audio_labels"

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
-- Which switch gates a history type. Object types are generated per label
-- (#28, #29) -- "Package Detected", "Bicycle Left" -- so anything that is not
-- one of the fixed motion, zone, audio or status types is an object, and an
-- unmapped label is gated with the rest of the objects.
local HISTORY_FIXED_CATEGORY = {
    ["Motion Detected"]    = "motion",
    ["Motion Stopped"]     = "motion",
    ["Zone Entered"]       = "zones",
    ["Zone Exited"]        = "zones",
    ["Loitering Detected"] = "zones",
    ["Camera Online"]      = "status",
    ["Camera Offline"]     = "status",
    ["Detection Enabled"]  = "status",
    ["Detection Disabled"] = "status",
    ["Recording Enabled"]  = "status",
    ["Recording Disabled"] = "status",
}

local function historyCategoryOf(eventType)
    local fixed = HISTORY_FIXED_CATEGORY[eventType]
    if fixed then return fixed end
    if eventType:sub(1, 7) == "Audio: " then return "audio" end
    return "objects"
end

local HISTORY_CATEGORY_PROP = {
    objects = PROP_HIST_OBJECTS,
    motion  = PROP_HIST_MOTION,
    zones   = PROP_HIST_ZONES,
    audio   = PROP_HIST_AUDIO,
    status  = PROP_HIST_STATUS,
}

-- Default for a property Composer has not written yet. Only motion differs
-- from the previous always-record behaviour.
local HISTORY_CATEGORY_DEFAULT = {
    objects = true, motion = false, zones = true, audio = true, status = true,
}

--- Whether this event type should be written to the history. The switches
--- decide what is written, not what is registered, so turning one back on
--- needs no re-registration.
local function historyEnabled(eventType)
    local category = historyCategoryOf(eventType)
    local value = Properties[HISTORY_CATEGORY_PROP[category]]
    if value == nil or value == "" then
        return HISTORY_CATEGORY_DEFAULT[category]
    end
    return value == "Yes"
end

local function recordHistory(message, severity, eventType)
    severity = severity or "Info"
    if severity ~= "Info" and severity ~= "Warning" and severity ~= "Critical" then
        severity = "Info"
    end
    eventType = eventType or "Camera Event"

    if not historyEnabled(eventType) then
        log(LOG_DEBUG, "History suppressed by settings: " .. eventType)
        return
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
}

--- Fire a named event declared in driver.xml <events>.
local function fireEvent(eventName)
    local eventId = EVENT_IDS[eventName]
    if eventId then
        C4:FireEvent(eventName)
        log(LOG_DEBUG, "Fired event: " .. eventName .. " (id=" .. eventId .. ")")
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

    if objType == "person" then
        setVar(VAR.PERSON_COUNT, count)
        setVar(VAR.PERSON_DETECTED, count > 0 and "true" or "false")
        if count > 0 then setVar(VAR.PERSON_LAST_SEEN, ts) end
        if count > 0 and eventType == "new" then
            fireEvent("Person Detected")
            fireEvent("Object Detected")
            recordHistory(friendly .. " detected", "Info", friendly .. " Detected")
        elseif count == 0 then
            fireEvent("Person Left")
            fireEvent("Object Left")
            recordHistory(friendly .. " left", "Info", friendly .. " Left")
        end
    elseif objType == "car" then
        setVar(VAR.CAR_COUNT, count)
        setVar(VAR.CAR_DETECTED, count > 0 and "true" or "false")
        if count > 0 then setVar(VAR.CAR_LAST_SEEN, ts) end
        if count > 0 and eventType == "new" then
            fireEvent("Car Detected")
            fireEvent("Object Detected")
            recordHistory(friendly .. " detected", "Info", friendly .. " Detected")
        elseif count == 0 then
            fireEvent("Car Left")
            fireEvent("Object Left")
            recordHistory(friendly .. " left", "Info", friendly .. " Left")
        end
    elseif objType == "dog" then
        setVar(VAR.DOG_DETECTED, count > 0 and "true" or "false")
        if count > 0 then setVar(VAR.DOG_LAST_SEEN, ts) end
        if count > 0 and eventType == "new" then
            fireEvent("Dog Detected")
            fireEvent("Object Detected")
            recordHistory(friendly .. " detected", "Info", friendly .. " Detected")
        elseif count == 0 then
            fireEvent("Object Left")
            recordHistory(friendly .. " left", "Info", friendly .. " Left")
        end
    elseif objType == "cat" then
        setVar(VAR.CAT_DETECTED, count > 0 and "true" or "false")
        if count > 0 then setVar(VAR.CAT_LAST_SEEN, ts) end
        if count > 0 and eventType == "new" then
            fireEvent("Cat Detected")
            fireEvent("Object Detected")
            recordHistory(friendly .. " detected", "Info", friendly .. " Detected")
        elseif count == 0 then
            fireEvent("Object Left")
            recordHistory(friendly .. " left", "Info", friendly .. " Left")
        end
    elseif objType == "package" then
        setVar(VAR.PACKAGE_DETECTED, count > 0 and "true" or "false")
        if count > 0 then setVar(VAR.PACKAGE_LAST_SEEN, ts) end
        if count > 0 and eventType == "new" then
            fireEvent("Package Detected")
            fireEvent("Object Detected")
            recordHistory(friendly .. " detected", "Info", friendly .. " Detected")
        elseif count == 0 then
            fireEvent("Package Left")
            fireEvent("Object Left")
            recordHistory(friendly .. " left", "Info", friendly .. " Left")
        end
    else
        local info = labelInfo(objType, "object")
        if count > 0 and eventType == "new" then
            fireEvent("Object Detected")
            recordHistory(info.detected, "Info", info.detected)
        elseif count == 0 then
            fireEvent("Object Left")
            recordHistory(info.left, "Info", info.left)
        end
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
        recordHistory("Motion detected", "Info", "Motion Detected")
    else
        fireEvent("Motion Stopped")
        recordHistory("Motion stopped", "Info", "Motion Stopped")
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
        recordHistory(friendly .. " entered zone: " .. friendlyZ, "Info", "Zone Entered")
    else
        -- Reset loitering when zone clears
        setVar(VAR.LOITERING_DETECTED, "false")
        fireEvent("Zone Exited")
        recordHistory(friendly .. " left zone: " .. friendlyZ, "Info", "Zone Exited")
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
    recordHistory(friendly .. " loitering in zone: " .. friendlyZ, "Warning", "Loitering Detected")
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
        recordHistory("Camera came online", "Info", "Camera Online")
    else
        fireEvent("Camera Offline")
        setStatus("Offline")
        recordHistory("Camera went offline", "Warning", "Camera Offline")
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

    local label = "Audio: " .. info.friendly
    recordHistory(label, "Info", label)
    C4:UpdateProperty(PROP_LAST_EVENT, label .. " — " .. ts)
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
            recordHistory("Detection enabled", "Info", "Detection Enabled")
        else
            fireEvent("Detection Disabled")
            recordHistory("Detection disabled", "Warning", "Detection Disabled")
        end
    elseif setting == "recordings" then
        setVar(VAR.RECORDING_ENABLED, enabled and "true" or "false")
        if enabled then
            fireEvent("Recording Enabled")
            recordHistory("Recording enabled", "Info", "Recording Enabled")
        else
            fireEvent("Recording Disabled")
            recordHistory("Recording disabled", "Warning", "Recording Disabled")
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

--- Split a comma-separated label list into an array. Returns an empty table
--- for nil or "", which registerNotificationEvents() reads as "unknown" and
--- answers with the full canonical set.
local function splitLabels(s)
    local out = {}
    for v in tostring(s or ""):gmatch("[^,]+") do out[#out + 1] = v end
    return out
end

--- Register the history event types this camera can emit.
--- Called with no arguments at init (static set only); called again with the
--- camera's own labels when the NVR sends them, so registration matches what
--- this specific camera can actually produce (#28, #29).
--- The complete set is always sent in ONE call, which is correct whether
--- C4:RegisterEvents replaces or accumulates.
local function registerNotificationEvents(objectLabels, audioLabels)
    local proxyDevices = C4:GetProxyDevices()
    if type(proxyDevices) ~= "table" then
        log(LOG_WARNING, "RegisterEvents skipped — GetProxyDevices returned no table; "
            .. "history will not surface in the Control4 app")
        return
    end

    local proxyDeviceId = nil
    for id, _ in pairs(proxyDevices) do
        proxyDeviceId = id
        break
    end
    if not proxyDeviceId then
        log(LOG_WARNING, "RegisterEvents skipped — no proxy device id found; "
            .. "history will not surface in the Control4 app")
        return
    end

    -- Every event type passed to recordHistory() must be registered here, or
    -- Navigator has no registration to match the stored record against.
    local seen, types = {}, {}
    local function addType(t)
        if t and t ~= "" and not seen[t] then seen[t] = true; types[#types + 1] = t end
    end

    -- Static types, always registered.
    addType("Object Detected")   addType("Object Left")
    addType("Motion Detected")   addType("Motion Stopped")
    addType("Zone Entered")      addType("Zone Exited")
    addType("Loitering Detected")
    addType("Camera Online")     addType("Camera Offline")
    addType("Audio Detected")
    addType("Detection Enabled")  addType("Detection Disabled")
    addType("Recording Enabled")  addType("Recording Disabled")

    -- This camera's own labels. An empty or absent list means "unknown" —
    -- Frigate was unreachable, or this camera isn't in Frigate's config yet —
    -- not "this camera detects nothing". Register the full canonical set in
    -- that case, mirroring the NVR side's "widest safe set on failure"
    -- fallback; a camera in this state still receives detections through the
    -- NVR's wildcard MQTT subscriptions, and under-registering means those
    -- get recorded but never rendered in the Control4 app (final-fix Finding
    -- B). When real labels are supplied, keep the precise per-camera set.
    if objectLabels and #objectLabels > 0 then
        for _, l in ipairs(objectLabels) do
            local info = labelInfo(l, "object")
            addType(info.detected)
            addType(info.left)
        end
    else
        for _, info in pairs(OBJECT_LABELS) do
            addType(info.detected)
            addType(info.left)
        end
    end
    if audioLabels and #audioLabels > 0 then
        for _, l in ipairs(audioLabels) do
            local info = labelInfo(l, "audio")
            addType("Audio: " .. info.friendly)
        end
    else
        for _, info in pairs(AUDIO_LABELS) do
            addType("Audio: " .. info.friendly)
        end
    end

    local typeList = ""
    for _, t in ipairs(types) do
        typeList = typeList .. '<type name="' .. C4:XmlEscapeString(t) .. '"/>'
    end

    local xml = '<events>'
        .. '<device id="' .. proxyDeviceId .. '"/>'
        .. '<categories><category name="' .. HISTORY_CATEGORY .. '">'
        .. '<subcategories><subcategory name="' .. HISTORY_SUBCATEGORY .. '">'
        .. '<types>' .. typeList .. '</types>'
        .. '</subcategory></subcategories>'
        .. '</category></categories></events>'

    local result = C4:RegisterEvents(xml)
    if result == 0 then
        log(LOG_INFO, "Registered notification events for device " .. proxyDeviceId)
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

            local objL = splitLabels(tParams.object_labels)
            local audL = splitLabels(tParams.audio_labels)
            log(LOG_DEBUG, "Labels for this camera — objects: " .. tostring(tParams.object_labels)
                .. " | audio: " .. tostring(tParams.audio_labels))
            -- Keep the set across a restart (#30). Stored as the CSV that came
            -- over the wire, so what is restored is exactly what was sent.
            C4:PersistSetValue(PERSIST_OBJECT_LABELS, tostring(tParams.object_labels or ""))
            C4:PersistSetValue(PERSIST_AUDIO_LABELS,  tostring(tParams.audio_labels or ""))
            registerNotificationEvents(objL, audL)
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
    elseif sCommand == "FRIGATE_STATE" then
        handleStateChange(tParams or {})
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
    end
end

------------------------------------------------------------------------
-- Lifecycle
------------------------------------------------------------------------

function OnDriverLateInit()
    C4:UpdateProperty(PROP_VERSION, C4:GetDriverConfigInfo("version") or "23")

    -- Initialize variables for Composer programming
    initVariables()

    -- Register events for push notification support, using the label set the
    -- NVR last sent us (#30). Nothing resends it on a solo camera restart, so
    -- without this the registration would fall back to the canonical set and
    -- drop this camera's non-canonical labels until a manual Composer action.
    -- An absent value keeps the previous behaviour: no labels, so the full
    -- canonical set is registered.
    local objCsv = C4:PersistGetValue(PERSIST_OBJECT_LABELS)
    local audCsv = C4:PersistGetValue(PERSIST_AUDIO_LABELS)
    if (objCsv and objCsv ~= "") or (audCsv and audCsv ~= "") then
        log(LOG_INFO, "Restored labels from persisted config — objects: "
            .. tostring(objCsv) .. " | audio: " .. tostring(audCsv))
    end
    registerNotificationEvents(splitLabels(objCsv), splitLabels(audCsv))

    -- Update proxy with current config (address, ports, stream URLs)
    updateProxy()
end

function OnDriverDestroyed()
    -- Variables are cleaned up automatically by the system
end
