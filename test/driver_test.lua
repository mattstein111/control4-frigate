-- Standalone regression harness for the Frigate camera driver.
--
-- Mocks the DriverWorks C4 API with the behaviours observed on real hardware
-- (OS 3.4.3), so that the bugs fixed in v0.8.12-v0.8.15 cannot regress:
--   * C4:AddVariable returns a BOOLEAN, not a variable id (issue #27)
--   * C4:SetVariable raises unless the identifier is a number/string (#27)
--   * C4:RecordHistory does NOT store when passed the metadata table (#24)
--   * Navigator only renders history matching a C4:RegisterEvents registration (#24)
--
-- Usage: lua test/driver_test.lua camera-driver/driver.lua
-- Exit code 0 = all pass, 1 = one or more failures.

local driverPath = arg[1] or error("usage: lua test/driver_test.lua <driver.lua>")

vars, events, history, props = {}, {}, {}, {}
registeredCategory, registeredSubcategory, registeredTypes = nil, nil, {}

-- When true, the metadata-table form of RecordHistory does not store, as on
-- OS 3.4.3. Flip to false to model firmware that accepts it.
rejectTable = true

C4 = {}
function C4:AddVariable(name, value, vtype)
    assert(type(name) == "string", "AddVariable name must be a string")
    vars[name] = value
    addedVars[#addedVars + 1] = name
    return true                      -- firmware returns a boolean, NOT an id
end
function C4:SetVariable(id, value)
    if type(id) ~= "number" and type(id) ~= "string" then
        error("identifier should be a number/string", 2)
    end
    if vars[id] == nil then error("unknown variable: " .. tostring(id), 2) end
    vars[id] = value
end
function C4:FireEvent(name) events[#events + 1] = name end
function C4:RecordHistory(severity, etype, category, subcategory, meta)
    if meta ~= nil and rejectTable then return nil end
    history[#history + 1] = {severity = severity, etype = etype, category = category,
                             subcategory = subcategory, meta = meta}
    return "hist-evnt-recd-uuid"
end
function C4:RegisterEvents(xml)
    registeredCategory    = xml:match('<category name="([^"]+)"')
    registeredSubcategory = xml:match('<subcategory name="([^"]+)"')
    for t in xml:gmatch('<type name="([^"]+)"') do registeredTypes[t] = true end
    return 0
end
function C4:UpdateProperty(name, value) props[name] = value end
-- Persisted store survives a driver reload, exactly as PersistSetValue does
-- on a controller; the restart test below relies on that (#30).
persisted = {}
function C4:PersistSetValue(key, value) persisted[key] = value end
function C4:PersistGetValue(key) return persisted[key] end
function C4:GetProxyDevices() return {[827] = "camera"} end
-- History registers against the bound camera proxy, not the proxy list.
boundConsumerDevices = { [827] = "camera" }
function C4:GetBoundConsumerDevices(deviceId, binding) return boundConsumerDevices end
function C4:GetDeviceID() return 1586 end
function C4:XmlEscapeString(s) return s end
function C4:ErrorLog(msg) end
function C4:AddDynamicBinding() end
function C4:SendToProxy() end
-- Timeline agent. `timelineAgentId` nil models a system where the agent was
-- never installed, which is the common case and must stay a silent no-op.
timelineAgentId   = nil
timelinePayloads  = {}
timelineReply     = "<success>true</success>"
sentToDevice      = {}

function C4:GetDevicesByC4iName(name)
    if name == "history.c4i" or name == "history.c4z" then
        if not historyAgentDeviceId then return {} end
        return { [historyAgentDeviceId] = "History" }
    end
    if name == "agent-timeline.c4z" then
        if not timelineAgentId then return {} end
        return { [timelineAgentId] = "Timeline" }
    end
    if name == "frigate-camera.c4z" then
        return { [1586] = "Frigate Camera" }   -- matches GetDeviceID()
    end
    return {}
end
-- Records the plaintext so a test can assert on the payload the driver built,
-- and returns something that is clearly not the plaintext.
lastBase64Plain = nil
function C4:Base64Encode(str) lastBase64Plain = str; return "B64(" .. #str .. ")" end
function C4:GetDeviceDisplayName(id) return "Back Yard" end
function C4:SendToDevice(id, cmd, params)
    sentToDevice[#sentToDevice + 1] = { id = id, cmd = cmd, params = params }
    if cmd == "SetPastEvent" then
        timelinePayloads[#timelinePayloads + 1] = lastBase64Plain
        return timelineReply
    end
    if cmd == "SET_METADATA_ON_RECORD" then
        agentMetadata[#agentMetadata + 1] = params
    end
end
function C4:urlEncode(s) return s end
-- History agent. nil models a project without one, where entries must still
-- be recorded, just without a picture.
historyAgentDeviceId = nil
agentRecords         = {}   -- RECORD_HISTORICAL_EVENT calls
agentMetadata        = {}   -- SET_METADATA_ON_RECORD calls
agentUuidSeq         = 0
agentRejects         = false

-- urlGet is answered synchronously here; the driver must not assume either.
urlGetCalls   = {}
urlGetStatus  = 200
urlGetBody    = "\255\216" .. string.rep("j", 400)   -- JPEG magic + filler
function C4:urlGet(url, headers, verifySsl, callback)
    urlGetCalls[#urlGetCalls + 1] = url
    if callback then callback(1, urlGetBody, urlGetStatus, {}, nil) end
    return 1
end
function C4:SendUIRequest(deviceId, command, params)
    if command ~= "RECORD_HISTORICAL_EVENT" then return nil end
    if agentRejects then return nil end
    agentRecords[#agentRecords + 1] = { deviceId = deviceId, params = params }
    agentUuidSeq = agentUuidSeq + 1
    return "<uuid>rec-" .. agentUuidSeq .. "</uuid>"
end
function C4:ParseXml(xml)
    local v = tostring(xml):match("<uuid>([^<]+)</uuid>")
    if v then return { Name = "uuid", Value = v } end
    return nil
end
function C4:GetDevicesByName(name) return {} end
function C4:GetDriverFileDirectory() return filesWrittenDir end
filesWritten    = {}
filesWrittenDir = "/tmp/c4-driver-test"
function C4:GetDriverConfigInfo() return "" end
function C4:AllowExecuteDeviceCommand() end
-- Timer callbacks are recorded so a test can run them; the driver looks for
-- agents again on a timer because they are not always up when it loads.
timerCallbacks = {}
function C4:SetTimer(ms, fn)
    if type(fn) == "function" then timerCallbacks[#timerCallbacks + 1] = fn end
    return #timerCallbacks
end
function runTimers()
    local pending = timerCallbacks
    timerCallbacks = {}
    for _, fn in ipairs(pending) do fn() end
end
function C4:KillTimer() end
function C4:GetTime() return "12:00:00" end
function C4:UpdateBoundDevice() end
-- Persisted values survive a simulated restart; addedVars records the order
-- variables are created in, which is what Composer's variable IDs follow.
persisted, addedVars = {}, {}
function C4:PersistSetValue(k, v) persisted[k] = v end
function C4:PersistGetValue(k) return persisted[k] end

Properties = {
    ["Camera Name"]  = "bbq",
    ["Frigate Host"] = "192.168.1.50",
    ["Log Level"]    = "1 - Error",
    ["Log Mode"]     = "Off",
}

local realWrite = io.write
print = function() end               -- silence driver logging during load
dofile(driverPath)
OnDriverLateInit()

local failures = 0
function check(desc, ok, detail)
    realWrite(string.format("%-58s %s\n", desc, ok and "PASS" or ("FAIL  " .. tostring(detail))))
    if not ok then failures = failures + 1 end
end

-- In production the NVR driver pushes SET_FRIGATE_CONFIG (and this camera's
-- labels) as soon as it pairs — before Frigate can emit any detection event
-- for it. Registration is now per-camera (#28, #29), so simulate that same
-- ordering here; otherwise the checks below would be asserting registration
-- of types this camera was never told it has.
pcall(ExecuteCommand, "SET_FRIGATE_CONFIG", {
    host = Properties["Frigate Host"], camera_name = Properties["Camera Name"], use_sub_stream = "Yes",
    object_labels = "person", audio_labels = "fire_alarm",
})

------------------------------------------------------------------------
-- Person detected: variables, events, history, Last Event
------------------------------------------------------------------------
-- This block guards the OS 3.4.3 C4:RecordHistory behaviour from #24, so it
-- switches object detections on explicitly rather than relying on a default.
Properties["Record Object Detections"] = "Yes"
events, history = {}, {}
local ok, err = pcall(ExecuteCommand, "FRIGATE_DETECTION",
    { object_type = "person", count = 1, event_type = "new" })

check("handleDetection(person, new) does not raise", ok, err)
check("PERSON_DETECTED == true", vars.PERSON_DETECTED == "true", vars.PERSON_DETECTED)
check("PERSON_COUNT == 1", vars.PERSON_COUNT == "1", vars.PERSON_COUNT)
check("PERSON_LAST_SEEN populated", (vars.PERSON_LAST_SEEN or "") ~= "")

local fired = {}
for _, e in ipairs(events) do fired[e] = true end
check("fired 'Person Detected'", fired["Person Detected"] == true)
check("fired 'Object Detected'", fired["Object Detected"] == true)

local h = history[1]
check("recorded a history entry", h ~= nil)
check("history severity == Info", h and h.severity == "Info", h and h.severity)
check("history type is Control4's own 'Person'", h and h.etype == "Person", h and h.etype)
check("history category == 'Cameras'", h and h.category == "Cameras", h and h.category)
check("history subcategory is Control4's own 'IP Camera'",
      h and h.subcategory == "IP Camera", h and h.subcategory)
check("stored via the plain four-argument form", h and h.meta == nil, h and type(h.meta))
check("recorded category matches RegisterEvents",
      h and h.category == registeredCategory, registeredCategory)
check("recorded subcategory matches RegisterEvents",
      h and h.subcategory == registeredSubcategory, registeredSubcategory)
check("recorded type is a registered type",
      h and registeredTypes[h.etype] == true, h and h.etype)
check("Last Event property updated", (props["Last Event"] or "") ~= "")

------------------------------------------------------------------------
-- Person left
------------------------------------------------------------------------
events = {}
ok, err = pcall(ExecuteCommand, "FRIGATE_DETECTION",
    { object_type = "person", count = 0, event_type = "end" })
fired = {}
for _, e in ipairs(events) do fired[e] = true end
check("handleDetection(person, end) does not raise", ok, err)
check("PERSON_DETECTED == false", vars.PERSON_DETECTED == "false", vars.PERSON_DETECTED)
check("fired 'Person Left'", fired["Person Left"] == true)

------------------------------------------------------------------------
-- Motion, delivered as the string "True" the way C4 serialises it
------------------------------------------------------------------------
events = {}
ok, err = pcall(ExecuteCommand, "FRIGATE_MOTION", { active = "True" })
fired = {}
for _, e in ipairs(events) do fired[e] = true end
check("handleMotion(active='True') does not raise", ok, err)
check("MOTION_DETECTED == true", vars.MOTION_DETECTED == "true", vars.MOTION_DETECTED)
check("fired 'Motion Detected'", fired["Motion Detected"] == true)

events = {}
ok, err = pcall(ExecuteCommand, "FRIGATE_MOTION", { active = "false" })
fired = {}
for _, e in ipairs(events) do fired[e] = true end
check("handleMotion(active='false') does not raise", ok, err)
check("MOTION_DETECTED == false", vars.MOTION_DETECTED == "false", vars.MOTION_DETECTED)
check("fired 'Motion Stopped'", fired["Motion Stopped"] == true)

------------------------------------------------------------------------
-- Audio, loitering, health
------------------------------------------------------------------------
ok, err = pcall(ExecuteCommand, "FRIGATE_AUDIO", { audio_type = "speech" })
check("handleAudio(speech) does not raise", ok, err)
check("SPEECH_LAST_HEARD populated", (vars.SPEECH_LAST_HEARD or "") ~= "")

ok, err = pcall(ExecuteCommand, "FRIGATE_LOITERING", { zone = "driveway" })
check("handleLoitering does not raise", ok, err)
check("LOITERING_DETECTED == true", vars.LOITERING_DETECTED == "true", vars.LOITERING_DETECTED)

ok, err = pcall(ExecuteCommand, "FRIGATE_HEALTH", { online = false })
check("handleHealth does not raise", ok, err)
check("CAMERA_ONLINE == false", vars.CAMERA_ONLINE == "false", vars.CAMERA_ONLINE)

------------------------------------------------------------------------
-- FRIGATE_EVENT caches the last event (#25)
------------------------------------------------------------------------
ok, err = pcall(ExecuteCommand, "FRIGATE_EVENT",
    { event_id = "1755012345.678901-abc123", has_snapshot = true, label = "person" })
check("FRIGATE_EVENT does not raise", ok, err)

local le = __lastEvent()
check("cached the event id", le.id == "1755012345.678901-abc123", le.id)
check("cached hasSnapshot", le.hasSnapshot == true, tostring(le.hasSnapshot))
check("stamped a timestamp", type(le.timestamp) == "number" and le.timestamp > 0, le.timestamp)

-- has_snapshot arrives as the STRING "false" over SendToDevice, which is
-- truthy in Lua — the classic C4 serialisation trap.
ok, err = pcall(ExecuteCommand, "FRIGATE_EVENT",
    { event_id = "1755000000.0-nosnap", has_snapshot = "false", label = "car" })
le = __lastEvent()
check("string 'false' has_snapshot treated as false", le.hasSnapshot == false,
      tostring(le.hasSnapshot))

-- A missing event_id must not clobber the cache.
pcall(ExecuteCommand, "FRIGATE_EVENT", { has_snapshot = true })
le = __lastEvent()
check("missing event_id leaves the cache intact", le.id == "1755000000.0-nosnap", le.id)

------------------------------------------------------------------------
-- Notification attachment URL selection (#25)
------------------------------------------------------------------------
-- height, not h: Frigate has no `h` parameter and ignores it silently.
local EVENT_URL = "http://192.168.1.50:5000/api/events/1755012345.678901-abc123/snapshot.jpg?bbox=1&height=480"
local LIVE_URL  = "http://192.168.1.50:5000/api/bbq/latest.jpg"

local function setEvent(id, hasSnapshot, ageSeconds)
    local le = __lastEvent()
    le.id, le.hasSnapshot = id, hasSnapshot
    le.timestamp = os.time() - (ageSeconds or 0)
end

Properties["Notification Image Freshness (seconds)"] = "60"

setEvent("1755012345.678901-abc123", true, 0)
check("fresh event returns the event snapshot URL",
      GetNotificationAttachmentURL(1001, {}) == EVENT_URL, GetNotificationAttachmentURL(1001, {}))

setEvent("1755012345.678901-abc123", true, 60)
check("event exactly at the window is still fresh",
      GetNotificationAttachmentURL(1001, {}) == EVENT_URL, GetNotificationAttachmentURL(1001, {}))

setEvent("1755012345.678901-abc123", true, 61)
check("event past the window falls back to live",
      GetNotificationAttachmentURL(1001, {}) == LIVE_URL, GetNotificationAttachmentURL(1001, {}))

setEvent("1755012345.678901-abc123", false, 0)
check("event without a snapshot falls back to live",
      GetNotificationAttachmentURL(1001, {}) == LIVE_URL, GetNotificationAttachmentURL(1001, {}))

setEvent(nil, false, 0)
check("no event at all falls back to live",
      GetNotificationAttachmentURL(1001, {}) == LIVE_URL, GetNotificationAttachmentURL(1001, {}))

Properties["Notification Image Freshness (seconds)"] = "Off"
setEvent("1755012345.678901-abc123", true, 0)
check("freshness Off always returns live",
      GetNotificationAttachmentURL(1001, {}) == LIVE_URL, GetNotificationAttachmentURL(1001, {}))

Properties["Notification Image Freshness (seconds)"] = nil
setEvent("1755012345.678901-abc123", true, 0)
check("absent property defaults to 60s and uses the event",
      GetNotificationAttachmentURL(1001, {}) == EVENT_URL, GetNotificationAttachmentURL(1001, {}))

Properties["Notification Image Freshness (seconds)"] = "60"
local savedHost = Properties["Frigate Host"]
Properties["Frigate Host"] = ""
check("unset host returns empty string", GetNotificationAttachmentURL(1001, {}) == "")
Properties["Frigate Host"] = savedHost

------------------------------------------------------------------------
-- Canonical label mapping and the generic path (#28, #29)
------------------------------------------------------------------------
check("friendlyLabel title-cases every word", friendlyLabel("fire_hydrant") == "Fire Hydrant",
      friendlyLabel("fire_hydrant"))
check("friendlyLabel handles a single word", friendlyLabel("bicycle") == "Bicycle")

local gi = labelInfo("glass", "audio")
check("glass maps to Audio: Glass Breaking", gi.event == "Audio: Glass Breaking", gi.event)
check("glass uses the glass-breaking variable", gi.var == "GLASS_BREAKING_LAST_HEARD", gi.var)
local sh = labelInfo("shatter", "audio")
check("shatter shares the glass event", sh.event == "Audio: Glass Breaking", sh.event)
check("shatter shares the glass variable", sh.var == "GLASS_BREAKING_LAST_HEARD", sh.var)
local ca = labelInfo("car_alarm", "audio")
check("car_alarm is its own event", ca.event == "Audio: Car Alarm", ca.event)
check("car_alarm has its own variable", ca.var == "CAR_ALARM_LAST_HEARD", ca.var)

check("removed label siren is no longer mapped", labelInfo("siren", "audio").event == "Audio Detected",
      labelInfo("siren", "audio").event)
local unk = labelInfo("didgeridoo", "audio")
check("unmapped audio falls back to the generic event", unk.event == "Audio Detected", unk.event)
check("unmapped audio has a friendly name", unk.friendly == "Didgeridoo", unk.friendly)
check("unmapped audio has no variable", unk.var == nil)

local bike = labelInfo("bicycle", "object")
check("unmapped object gets a generated detected name", bike.detected == "Bicycle Detected", bike.detected)
check("unmapped object gets a generated left name", bike.left == "Bicycle Left", bike.left)
check("unmapped object has no variables", bike.var_bool == nil and bike.var_seen == nil)

-- Title-case regression: fire_alarm history must match its registration exactly.
events, history = {}, {}
pcall(ExecuteCommand, "FRIGATE_AUDIO", { audio_type = "fire_alarm" })
local fh = history[1]
check("fire_alarm is recorded as Control4's Smoke Alarm", fh and fh.etype == "Smoke Alarm", fh and fh.etype)
check("fire_alarm history type is registered", fh and registeredTypes[fh.etype] == true, fh and fh.etype)

-- An unmapped object must reach the generic branch that was previously dead code.
events, history = {}, {}
pcall(ExecuteCommand, "FRIGATE_DETECTION",
      { object_type = "bicycle", count = 1, event_type = "new" })
local fired = {}
for _, e in ipairs(events) do fired[e] = true end
check("unmapped object fires the generic event", fired["Object Detected"] == true)
check("bicycle is recorded as Control4's Vehicle",
      history[1] and history[1].etype == "Vehicle", history[1] and history[1].etype)
check("its history type is registered",
      history[1] and registeredTypes[history[1].etype] == true, history[1] and history[1].etype)

-- A label nothing maps still reaches the history, as Motion rather than as a
-- type of our own invention that Navigator would list without the picture.
events, history = {}, {}
pcall(ExecuteCommand, "FRIGATE_DETECTION",
      { object_type = "fire_hydrant", count = 1, event_type = "new" })
check("an unmapped object is recorded as Motion",
      history[1] and history[1].etype == "Motion", history[1] and history[1].etype)

------------------------------------------------------------------------
-- Package and car alarm (#28, #29)
------------------------------------------------------------------------
events, history = {}, {}
local okp = pcall(ExecuteCommand, "FRIGATE_DETECTION",
    { object_type = "package", count = 1, event_type = "new" })
check("package detection does not raise", okp)
check("PACKAGE_DETECTED set true", vars.PACKAGE_DETECTED == "true", vars.PACKAGE_DETECTED)
check("PACKAGE_LAST_SEEN populated", (vars.PACKAGE_LAST_SEEN or "") ~= "")
local pf = {}
for _, e in ipairs(events) do pf[e] = true end
check("fires Package Detected", pf["Package Detected"] == true)
check("also fires Object Detected", pf["Object Detected"] == true)
check("package history type is Control4's Package",
      history[1] and history[1].etype == "Package", history[1] and history[1].etype)

events, history = {}, {}
pcall(ExecuteCommand, "FRIGATE_DETECTION", { object_type = "package", count = 0, event_type = "end" })
pf = {}
for _, e in ipairs(events) do pf[e] = true end
check("PACKAGE_DETECTED set false", vars.PACKAGE_DETECTED == "false", vars.PACKAGE_DETECTED)
check("fires Package Left", pf["Package Left"] == true)

events, history = {}, {}
pcall(ExecuteCommand, "FRIGATE_AUDIO", { audio_type = "car_alarm" })
pf = {}
for _, e in ipairs(events) do pf[e] = true end
check("fires Audio: Car Alarm", pf["Audio: Car Alarm"] == true)
check("CAR_ALARM_LAST_HEARD populated", (vars.CAR_ALARM_LAST_HEARD or "") ~= "")
-- A car alarm is a security event (#28), so Burglar Alarm, not Car Horn.
check("car alarm history type is Control4's Burglar Alarm",
      history[1] and history[1].etype == "Burglar Alarm", history[1] and history[1].etype)

-- Removed events must no longer be registered by the static set.
check("Audio: Siren is no longer registered", registeredTypes["Audio: Siren"] == nil)
check("Audio: Car Horn is no longer registered", registeredTypes["Audio: Car Horn"] == nil)
check("Audio: Music is no longer registered", registeredTypes["Audio: Music"] == nil)

-- History types are Control4's camera vocabulary, so none of the removed
-- "Audio: *" names can come back through the registration either.

------------------------------------------------------------------------
-- History registration: Control4's camera vocabulary, whatever the labels
------------------------------------------------------------------------
-- Navigator shows the picture only for Control4's own camera event types
-- under its IP Camera subcategory, so every camera registers that one fixed
-- set and Frigate's labels map onto it. Labels no longer decide what is
-- registered, which is also why registration cannot be lost on a restart
-- (#30): there is nothing per-camera left to lose.
VOCABULARY = { "Person", "Vehicle", "Animal", "Package", "Face", "License Plate",
               "Motion", "Smoke Alarm", "CO Alarm", "Siren", "Baby Cry",
               "Speaking", "Burglar Alarm", "Car Horn", "Dog Bark",
               "Glass Break", "Porch Ring" }
function registersVocabulary()
    for _, v in ipairs(VOCABULARY) do
        if not registeredTypes[v] then return false, v end
    end
    return true
end

check("registers Control4's camera vocabulary", registersVocabulary())
check("registration category is Cameras", registeredCategory == "Cameras", registeredCategory)
check("registration subcategory is Control4's IP Camera",
      registeredSubcategory == "IP Camera", registeredSubcategory)

-- A narrow label list from the NVR leaves the full set in place.
pcall(ExecuteCommand, "SET_FRIGATE_CONFIG", {
    host = "192.168.1.50", camera_name = "front_door", use_sub_stream = "Yes",
    object_labels = "bicycle,person", audio_labels = "bark",
})
check("a narrow label list does not narrow the registration", registersVocabulary())

-- Every label the NVR can forward is recorded under a type that is
-- registered -- the invariant whose breach was #24.
for label in pairs(OBJECT_LABELS) do
    events, history = {}, {}
    pcall(ExecuteCommand, "FRIGATE_DETECTION", { object_type = label, count = 1, event_type = "new" })
    check("object '" .. label .. "' is recorded under a registered type",
          history[1] and registeredTypes[history[1].etype] == true, history[1] and history[1].etype)
    pcall(ExecuteCommand, "FRIGATE_DETECTION", { object_type = label, count = 0, event_type = "end" })
end
for label in pairs(AUDIO_LABELS) do
    events, history = {}, {}
    pcall(ExecuteCommand, "FRIGATE_AUDIO", { audio_type = label })
    check("audio '" .. label .. "' is recorded under a registered type",
          history[1] and registeredTypes[history[1].etype] == true, history[1] and history[1].etype)
end

------------------------------------------------------------------------
-- History category switches
------------------------------------------------------------------------
local function historyTypes()
    local t = {}
    for _, h in ipairs(history) do t[h.etype] = true end
    return t
end

-- Start from the defaults: earlier sections set some of these.
for _, sw in ipairs({ "Record Object Detections", "Record Motion Events",
                      "Record Zone Events", "Record Audio Events", "Record Camera Status" }) do
    Properties[sw] = nil
end

-- Motion is the reason these switches exist: frigate/<camera>/motion toggles
-- constantly, so every transition used to land in the history.
events, history = {}, {}
ExecuteCommand("FRIGATE_MOTION", { active = true })
ExecuteCommand("FRIGATE_MOTION", { active = false })
check("motion is not recorded by default", #history == 0, #history)

local firedMotion = {}
for _, e in ipairs(events) do firedMotion[e] = true end
check("suppressing motion history still fires the Composer event",
      firedMotion["Motion Detected"] == true)

Properties["Record Motion Events"] = "Yes"
history = {}
ExecuteCommand("FRIGATE_MOTION", { active = true })
check("motion is recorded once switched on",
      historyTypes()["Motion"] == true, #history)
ExecuteCommand("FRIGATE_MOTION", { active = false })
Properties["Record Motion Events"] = nil

-- Object detections and zone events default off: a review incident already
-- covers them in the history, and the transitions reach the Timeline.
history = {}
ExecuteCommand("FRIGATE_DETECTION", { object_type = "person", count = 1, event_type = "new" })
check("object detections do not reach the history by default",
      #history == 0, #history)
ExecuteCommand("FRIGATE_DETECTION", { object_type = "person", count = 0, event_type = "end" })

Properties["Record Object Detections"] = "Yes"
history = {}
ExecuteCommand("FRIGATE_DETECTION", { object_type = "person", count = 1, event_type = "new" })
check("object detections record once switched on",
      historyTypes()["Person"] == true, #history)
ExecuteCommand("FRIGATE_DETECTION", { object_type = "person", count = 0, event_type = "end" })

-- An unmapped label is recorded as Motion, and must follow the objects
-- switch rather than the motion one.
history = {}
ExecuteCommand("FRIGATE_DETECTION", { object_type = "fire_hydrant", count = 1, event_type = "new" })
check("an unmapped object follows the objects switch, not motion's",
      historyTypes()["Motion"] == true, #history)
ExecuteCommand("FRIGATE_DETECTION", { object_type = "fire_hydrant", count = 0, event_type = "end" })
Properties["Record Object Detections"] = "No"
history = {}
ExecuteCommand("FRIGATE_DETECTION", { object_type = "fire_hydrant", count = 1, event_type = "new" })
check("and is suppressed with the other objects", #history == 0, #history)
ExecuteCommand("FRIGATE_DETECTION", { object_type = "fire_hydrant", count = 0, event_type = "end" })
Properties["Record Object Detections"] = nil

history = {}
ExecuteCommand("FRIGATE_ZONE", { zone = "driveway", object_type = "person", count = 1 })
check("zone events do not reach the history by default", #history == 0, #history)

Properties["Record Zone Events"] = "Yes"
history = {}
ExecuteCommand("FRIGATE_ZONE", { zone = "driveway", object_type = "person", count = 0 })
check("zone events record once switched on",
      historyTypes()["Person"] == true, #history)
Properties["Record Zone Events"] = nil

-- Audio and camera status are discrete and rare, so they stay on.
history = {}
ExecuteCommand("FRIGATE_AUDIO", { audio_type = "fire_alarm" })
check("audio records by default", historyTypes()["Smoke Alarm"] == true, #history)
Properties["Record Audio Events"] = "No"
history = {}
ExecuteCommand("FRIGATE_AUDIO", { audio_type = "fire_alarm" })
check("audio can be switched off", #history == 0, #history)
Properties["Record Audio Events"] = nil

history = {}
ExecuteCommand("FRIGATE_HEALTH", { online = false })
check("camera status records by default", #history > 0, #history)
Properties["Record Camera Status"] = "No"
history = {}
ExecuteCommand("FRIGATE_HEALTH", { online = true })
check("camera status can be switched off", #history == 0, #history)
Properties["Record Camera Status"] = nil

-- A switch gates what is written, never what Navigator can display: the
-- registration covers every type whatever the switches say, so turning one
-- back on needs no reload.
check("the motion type stays registered while suppressed",
      registeredTypes["Motion"] == true)
check("the object types stay registered",
      registeredTypes["Person"] and registeredTypes["Vehicle"]
      and registeredTypes["Animal"] and registeredTypes["Package"])
check("the audio types stay registered",
      registeredTypes["Speaking"] and registeredTypes["Glass Break"]
      and registeredTypes["Siren"] and registeredTypes["Smoke Alarm"])
check("no type of our own invention is registered",
      registeredTypes["Person Detected"] == nil
      and registeredTypes["Audio: Speech"] == nil
      and registeredTypes["Review Alert"] == nil)

------------------------------------------------------------------------
-- Review segments, as the NVR forwards them
------------------------------------------------------------------------
function review(t)
    local p = {
        id = t.id or "rev1", review_type = t.review_type or "end",
        severity = t.severity or "alert",
        start_time = t.start_time or 1755012345,
        objects = t.objects or "person", sub_labels = t.sub_labels or "",
        title = t.title or "", summary = t.summary or "",
        threat_level = t.threat_level or 0,
        detections = t.detections or "",
        replay = t.replay or "false",
    }
    ExecuteCommand("FRIGATE_REVIEW", p)
end

------------------------------------------------------------------------
-- Timeline agent reporting
------------------------------------------------------------------------
-- No agent installed: the common case, and it must stay silent.
timelineAgentId, timelinePayloads = nil, {}
history = {}
Properties["Record Object Detections"] = "Yes"
local okNoAgent = pcall(ExecuteCommand, "FRIGATE_DETECTION",
    { object_type = "person", count = 1, event_type = "new" })
Properties["Record Object Detections"] = nil
check("a missing Timeline agent does not raise", okNoAgent)
check("a missing Timeline agent sends nothing", #timelinePayloads == 0, #timelinePayloads)
check("a missing Timeline agent still records history", #history > 0, #history)
check("status says the agent is not installed",
      (props["Timeline Status"] or ""):find("no Timeline agent") ~= nil,
      props["Timeline Status"])

-- Agent present.
timelineAgentId, timelinePayloads = 4242, {}
OnDriverLateInit()
check("the driver schedules a second look for the agent", #timerCallbacks > 0)
runTimers()                          -- the agent came up after the driver did
check("the retry finds an agent that appeared late",
      (props["Timeline Status"] or ""):find("agent 4242") ~= nil,
      props["Timeline Status"])

-- The split: object detections clutter the history but suit the Timeline,
-- so by default they reach one and not the other.
timelinePayloads, history = {}, {}
ExecuteCommand("FRIGATE_DETECTION", { object_type = "person", count = 1, event_type = "new" })
check("an object detection reaches the Timeline, not the history",
      #history == 0 and #timelinePayloads == 1,
      ("history=%d timeline=%d"):format(#history, #timelinePayloads))
check("the Timeline entry names the object",
      (timelinePayloads[1] or ""):find('"displayName":"Person detected"') ~= nil,
      timelinePayloads[1])

-- Arrivals only: "Person left" on a timeline says nothing.
timelinePayloads = {}
ExecuteCommand("FRIGATE_DETECTION", { object_type = "person", count = 0, event_type = "end" })
check("a departure is not put on the Timeline", #timelinePayloads == 0,
      #timelinePayloads)

-- It has its own switch, independent of the history switches.
Properties["Timeline Object Detections"] = "No"
timelinePayloads = {}
ExecuteCommand("FRIGATE_DETECTION", { object_type = "car", count = 1, event_type = "new" })
check("Timeline object detections can be switched off alone",
      #timelinePayloads == 0, #timelinePayloads)
Properties["Timeline Object Detections"] = nil

-- Turning them on in the history must not remove them from the Timeline.
Properties["Record Object Detections"] = "Yes"
timelinePayloads, history = {}, {}
ExecuteCommand("FRIGATE_DETECTION", { object_type = "dog", count = 1, event_type = "new" })
check("the two destinations are independent",
      #history == 1 and #timelinePayloads == 1,
      ("history=%d timeline=%d"):format(#history, #timelinePayloads))
Properties["Record Object Detections"] = nil

------------------------------------------------------------------------
-- Review segments drive the Timeline
------------------------------------------------------------------------
-- An ended review is held for its summary rather than reported at once.
Properties["Review Summary Wait (seconds)"] = "45"
timelinePayloads, timerCallbacks = {}, {}
review({ id = "rev-hold" })
check("an ended review is not reported immediately", #timelinePayloads == 0)
check("it is held on a timer", #timerCallbacks > 0)

-- The summary arrives before the wait expires: its title is what gets used.
review({ id = "rev-hold", review_type = "genai", title = "Person taking out trash" })
check("the summary is reported as soon as it lands", #timelinePayloads == 1,
      #timelinePayloads)
check("the GenAI title is the Timeline label",
      (timelinePayloads[1] or ""):find('"displayName":"Person taking out trash"') ~= nil,
      timelinePayloads[1])
check("the entry is stamped with the review's own start time, not now",
      (timelinePayloads[1] or ""):find('"timestamp":1755012345') ~= nil,
      timelinePayloads[1])

-- The held timer still fires afterwards; it must not report a second time.
runTimers()
check("the expired hold does not double-report", #timelinePayloads == 1,
      #timelinePayloads)

-- A repeat of the same review id is ignored.
review({ id = "rev-hold", review_type = "genai", title = "Person taking out trash" })
check("a repeated review id is reported once", #timelinePayloads == 1,
      #timelinePayloads)

-- No summary arrives: the object list is the label.
timelinePayloads, timerCallbacks = {}, {}
review({ id = "rev-nogenai", objects = "person, car" })
runTimers()
check("without a summary the object list is used", #timelinePayloads == 1,
      #timelinePayloads)
check("the object list is the Timeline label, tidied",
      (timelinePayloads[1] or ""):find('"displayName":"Person, Car"') ~= nil,
      timelinePayloads[1])

-- A recognised face is worth naming.
timelinePayloads, timerCallbacks = {}, {}
review({ id = "rev-sub", objects = "person", sub_labels = "Joe" })
runTimers()
check("a sub label is named alongside the object",
      (timelinePayloads[1] or ""):find('"displayName":"Joe %(Person%)"') ~= nil,
      timelinePayloads[1])

-- Detections are below the bar by default.
timelinePayloads, timerCallbacks = {}, {}
review({ id = "rev-det", severity = "detection" })
runTimers()
check("a review detection is skipped under 'Alerts only'",
      #timelinePayloads == 0, #timelinePayloads)

Properties["Review Severity"] = "Alerts and detections"
timelinePayloads, timerCallbacks = {}, {}
review({ id = "rev-det2", severity = "detection" })
runTimers()
check("a review detection is reported when both are wanted",
      #timelinePayloads == 1, #timelinePayloads)
Properties["Review Severity"] = nil

-- Wait Off reports the moment the review ends.
Properties["Review Summary Wait (seconds)"] = "Off"
timelinePayloads, timerCallbacks = {}, {}
review({ id = "rev-nowait" })
check("wait Off reports without holding", #timelinePayloads == 1, #timelinePayloads)
Properties["Review Summary Wait (seconds)"] = "45"

-- A review with no id cannot be deduplicated, so it is dropped.
timelinePayloads, timerCallbacks = {}, {}
local okNoId = pcall(ExecuteCommand, "FRIGATE_REVIEW", { severity = "alert" })
check("a review without an id is dropped rather than raising", okNoId)
check("a review without an id reports nothing", #timelinePayloads == 0)

-- Its own master switch still wins.
Properties["Timeline Reporting"] = "No"
timelinePayloads, timerCallbacks = {}, {}
review({ id = "rev-off", review_type = "genai", title = "Someone at the door" })
check("Timeline Reporting = No suppresses review reporting",
      #timelinePayloads == 0, #timelinePayloads)
OnPropertyChanged("Timeline Reporting")
check("status reflects being switched off",
      props["Timeline Status"] == "Disabled", props["Timeline Status"])
Properties["Timeline Reporting"] = nil
OnPropertyChanged("Timeline Reporting")

-- A rejecting agent is reported, not swallowed.
timelineReply, timelinePayloads, timerCallbacks = "<success>false</success>", {}, {}
review({ id = "rev-reject", review_type = "genai", title = "Car in driveway" })
check("a rejected event is surfaced in the status",
      (props["Timeline Status"] or ""):find("rejected") ~= nil,
      props["Timeline Status"])
timelineReply = "<success>true</success>"

-- The set of reported ids is bounded: a driver runs for months.
Properties["Review Summary Wait (seconds)"] = "Off"
timelinePayloads = {}
for i = 1, 500 do
    review({ id = "bulk-" .. i, review_type = "genai", title = "Event " .. i })
end
check("every distinct review was reported", #timelinePayloads == 500,
      #timelinePayloads)
local seenSize = 0
for _ in pairs(reviewSeenForTest()) do seenSize = seenSize + 1 end
check("the reported-id set stays bounded", seenSize <= 200, seenSize)
-- Trimming must not forget an id recent enough to still see a duplicate.
timelinePayloads = {}
review({ id = "bulk-500", review_type = "genai", title = "Event 500" })
check("a recent id is still deduplicated after trimming",
      #timelinePayloads == 0, #timelinePayloads)
Properties["Review Summary Wait (seconds)"] = "45"

------------------------------------------------------------------------
-- Detection images
------------------------------------------------------------------------
-- The whole point: a history entry that shows a picture. C4:RecordHistory
-- cannot carry one, so an entry with an image must go through the agent.
os.execute("mkdir -p " .. filesWrittenDir)
Properties["Review Summary Wait (seconds)"] = "Off"

-- No history agent: the entry must still be recorded, just without a picture.
historyAgentDeviceId = nil
history, agentRecords, agentMetadata, urlGetCalls = {}, {}, {}, {}
review({ id = "img-noagent", review_type = "genai", title = "Person at door",
         detections = "1755012345.1-abc" })
check("without a history agent the entry is still recorded", #history == 1, #history)
check("without a history agent nothing is fetched", #urlGetCalls == 0, #urlGetCalls)

-- The agent comes up after the driver did; the retry must find it, or every
-- entry silently loses its picture for the rest of the session.
historyAgentDeviceId = 777
timerCallbacks = {}
OnDriverLateInit()
runTimers()

history, agentRecords, agentMetadata, urlGetCalls = {}, {}, {}, {}
review({ id = "img-ok", review_type = "genai", title = "Person at door",
         detections = "1755012345.1-abc,1755012346.2-def" })
check("the entry goes through the history agent", #agentRecords == 1, #agentRecords)
check("it does not also go through C4:RecordHistory", #history == 0, #history)
-- Navigator lists an entry by its TYPE, which must be a registered one, so
-- the objects name the row and the GenAI title goes in the description.
check("the entry is typed by the object, not a generic heading",
      (agentRecords[1] or {}).params.TYPE == "Person",
      (agentRecords[1] or {}).params.TYPE)
check("it is recorded under Control4's own camera subcategory",
      (agentRecords[1] or {}).params.SUBCATEGORY == "IP Camera",
      (agentRecords[1] or {}).params.SUBCATEGORY)
check("the type it uses is one that was registered",
      registeredTypes[(agentRecords[1] or {}).params.TYPE] == true)
check("the GenAI summary is the description",
      (agentRecords[1] or {}).params.DESCRIPTION == "Person at door",
      (agentRecords[1] or {}).params.DESCRIPTION)
check("the snapshot of the first tracked object is fetched",
      (urlGetCalls[1] or ""):find("/api/events/1755012345%.1%-abc/snapshot%.jpg") ~= nil,
      urlGetCalls[1])
check("the snapshot is requested with a bounding box",
      (urlGetCalls[1] or ""):find("bbox=1") ~= nil, urlGetCalls[1])
check("the image is attached to the record the agent returned",
      #agentMetadata == 1 and agentMetadata[1].RECORD_UUID == "rec-1",
      #agentMetadata)
check("it is attached as media_filename",
      (agentMetadata[1] or {}).METADATA_NAME == "media_filename",
      (agentMetadata[1] or {}).METADATA_NAME)
local attached = (agentMetadata[1] or {}).METADATA_VALUE or ""
check("the attached value is a local path, not a URL",
      attached:find(filesWrittenDir, 1, true) == 1
      and attached:find("http", 1, true) == nil,
      attached)

-- A raised threat level is worth more than Info.
history, agentRecords = {}, {}
review({ id = "img-threat", review_type = "genai", title = "Someone trying doors",
         detections = "1755012347.3-ghi", threat_level = 2 })
check("a high threat level is recorded as a Warning",
      (agentRecords[1] or {}).params.SEVERITY == "Warning",
      (agentRecords[1] or {}).params.SEVERITY)

-- Not a JPEG: a Frigate error page returns 200 with HTML.
agentRecords, agentMetadata = {}, {}
urlGetBody = "<html>not found</html>"
review({ id = "img-nonjpeg", review_type = "genai", title = "x", detections = "e1" })
check("a non-JPEG response is not attached", #agentMetadata == 0, #agentMetadata)
check("the entry is still recorded without it", #agentRecords == 1, #agentRecords)
urlGetBody = "\255\216" .. string.rep("j", 400)

-- A failed fetch must not lose the entry either.
agentRecords, agentMetadata = {}, {}
urlGetStatus = 404
review({ id = "img-404", review_type = "genai", title = "x", detections = "e2" })
check("a failed fetch does not lose the entry", #agentRecords == 1, #agentRecords)
check("a failed fetch attaches nothing", #agentMetadata == 0, #agentMetadata)
urlGetStatus = 200

-- An agent that declines falls back to the API rather than dropping the entry.
agentRejects = true
history, agentRecords, agentMetadata = {}, {}, {}
review({ id = "img-reject", review_type = "genai", title = "x", detections = "e3" })
check("an agent that declines falls back to the API", #history == 1, #history)
check("the fallback attaches no image", #agentMetadata == 0, #agentMetadata)
agentRejects = false

-- Images can be switched off; entries then take the plain API route.
Properties["Attach Detection Images"] = "No"
history, agentRecords, urlGetCalls = {}, {}, {}
review({ id = "img-off", review_type = "genai", title = "x", detections = "e4" })
check("images off keeps the entry on the API route", #history == 1, #history)
check("images off fetches nothing", #urlGetCalls == 0, #urlGetCalls)
Properties["Attach Detection Images"] = nil

-- A review with no tracked objects has no snapshot to fetch.
history, agentRecords, urlGetCalls = {}, {}, {}
review({ id = "img-nodet", review_type = "genai", title = "Audio only", detections = "" })
check("a review with no tracked object fetches nothing", #urlGetCalls == 0, #urlGetCalls)
check("it is still recorded", #history == 1, #history)

-- Files are written to a bounded ring, not accumulated forever.
historyAgentDeviceId, agentMetadata = 777, {}
for i = 1, 60 do
    review({ id = "ring-" .. i, review_type = "genai", title = "e", detections = "ev" .. i })
end
local distinct = {}
for _, m in ipairs(agentMetadata) do distinct[m.METADATA_VALUE] = true end
local n = 0
for _ in pairs(distinct) do n = n + 1 end
check("image files are reused from a bounded ring", n <= 20, n)
check("every incident still got an image", #agentMetadata == 60, #agentMetadata)

Properties["Review Summary Wait (seconds)"] = "45"

------------------------------------------------------------------------
-- Review incidents reach the history
------------------------------------------------------------------------
-- One entry per Frigate review item, observed through the History agent,
-- which is where the description and type a dealer sees are carried.
local function lastRecord() return (agentRecords[#agentRecords] or {}).params or {} end

historyAgentDeviceId = 777
history, agentRecords = {}, {}

-- An ended review is held for its summary rather than recorded at once.
Properties["Review Summary Wait (seconds)"] = "45"
timerCallbacks = {}
review({ id = "hrev-hold", detections = "eh1" })
check("an ended review is not recorded immediately", #agentRecords == 0, #agentRecords)
check("it is held on a timer", #timerCallbacks > 0)

-- The summary arrives before the wait expires: it is what gets recorded.
review({ id = "hrev-hold", review_type = "genai", title = "Person taking out trash",
         summary = "Someone took the bins out.", detections = "eh1" })
check("the entry is recorded as soon as the summary lands", #agentRecords == 1,
      #agentRecords)
check("the GenAI summary is the description",
      lastRecord().DESCRIPTION == "Someone took the bins out.", lastRecord().DESCRIPTION)

-- The held timer still fires afterwards; it must not record a second time.
runTimers()
check("the expired hold does not double-record", #agentRecords == 1, #agentRecords)

-- A repeat of the same review id is ignored.
review({ id = "hrev-hold", review_type = "genai", title = "Person taking out trash",
         detections = "eh1" })
check("a repeated review id is recorded once", #agentRecords == 1, #agentRecords)

-- A title with no summary: the title is the text.
agentRecords = {}
review({ id = "hrev-titleonly", review_type = "genai", title = "Car in the drive",
         objects = "car", detections = "eh2" })
check("without a short summary the title is the description",
      lastRecord().DESCRIPTION == "Car in the drive", lastRecord().DESCRIPTION)

-- No summary arrives: the object list is the text, tidied.
agentRecords, timerCallbacks = {}, {}
review({ id = "hrev-nogenai", objects = "person, car", detections = "eh3" })
runTimers()
check("without any summary the object list is recorded", #agentRecords == 1,
      #agentRecords)
check("the object list is the description, tidied",
      lastRecord().DESCRIPTION == "Person, Car", lastRecord().DESCRIPTION)

-- A recognised face is worth naming.
agentRecords, timerCallbacks = {}, {}
review({ id = "hrev-face", objects = "person", sub_labels = "Joe", detections = "eh4" })
runTimers()
check("a sub label is named alongside the object",
      lastRecord().DESCRIPTION == "Joe (Person)", lastRecord().DESCRIPTION)

-- Detections are below the bar by default.
agentRecords, timerCallbacks = {}, {}
review({ id = "hrev-det", severity = "detection", detections = "eh5" })
runTimers()
check("a review detection is skipped under 'Alerts only'", #agentRecords == 0,
      #agentRecords)
Properties["Review Severity"] = "Alerts and detections"
agentRecords, timerCallbacks = {}, {}
review({ id = "hrev-det2", severity = "detection", detections = "eh6" })
runTimers()
check("a review detection is recorded when both are wanted", #agentRecords == 1,
      #agentRecords)
Properties["Review Severity"] = nil

-- Wait Off records the moment the review ends.
Properties["Review Summary Wait (seconds)"] = "Off"
agentRecords, timerCallbacks = {}, {}
review({ id = "hrev-now", detections = "eh7" })
check("wait Off records without holding", #agentRecords == 1, #agentRecords)

-- A review with no id cannot be deduplicated, so it is dropped.
agentRecords = {}
local okNoIdH = pcall(ExecuteCommand, "FRIGATE_REVIEW",
    { review_type = "end", severity = "alert", objects = "person" })
check("a review without an id is dropped rather than raising", okNoIdH)
check("a review without an id records nothing", #agentRecords == 0, #agentRecords)

-- The set of recorded ids is bounded: a driver runs for months.
agentRecords = {}
for i = 1, 500 do review({ id = "hbulk-" .. i }) end
check("every distinct review was recorded", #history + #agentRecords >= 500,
      #history + #agentRecords)
local seenSizeH = 0
for _ in pairs(reviewSeenForTest()) do seenSizeH = seenSizeH + 1 end
check("the recorded-id set stays bounded", seenSizeH <= 200, seenSizeH)
history, agentRecords = {}, {}
review({ id = "hbulk-500" })
check("a recent id is still deduplicated after trimming",
      #history + #agentRecords == 0, #history + #agentRecords)
Properties["Review Summary Wait (seconds)"] = "45"
history, agentRecords, timerCallbacks = {}, {}, {}

------------------------------------------------------------------------
-- Review entries are headed by their object
------------------------------------------------------------------------
historyAgentDeviceId = 777
Properties["Review Summary Wait (seconds)"] = "Off"
-- The row is headed by the object the review was built from.
agentRecords = {}
review({ id = "typecar", review_type = "genai", title = "Car in drive",
         objects = "car", detections = "ec" })
check("a car review is typed as Control4's Vehicle",
      (agentRecords[1] or {}).params.TYPE == "Vehicle",
      (agentRecords[1] or {}).params.TYPE)
agentRecords = {}
review({ id = "typeodd", review_type = "genai", title = "Thing",
         objects = "squirrel", detections = "es" })
check("an object Control4 has no type for falls back to Motion",
      (agentRecords[1] or {}).params.TYPE == "Motion",
      (agentRecords[1] or {}).params.TYPE)
check("the fallback type is a registered one",
      registeredTypes["Motion"] == true)

-- A delivery arrives as `amazon, car, person`: Frigate's order, with a carrier
-- attribute first. Heading by the first label filed it as Motion.
agentRecords = {}
review({ id = "typedelivery", review_type = "genai", title = "Delivery",
         objects = "amazon, car, person", detections = "ed" })
check("a review is headed by its person, whatever order Frigate lists labels in",
      (agentRecords[1] or {}).params.TYPE == "Person",
      (agentRecords[1] or {}).params.TYPE)
agentRecords = {}
review({ id = "typecarrier", review_type = "genai", title = "Van",
         objects = "ups", detections = "eu" })
check("a carrier logo alone is filed as a package delivery",
      (agentRecords[1] or {}).params.TYPE == "Package",
      (agentRecords[1] or {}).params.TYPE)
agentRecords = {}
review({ id = "typeranked", review_type = "genai", title = "Car and dog",
         objects = "dog, car", detections = "er" })
check("a vehicle outranks an animal",
      (agentRecords[1] or {}).params.TYPE == "Vehicle",
      (agentRecords[1] or {}).params.TYPE)

-- A review follows the review switch, although it is listed under an object
-- type: the two are gated separately and the object switch is off by default.
Properties["Record Review Incidents"] = "No"
agentRecords, history = {}, {}
review({ id = "revoff", review_type = "genai", title = "x",
         objects = "person", detections = "ep" })
check("the review switch suppresses a review entry",
      #agentRecords == 0 and #history == 0, #agentRecords + #history)
Properties["Record Review Incidents"] = nil
Properties["Record Object Detections"] = "No"
agentRecords = {}
review({ id = "revon", review_type = "genai", title = "x",
         objects = "person", detections = "ep2" })
check("a review records although object detections are off",
      #agentRecords == 1, #agentRecords)
Properties["Record Object Detections"] = nil

Properties["Review Summary Wait (seconds)"] = "45"

------------------------------------------------------------------------
-- A replayed review fills the Timeline, not the history
------------------------------------------------------------------------
-- RECORD_HISTORICAL_EVENT takes no timestamp, so a history entry for an
-- incident from two days ago would be stamped now. SetPastEvent does take
-- one, so the Timeline places it correctly.
historyAgentDeviceId = 777
Properties["Review Summary Wait (seconds)"] = "Off"
timelinePayloads, history, agentRecords = {}, {}, {}
review({ id = "replay-1", review_type = "genai", title = "Person at the door",
         start_time = 1755000000, detections = "ev1", replay = "true" })
check("a replayed review reaches the Timeline", #timelinePayloads == 1,
      #timelinePayloads)
check("it keeps its original timestamp",
      (timelinePayloads[1] or ""):find('"timestamp":1755000000') ~= nil,
      timelinePayloads[1])
check("it writes no history entry, which would be stamped now",
      #history == 0 and #agentRecords == 0, #history + #agentRecords)

-- A live one still does both.
timelinePayloads, history, agentRecords = {}, {}, {}
review({ id = "live-1", review_type = "genai", title = "Person at the door",
         start_time = 1755000001, detections = "ev2" })
check("a live review reaches both the Timeline and the history",
      #timelinePayloads == 1 and #agentRecords == 1,
      ("timeline=%d history=%d"):format(#timelinePayloads, #agentRecords))
Properties["Review Summary Wait (seconds)"] = "45"

------------------------------------------------------------------------
-- GenAI object descriptions
------------------------------------------------------------------------
historyAgentDeviceId = 777
-- Off by default: one delivery is a review plus a description per tracked
-- object, and those extra rows are what Frigate's single item turned into.
history, agentRecords = {}, {}
ExecuteCommand("FRIGATE_OBJECT_DESCRIPTION",
    { id = "off-1", description = "A man walks up the path." })
check("descriptions stay out of the history by default",
      #history == 0 and #agentRecords == 0, #history + #agentRecords)

Properties["Record GenAI Object Descriptions"] = "Yes"
history, agentRecords, agentMetadata, urlGetCalls, timelinePayloads = {}, {}, {}, {}, {}
ExecuteCommand("FRIGATE_OBJECT_DESCRIPTION",
    { id = "1755012345.1-abc", description = "A delivery driver leaves a parcel by the door." })
check("an object description is recorded through the agent",
      #agentRecords == 1, #agentRecords)
check("the description text is what is stored",
      (agentRecords[1] or {}).params.DESCRIPTION
        == "A delivery driver leaves a parcel by the door.",
      (agentRecords[1] or {}).params.DESCRIPTION)
check("the described object's own snapshot is fetched",
      (urlGetCalls[1] or ""):find("1755012345.1-abc", 1, true) ~= nil, urlGetCalls[1])
check("the picture is attached to the description", #agentMetadata == 1, #agentMetadata)
check("the description is typed as a registered type",
      (agentRecords[1] or {}).params.TYPE == "Person"
      and registeredTypes["Person"] == true,
      (agentRecords[1] or {}).params.TYPE)
check("a description does not also create a Timeline entry",
      #timelinePayloads == 0, #timelinePayloads)

history, agentRecords = {}, {}
ExecuteCommand("FRIGATE_OBJECT_DESCRIPTION", { id = "x", description = "" })
check("an empty description is ignored",
      #history == 0 and #agentRecords == 0, #history + #agentRecords)

-- A description is one per tracked object, not per count transition, so it
-- is not suppressed along with the raw detections.
history, agentRecords = {}, {}
ExecuteCommand("FRIGATE_OBJECT_DESCRIPTION", { id = "y", description = "Someone walked past." })
check("descriptions are recorded although object detections are off",
      #agentRecords == 1, #agentRecords)

Properties["Record GenAI Object Descriptions"] = "No"
history, agentRecords = {}, {}
ExecuteCommand("FRIGATE_OBJECT_DESCRIPTION", { id = "z", description = "Someone walked past." })
check("descriptions have their own switch",
      #history == 0 and #agentRecords == 0, #history + #agentRecords)
Properties["Record GenAI Object Descriptions"] = nil

------------------------------------------------------------------------
-- Which go2rtc stream, and whether it carries audio
------------------------------------------------------------------------
-- A T4 panel refuses H.264 Level 5.1 outright and refuses full resolution
-- even at 4.2, so it needs a go2rtc entry that re-encodes. That entry is not
-- a Frigate camera and never appears in the camera list, so it is named here
-- rather than derived from the camera's own name.
local function rtspOf()
    local xml = getStreamURLs({ KEY = "1" })
    return xml:match('url="(rtsp://[^"]*)"') or ""
end

Properties["Stream Suffix"], Properties["Use Sub Stream"] = nil, "No"
Properties["Include Audio"] = nil
check("by default the camera's own stream is played",
      rtspOf():match("/bbq$") ~= nil, rtspOf())

Properties["Use Sub Stream"] = "Yes"
check("Use Sub Stream picks Frigate's own sub-stream",
      rtspOf():match("/bbq_sub$") ~= nil, rtspOf())

Properties["Stream Suffix"] = "_t4"
check("a named entry overrides the sub-stream checkbox",
      rtspOf():match("/bbq_t4$") ~= nil, rtspOf())
check("the H264 query string names the same entry",
      getRTSPH264QueryString():find("bbq_t4", 1, true) ~= nil,
      getRTSPH264QueryString())

-- Include Audio = No (#22): no audio during live view. Also what a client
-- that will not take the AAC these cameras emit needs -- the video track alone.
Properties["Include Audio"] = "No"
check("disabling audio asks go2rtc for the video track alone",
      rtspOf():match("/bbq_t4%?video$") ~= nil, rtspOf())
check("the H264 query string carries it too",
      getRTSPH264QueryString():find("?video", 1, true) ~= nil,
      getRTSPH264QueryString())

Properties["Include Audio"] = "Yes"
check("re-enabling audio drops the video-only selector",
      rtspOf():find("?video", 1, true) == nil, rtspOf())

-- The snapshot and MJPEG paths are the camera, never the re-encode entry:
-- a go2rtc entry is not a Frigate camera and has no /api/<name>/latest.jpg.
check("snapshots still come from the camera, not the stream entry",
      getStreamURLs({ KEY = "1" }):find("api/bbq/latest.jpg", 1, true) ~= nil)
check("an empty suffix is not appended",
      (function()
          Properties["Stream Suffix"] = ""
          Properties["Use Sub Stream"] = "No"
          return rtspOf():match("/bbq$") ~= nil
      end)(), rtspOf())

Properties["Stream Suffix"] = nil
Properties["Use Sub Stream"] = "Yes"
Properties["Include Audio"] = nil

------------------------------------------------------------------------
-- Image size is what Navigator asked for
------------------------------------------------------------------------
-- The camera list draws every camera at once. Serving a full-resolution
-- frame to each thumbnail is the difference between a page that loads and
-- one that spins, and Frigate resizes on `height` -- `h` is not one of its
-- parameters and is ignored without complaint.
local function snapQS(t) return getSnapshotQueryString(t) end

check("a thumbnail request asks Frigate for that height",
      snapQS({ SIZE_X = 320, SIZE_Y = 180 }):find("height=180", 1, true) ~= nil,
      snapQS({ SIZE_X = 320, SIZE_Y = 180 }))
check("it never uses the h parameter Frigate ignores",
      snapQS({ SIZE_X = 320, SIZE_Y = 180 }):find("&h=", 1, true) == nil
      and snapQS({ SIZE_X = 320, SIZE_Y = 180 }):find("?h=", 1, true) == nil,
      snapQS({ SIZE_X = 320, SIZE_Y = 180 }))
check("Frigate's debug overlays are suppressed",
      snapQS({ SIZE_Y = 180 }):find("bbox=0", 1, true)
      and snapQS({ SIZE_Y = 180 }):find("timestamp=0", 1, true))
check("an absurdly small request is clamped up",
      snapQS({ SIZE_Y = 10 }):find("height=120", 1, true) ~= nil,
      snapQS({ SIZE_Y = 10 }))
check("a request larger than the source is clamped down",
      snapQS({ SIZE_Y = 4000 }):find("height=1080", 1, true) ~= nil,
      snapQS({ SIZE_Y = 4000 }))
check("no size asked for means no resize imposed",
      snapQS({}):find("height=", 1, true) == nil, snapQS({}))
check("the camera name is still in the path",
      snapQS({ SIZE_Y = 180 }):find("api/bbq/latest.jpg", 1, true) ~= nil,
      snapQS({ SIZE_Y = 180 }))

-- MJPEG takes frames per second; Navigator gives the gap between frames.
check("MJPEG converts the frame delay to fps",
      getMJPEGQueryString({ SIZE_Y = 360, DELAY = 200 }):find("fps=5", 1, true) ~= nil,
      getMJPEGQueryString({ SIZE_Y = 360, DELAY = 200 }))
check("MJPEG asks for the height Navigator wants",
      getMJPEGQueryString({ SIZE_Y = 360, DELAY = 200 }):find("height=360", 1, true) ~= nil,
      getMJPEGQueryString({ SIZE_Y = 360, DELAY = 200 }))
check("an unreasonable frame rate is clamped",
      getMJPEGQueryString({ SIZE_Y = 360, DELAY = 10 }):find("fps=10", 1, true) ~= nil,
      getMJPEGQueryString({ SIZE_Y = 360, DELAY = 10 }))
check("UIRequest passes the requested size through",
      UIRequest("GET_SNAPSHOT_QUERY_STRING", { SIZE_X = 320, SIZE_Y = 180 })
        :find("height=180", 1, true) ~= nil,
      UIRequest("GET_SNAPSHOT_QUERY_STRING", { SIZE_X = 320, SIZE_Y = 180 }))

------------------------------------------------------------------------
-- Composer conditionals answer from the variables
------------------------------------------------------------------------
ExecuteCommand("FRIGATE_DETECTION", { object_type = "person", count = 2, event_type = "new" })
check("Person Detected is Yes while a person is seen",
      TestCondition("PERSON_DETECTED", { VALUE = "Yes" }) == true)
check("Person Detected is No is false while a person is seen",
      TestCondition("PERSON_DETECTED", { VALUE = "No" }) == false)
check("a BOOL conditional with no VALUE asks whether it is true",
      TestCondition("PERSON_DETECTED", {}) == true)
check("a BOOL conditional accepts True as well as its true_text",
      TestCondition("PERSON_DETECTED", { VALUE = "True" }) == true)
check("Person Count compares numerically",
      TestCondition("PERSON_COUNT", { VALUE = "1", LOGIC = "GREATER_THAN" }) == true
      and TestCondition("PERSON_COUNT", { VALUE = "2", LOGIC = "EQUAL" }) == true
      and TestCondition("PERSON_COUNT", { VALUE = "3", LOGIC = "GREATER_THAN_OR_EQUAL" }) == false)
ExecuteCommand("FRIGATE_DETECTION", { object_type = "person", count = 0, event_type = "end" })
check("Person Detected is No once the person leaves",
      TestCondition("PERSON_DETECTED", { VALUE = "No" }) == true)
ExecuteCommand("FRIGATE_HEALTH", { online = "false" })
check("Camera is Offline after a health message says so",
      TestCondition("CAMERA_ONLINE", { VALUE = "Offline" }) == true
      and TestCondition("CAMERA_ONLINE", { VALUE = "Online" }) == false)
ExecuteCommand("FRIGATE_HEALTH", { online = "true" })
check("an unknown conditional is false, not an error",
      TestCondition("NO_SUCH_THING", { VALUE = "Yes" }) == false)

-- Every static conditional in driver.xml must be one TestCondition answers,
-- or Composer offers a condition that is always false.
do
    local xmlPath = driverPath:gsub("driver%.lua$", "driver.xml")
    local f = io.open(xmlPath, "r")
    local xml = f and f:read("*a") or ""
    if f then f:close() end
    local block = xml:match("<conditionals>(.-)</conditionals>") or ""
    local missing, n = {}, 0
    for name in block:gmatch("<name>([^<]+)</name>") do
        n = n + 1
        if vars[name] == nil then missing[#missing + 1] = name .. " (no variable)" end
        local ok = pcall(TestCondition, name, { VALUE = "Yes" })
        if not ok then missing[#missing + 1] = name .. " (errors)" end
    end
    check("driver.xml declares conditionals", n > 0, n)
    check("every declared conditional has a variable behind it", #missing == 0,
          table.concat(missing, ", "))
end

------------------------------------------------------------------------
-- State classification
------------------------------------------------------------------------
events = {}
local before = #addedVars
ExecuteCommand("FRIGATE_CLASSIFICATION_MODEL", { model = "pool_shade_main",
                                                 states = "Open,Closed,Invalid" })
check("a model from config creates its variables",
      vars.pool_shade_main == "" and vars.pool_shade_main_updated == "", vars.pool_shade_main)
local conds = GetConditionals()
local c = conds["101"]
check("the model has a dropdown conditional with its classes",
      c and c.type == "LIST" and c.list_items == "Closed,Invalid,Open"
      and c.condition_statement == "Pool Shade Main", c and c.list_items)

ExecuteCommand("FRIGATE_CLASSIFICATION", { model = "pool_shade_main", state = "Open" })
check("a state sets the model variable", vars.pool_shade_main == "Open", vars.pool_shade_main)
check("a state sets when it arrived", vars.pool_shade_main_updated ~= "")
check("a state change fires Classification Changed",
      #events == 1 and events[1] == "Classification Changed", table.concat(events, ","))
check("the dropdown conditional matches the state",
      TestCondition("CLASSIFICATION:pool_shade_main", { VALUE = "Open", LOGIC = "EQUAL" }) == true
      and TestCondition("CLASSIFICATION:pool_shade_main", { VALUE = "Closed", LOGIC = "EQUAL" }) == false
      and TestCondition("CLASSIFICATION:pool_shade_main", { VALUE = "Closed", LOGIC = "NOT_EQUAL" }) == true)

events = {}
ExecuteCommand("FRIGATE_CLASSIFICATION", { model = "pool_shade_main", state = "Open" })
check("a repeated state fires nothing", #events == 0, #events)

ExecuteCommand("FRIGATE_CLASSIFICATION", { model = "garage", state = "Ajar" })
check("a state from an unseen model creates it",
      vars.garage == "Ajar" and GetConditionals()["102"].list_items == "Ajar")
ExecuteCommand("FRIGATE_CLASSIFICATION", { model = "PERSON_DETECTED", state = "x" })
check("a model may not overwrite a driver variable", vars.PERSON_DETECTED ~= "x")

-- Simulated Director restart: variables gone, persisted data kept.
local orderBefore = {}
for i = before + 1, #addedVars do orderBefore[#orderBefore + 1] = addedVars[i] end
vars, addedVars, events = {}, {}, {}
OnDriverLateInit()
check("a restart restores the last state without firing",
      vars.pool_shade_main == "Open" and #events == 0, vars.pool_shade_main)
local tail = {}
for i = #addedVars - #orderBefore + 1, #addedVars do tail[#tail + 1] = addedVars[i] end
check("models are re-added last, in their original order",
      table.concat(tail, ",") == table.concat(orderBefore, ","),
      table.concat(tail, ",") .. " vs " .. table.concat(orderBefore, ","))
check("the restored model answers its conditional",
      TestCondition("CLASSIFICATION:pool_shade_main", { VALUE = "open", LOGIC = "EQUAL" }) == true)

------------------------------------------------------------------------
-- Every entry point survives being called
------------------------------------------------------------------------
-- A driver.lua is loaded top to bottom, so a helper used above its own
-- definition is nil at call time rather than a load error. Calling every
-- command is what catches that, and it has caught it twice.
os.execute("mkdir -p " .. filesWrittenDir)
local entryPoints = {
    { "FRIGATE_DETECTION", { object_type = "person", count = 1, event_type = "new" } },
    { "FRIGATE_DETECTION", { object_type = "squirrel", count = 0, event_type = "end" } },
    { "FRIGATE_EVENT",     { event_id = "e1", has_snapshot = true } },
    { "FRIGATE_MOTION",    { active = true } },
    { "FRIGATE_MOTION",    { active = false } },
    { "FRIGATE_ZONE",      { zone = "driveway", object_type = "person", count = 1 } },
    { "FRIGATE_LOITERING", { zone = "driveway", object_type = "person" } },
    { "FRIGATE_HEALTH",    { online = true } },
    { "FRIGATE_HEALTH",    { online = false } },
    { "FRIGATE_AUDIO",     { audio_type = "speech" } },
    { "FRIGATE_REVIEW",    { id = "sm1", review_type = "end", severity = "alert",
                             start_time = 1, objects = "person", detections = "e1" } },
    { "FRIGATE_REVIEW",    { id = "sm1", review_type = "genai", severity = "alert",
                             start_time = 1, title = "t", detections = "e1" } },
    { "FRIGATE_OBJECT_DESCRIPTION", { id = "e1", description = "A person walked by." } },
    { "FRIGATE_STATE",     { setting = "detect", enabled = true } },
    { "IDENTIFY_CAMERA",   { camera = "bbq" } },
    { "SET_FRIGATE_CONFIG",{ host = "192.168.1.50", camera = "bbq" } },
    -- Nothing should reach a handler with no parameters at all, but the
    -- driver must not fall over if the NVR sends a bare command.
    { "FRIGATE_REVIEW",    {} },
    { "FRIGATE_OBJECT_DESCRIPTION", {} },
    { "FRIGATE_DETECTION", {} },
    { "FRIGATE_MOTION",    {} },
    { "FRIGATE_ZONE",      {} },
    { "FRIGATE_AUDIO",     {} },
    { "FRIGATE_HEALTH",    {} },
    { "FRIGATE_STATE",     {} },
    { "FRIGATE_CLASSIFICATION", {} },
    { "FRIGATE_CLASSIFICATION_MODEL", {} },
}
local broke = {}
for _, e in ipairs(entryPoints) do
    local okCall, errCall = pcall(ExecuteCommand, e[1], e[2])
    if not okCall then broke[#broke + 1] = e[1] .. ": " .. tostring(errCall) end
end
check("every ExecuteCommand entry point survives", #broke == 0,
      table.concat(broke, " | "))

local okLifecycle, errLifecycle = pcall(function()
    OnDriverLateInit()
    runTimers()
    OnPropertyChanged("Frigate Host")
    OnPropertyChanged("Camera Name")
    OnPropertyChanged("Timeline Reporting")
    OnDriverDestroyed()
end)
check("the lifecycle entry points survive", okLifecycle, errLifecycle)

os.execute("rm -rf " .. filesWrittenDir)


------------------------------------------------------------------------
-- A camera restarting on its own still registers everything (#30)
------------------------------------------------------------------------
-- Last, because it reloads the driver. A hot-reload, controller reboot or
-- auto-update self-install brings no fresh SET_FRIGATE_CONFIG; the full set
-- must come back from init alone.
registeredTypes, registeredCategory, registeredSubcategory = {}, nil, nil
dofile(driverPath)
OnDriverLateInit()
check("a restart with no fresh config registers the full vocabulary", registersVocabulary())
check("a restart registers under IP Camera", registeredSubcategory == "IP Camera", registeredSubcategory)

realWrite(failures == 0 and "\nALL PASS\n" or ("\n" .. failures .. " FAILURE(S)\n"))
os.exit(failures == 0 and 0 or 1)
