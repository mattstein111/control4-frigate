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
function C4:GetDeviceID() return 1586 end
function C4:XmlEscapeString(s) return s end
function C4:ErrorLog(msg) end
function C4:AddDynamicBinding() end
function C4:SendToProxy() end
function C4:SendToDevice() end
function C4:urlEncode(s) return s end
function C4:urlGet() return 0 end
function C4:GetDriverConfigInfo() return "" end
function C4:AllowExecuteDeviceCommand() end
function C4:SetTimer() return 0 end
function C4:KillTimer() end
function C4:GetTime() return "12:00:00" end
function C4:UpdateBoundDevice() end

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
check("history type == 'Person Detected'", h and h.etype == "Person Detected", h and h.etype)
check("history category == 'Cameras'", h and h.category == "Cameras", h and h.category)
check("history subcategory == 'Frigate'", h and h.subcategory == "Frigate", h and h.subcategory)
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
check("fire_alarm history type is title-cased", fh and fh.etype == "Audio: Fire Alarm", fh and fh.etype)
check("fire_alarm history type is registered", fh and registeredTypes[fh.etype] == true, fh and fh.etype)

-- An unmapped object must reach the generic branch that was previously dead code.
events, history = {}, {}
pcall(ExecuteCommand, "FRIGATE_DETECTION",
      { object_type = "bicycle", count = 1, event_type = "new" })
local fired = {}
for _, e in ipairs(events) do fired[e] = true end
check("unmapped object fires the generic event", fired["Object Detected"] == true)
check("unmapped object records a named history entry",
      history[1] and history[1].etype == "Bicycle Detected", history[1] and history[1].etype)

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
check("package history type is 'Package Detected'",
      history[1] and history[1].etype == "Package Detected", history[1] and history[1].etype)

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
check("car alarm history type is 'Audio: Car Alarm'",
      history[1] and history[1].etype == "Audio: Car Alarm", history[1] and history[1].etype)

-- Removed events must no longer be registered by the static set.
check("Audio: Siren is no longer registered", registeredTypes["Audio: Siren"] == nil)
check("Audio: Car Horn is no longer registered", registeredTypes["Audio: Car Horn"] == nil)
check("Audio: Music is no longer registered", registeredTypes["Audio: Music"] == nil)

-- NOTE for Task 6: registration of package/car-alarm types moves from the
-- static list to the per-camera label list. These three "no longer
-- registered" assertions stay valid; the assertions above deliberately check
-- the recorded type string rather than its registration, so they survive
-- that change. Do not convert them to registeredTypes lookups.

------------------------------------------------------------------------
-- Per-camera history registration (#28, #29)
------------------------------------------------------------------------
registeredTypes = {}
pcall(ExecuteCommand, "SET_FRIGATE_CONFIG", {
    host = "192.168.1.50", camera_name = "front_door", use_sub_stream = "Yes",
    object_labels = "package,person", audio_labels = "bark,glass",
})

check("registers the camera's object labels",
      registeredTypes["Package Detected"] == true and registeredTypes["Person Detected"] == true)
check("registers the camera's audio labels",
      registeredTypes["Audio: Bark"] == true and registeredTypes["Audio: Glass Breaking"] == true)
check("does not register labels this camera lacks", registeredTypes["Car Detected"] == nil)
check("still registers static types",
      registeredTypes["Motion Detected"] == true and registeredTypes["Camera Offline"] == true)
check("registration category is unchanged", registeredCategory == "Cameras", registeredCategory)
check("registration subcategory is unchanged", registeredSubcategory == "Frigate", registeredSubcategory)

-- Empty label lists must not wipe the static registration, and — per
-- final-fix Finding B — must register the FULL canonical set rather than
-- nothing. "Empty" here means "unknown" (Frigate unreachable at NVR
-- startup, or this camera missing from Frigate's config), not "this camera
-- detects nothing"; a camera in that state still receives detections
-- through the NVR's wildcard MQTT subscriptions, so under-registering means
-- history gets recorded but never rendered in the Control4 app.
registeredTypes = {}
pcall(ExecuteCommand, "SET_FRIGATE_CONFIG", {
    host = "192.168.1.50", camera_name = "bbq", use_sub_stream = "Yes",
    object_labels = "", audio_labels = "",
})
check("empty labels still register the static set", registeredTypes["Motion Detected"] == true)
check("empty labels register the full canonical object set",
      registeredTypes["Person Detected"] == true and registeredTypes["Package Detected"] == true)
check("empty labels register the full canonical audio set",
      registeredTypes["Audio: Glass Breaking"] == true)

-- The truly-absent case (neither object_labels nor audio_labels present in
-- tParams at all, not even as empty strings) must behave identically — a
-- prior reviewer flagged this exact case as untested.
registeredTypes = {}
pcall(ExecuteCommand, "SET_FRIGATE_CONFIG", {
    host = "192.168.1.50", camera_name = "bbq", use_sub_stream = "Yes",
})
check("absent label keys still register the static set", registeredTypes["Motion Detected"] == true)
check("absent label keys register the full canonical object set",
      registeredTypes["Person Detected"] == true and registeredTypes["Package Detected"] == true)
check("absent label keys register the full canonical audio set",
      registeredTypes["Audio: Glass Breaking"] == true)

-- An unmapped label registers its generated type, so its history can render.
registeredTypes = {}
pcall(ExecuteCommand, "SET_FRIGATE_CONFIG", {
    host = "192.168.1.50", camera_name = "yard", use_sub_stream = "Yes",
    object_labels = "bicycle", audio_labels = "",
})
check("unmapped label's generated type is registered", registeredTypes["Bicycle Detected"] == true)

------------------------------------------------------------------------
-- Registration survives a solo camera-driver restart (#30)
------------------------------------------------------------------------
-- A camera that restarts on its own -- hot-reload, controller reboot, or the
-- auto-update self-install -- gets no fresh SET_FRIGATE_CONFIG, because the
-- NVR sends one only on adoption or a manual Composer action. The labels must
-- therefore come back from persisted state.
--
-- The labels below are deliberately NON-canonical where it matters: an empty
-- label set registers the full canonical set, so a test using only `person`
-- would pass with or without the fix. `bicycle` is in no canonical table, and
-- `car` is canonical but NOT in this camera's list -- together they tell the
-- restored per-camera set apart from the canonical fallback.
persisted = {}
registeredTypes = {}
pcall(ExecuteCommand, "SET_FRIGATE_CONFIG", {
    host = "192.168.1.50", camera_name = "driveway", use_sub_stream = "Yes",
    object_labels = "bicycle,person", audio_labels = "bark",
})
check("config arrival persists the object labels",
      persisted["frigate_object_labels"] == "bicycle,person", persisted["frigate_object_labels"])
check("config arrival persists the audio labels",
      persisted["frigate_audio_labels"] == "bark", persisted["frigate_audio_labels"])

-- The restart itself: no SET_FRIGATE_CONFIG, just init again.
registeredTypes = {}
OnDriverLateInit()
check("restart re-registers the non-canonical label",
      registeredTypes["Bicycle Detected"] == true)
check("restart re-registers the camera's canonical labels",
      registeredTypes["Person Detected"] == true and registeredTypes["Audio: Bark"] == true)
check("restart does not fall back to the full canonical set",
      registeredTypes["Car Detected"] == nil)
check("restart still registers the static types",
      registeredTypes["Motion Detected"] == true and registeredTypes["Camera Offline"] == true)

-- A camera that has never been configured must behave exactly as before.
persisted = {}
registeredTypes = {}
OnDriverLateInit()
check("restart with nothing persisted registers the canonical set",
      registeredTypes["Person Detected"] == true and registeredTypes["Package Detected"] == true)
check("restart with nothing persisted registers the static types",
      registeredTypes["Motion Detected"] == true)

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
-- History category switches
------------------------------------------------------------------------
local function historyTypes()
    local t = {}
    for _, h in ipairs(history) do t[h.etype] = true end
    return t
end

-- A known label set, so the registration checks below compare like with like.
pcall(ExecuteCommand, "SET_FRIGATE_CONFIG", {
    host = "192.168.1.50", camera_name = "bbq", use_sub_stream = "Yes",
    object_labels = "bicycle,person", audio_labels = "fire_alarm,speech",
})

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
      historyTypes()["Motion Detected"] == true, #history)
ExecuteCommand("FRIGATE_MOTION", { active = false })
Properties["Record Motion Events"] = nil

-- The other categories keep the previous always-record behaviour.
history = {}
ExecuteCommand("FRIGATE_DETECTION", { object_type = "person", count = 1, event_type = "new" })
check("object detections record by default",
      historyTypes()["Person Detected"] == true, #history)
ExecuteCommand("FRIGATE_DETECTION", { object_type = "person", count = 0, event_type = "end" })

Properties["Record Object Detections"] = "No"
history = {}
ExecuteCommand("FRIGATE_DETECTION", { object_type = "person", count = 1, event_type = "new" })
check("object detections can be switched off", #history == 0, #history)
ExecuteCommand("FRIGATE_DETECTION", { object_type = "person", count = 0, event_type = "end" })

-- Object types are generated per label (#28, #29), so an unmapped one must
-- follow the objects switch rather than escape it.
history = {}
ExecuteCommand("FRIGATE_DETECTION", { object_type = "bicycle", count = 1, event_type = "new" })
check("an unmapped object follows the objects switch", #history == 0, #history)
Properties["Record Object Detections"] = nil
history = {}
ExecuteCommand("FRIGATE_DETECTION", { object_type = "bicycle", count = 0, event_type = "end" })
check("and records when it is on", historyTypes()["Bicycle Left"] == true, #history)

Properties["Record Zone Events"] = "No"
history = {}
ExecuteCommand("FRIGATE_ZONE", { zone = "driveway", object_type = "person", count = 1 })
check("zone events can be switched off", #history == 0, #history)
Properties["Record Zone Events"] = nil

history = {}
ExecuteCommand("FRIGATE_ZONE", { zone = "driveway", object_type = "person", count = 0 })
check("zone events record by default",
      historyTypes()["Zone Exited"] == true, #history)

Properties["Record Audio Events"] = "No"
history = {}
ExecuteCommand("FRIGATE_AUDIO", { audio_type = "fire_alarm" })
check("audio can be switched off", #history == 0, #history)
Properties["Record Audio Events"] = nil
history = {}
ExecuteCommand("FRIGATE_AUDIO", { audio_type = "fire_alarm" })
check("audio records by default", historyTypes()["Audio: Fire Alarm"] == true, #history)

Properties["Record Camera Status"] = "No"
history = {}
ExecuteCommand("FRIGATE_HEALTH", { online = false })
check("camera status can be switched off", #history == 0, #history)
Properties["Record Camera Status"] = nil
history = {}
ExecuteCommand("FRIGATE_HEALTH", { online = true })
check("camera status records by default", historyTypes()["Camera Online"] == true, #history)

-- A switch gates what is written, never what Navigator can display: with
-- every switch off, the registration is exactly what it was.
registeredTypes = {}
pcall(ExecuteCommand, "SET_FRIGATE_CONFIG", {
    host = "192.168.1.50", camera_name = "bbq", use_sub_stream = "Yes",
    object_labels = "bicycle,person", audio_labels = "fire_alarm,speech",
})
local before = {}
for k in pairs(registeredTypes) do before[#before + 1] = k end
table.sort(before)
for _, sw in ipairs({ "Record Object Detections", "Record Motion Events",
                      "Record Zone Events", "Record Audio Events", "Record Camera Status" }) do
    Properties[sw] = "No"
end
registeredTypes = {}
pcall(ExecuteCommand, "SET_FRIGATE_CONFIG", {
    host = "192.168.1.50", camera_name = "bbq", use_sub_stream = "Yes",
    object_labels = "bicycle,person", audio_labels = "fire_alarm,speech",
})
local after = {}
for k in pairs(registeredTypes) do after[#after + 1] = k end
table.sort(after)
check("switches never change what is registered",
      table.concat(before, "|") == table.concat(after, "|"),
      #before .. " before, " .. #after .. " after")
check("including the suppressed motion types",
      registeredTypes["Motion Detected"] and registeredTypes["Motion Stopped"])
for _, sw in ipairs({ "Record Object Detections", "Record Motion Events",
                      "Record Zone Events", "Record Audio Events", "Record Camera Status" }) do
    Properties[sw] = nil
end

realWrite(failures == 0 and "\nALL PASS\n" or ("\n" .. failures .. " FAILURE(S)\n"))
os.exit(failures == 0 and 0 or 1)
