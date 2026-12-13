-- Standalone harness for the NVR driver's frigate/events JSON parsing.
--
-- Separate from driver_test.lua because the NVR needs different C4 mocks and
-- must NOT have OnDriverLateInit() called (that would start MQTT and timers).
--
-- Usage: lua test/nvr_test.lua nvr-driver/driver.lua

local driverPath = arg[1] or error("usage: lua test/nvr_test.lua <driver.lua>")

sent = {}          -- captured C4:SendToDevice calls

C4 = {}
function C4:SendToDevice(deviceId, command, params)
    sent[#sent + 1] = { deviceId = deviceId, command = command, params = params }
end
-- The NVR resolves a camera name to a device id through its persisted
-- managed-cameras table; seed it so sendToCamera() finds "bbq".
function C4:PersistGetValue(key)
    if key == "managed_cameras" then
        return { bbq = { deviceId = 1586, proxyId = 5001 } }
    end
    return nil
end
function C4:PersistSetValue(key, value) end
function C4:UpdateProperty(name, value) end
function C4:GetDeviceID() return 1000 end
function C4:ErrorLog(msg) end
function C4:AddTimer() return 0 end
function C4:KillTimer() end
urlGetResponses = {}      -- url substring -> body
urlGetCalls     = {}
function C4:urlGet(url, headers, verifySsl, callback)
    urlGetCalls[#urlGetCalls + 1] = url
    for frag, body in pairs(urlGetResponses) do
        if url:find(frag, 1, true) then
            if callback then callback(1, body, 200, {}, nil) end
            return 1
        end
    end
    if callback then callback(1, "", 404, {}, "not found") end
    return 1
end
function C4:GetDriverConfigInfo() return "" end
function C4:AddDevice() return 0 end
function C4:RenameDevice() end
function C4:RoomGetId() return 0 end
function C4:GetDevicesByC4iName() return {} end
function C4:CreateTCPClient() return { OnConnect = function() end,
                                       OnError = function() end,
                                       Connect = function() end } end
function C4:MQTT() return nil end
function C4:FileExists() return false end
function C4:FileSetDir() return 0 end
function C4:FileOpen() return nil end
function C4:FileWrite() end
function C4:FileClose() end
function C4:FileDelete() end
function C4:FileSetPos() end
function C4:Base() return {} end

Properties = {
    ["Frigate Host"] = "192.168.1.50",
    ["Log Level"]    = "1 - Error",
    ["Log Mode"]     = "Off",
}

local realWrite = io.write
print = function() end
dofile(driverPath)

local failures = 0
local function check(desc, ok, detail)
    realWrite(string.format("%-58s %s\n", desc, ok and "PASS" or ("FAIL  " .. tostring(detail))))
    if not ok then failures = failures + 1 end
end

local function findSent(command)
    for _, s in ipairs(sent) do if s.command == command then return s end end
    return nil
end

------------------------------------------------------------------------
-- A realistic frigate/events payload. Note has_snapshot is false in
-- `before` and true in `after` — reading it from `before` is the bug this
-- test exists to catch.
------------------------------------------------------------------------
local payload = [[
{"type":"update",
 "before":{"id":"1755012345.678901-abc123","camera":"bbq","label":"person",
           "current_zones":["driveway"],"has_snapshot":false,"has_clip":false},
 "after":{"id":"1755012345.678901-abc123","camera":"bbq","label":"person",
          "current_zones":["driveway"],"has_snapshot":true,"has_clip":true}}
]]

sent = {}
local ok, err = pcall(handleEventJSON, payload)
check("handleEventJSON does not raise", ok, err)

local ev = findSent("FRIGATE_EVENT")
check("sends FRIGATE_EVENT", ev ~= nil)
check("routed to the camera's device id", ev and ev.deviceId == 1586, ev and ev.deviceId)
check("event_id extracted", ev and ev.params.event_id == "1755012345.678901-abc123",
      ev and ev.params.event_id)
check("has_snapshot read from `after`, not `before`",
      ev and ev.params.has_snapshot == true, ev and tostring(ev.params.has_snapshot))
check("label forwarded", ev and ev.params.label == "person", ev and ev.params.label)

------------------------------------------------------------------------
-- has_snapshot false in BOTH objects must forward false
------------------------------------------------------------------------
sent = {}
pcall(handleEventJSON, [[
{"type":"new",
 "before":{"id":"1755000000.0-nosnap","camera":"bbq","label":"car","has_snapshot":false},
 "after":{"id":"1755000000.0-nosnap","camera":"bbq","label":"car","has_snapshot":false}}
]])
ev = findSent("FRIGATE_EVENT")
check("has_snapshot false forwarded as false",
      ev and ev.params.has_snapshot == false, ev and tostring(ev.params.has_snapshot))

------------------------------------------------------------------------
-- Inverted payload: has_snapshot true in `before`, false in `after`.
-- This is the one shape that discriminates a scoped `after`-only read
-- from an unscoped whole-payload read (jsonBool matches only "key":true,
-- so it would find the `before` true and forward the wrong value).
------------------------------------------------------------------------
sent = {}
pcall(handleEventJSON, [[
{"type":"update",
 "before":{"id":"1755000001.0-inverted","camera":"bbq","label":"car","has_snapshot":true},
 "after":{"id":"1755000001.0-inverted","camera":"bbq","label":"car","has_snapshot":false}}
]])
ev = findSent("FRIGATE_EVENT")
check("has_snapshot read from `after` when `before` is true and `after` is false",
      ev and ev.params.has_snapshot == false, ev and tostring(ev.params.has_snapshot))

------------------------------------------------------------------------
-- Malformed and empty payloads must not raise and must not send
------------------------------------------------------------------------
sent = {}
ok = pcall(handleEventJSON, "not json at all")
check("malformed payload does not raise", ok)
check("malformed payload sends nothing", findSent("FRIGATE_EVENT") == nil)

sent = {}
ok = pcall(handleEventJSON, "")
check("empty payload does not raise", ok)
check("empty payload sends nothing", findSent("FRIGATE_EVENT") == nil)

------------------------------------------------------------------------
-- Regression: loitering detection still works from the same payload
------------------------------------------------------------------------
sent = {}
pcall(handleEventJSON, [[
{"type":"update",
 "before":{"id":"1755999999.0-loiter","camera":"bbq","label":"person",
           "current_zones":["driveway"],"loitering":false,"has_snapshot":true},
 "after":{"id":"1755999999.0-loiter","camera":"bbq","label":"person",
          "current_zones":["driveway"],"loitering":true,"has_snapshot":true}}
]])
local loiter = findSent("FRIGATE_LOITERING")
check("loitering still detected", loiter ~= nil)
check("loitering zone forwarded", loiter and loiter.params.zone == "driveway",
      loiter and loiter.params.zone)

------------------------------------------------------------------------
-- Label parsing from Frigate config (#28, #29)
------------------------------------------------------------------------
local CFG = [[
{"objects":{"track":["person"]},
 "audio":{"enabled":true,"listen":["bark","speech"]},
 "cameras":{
   "bbq":{"objects":{"track":["person"]},"audio":{"enabled":true,"listen":["bark","speech"]}},
   "front_door":{"objects":{"track":["person","package"]},"audio":{"enabled":true,"listen":["bark","speech","glass"]}},
   "gate":{"objects":{"track":["person","car"]},"audio":{"enabled":true,"listen":["bark","speech"]}}}}
]]

local function joined(t) return table.concat(t, ",") end

local objU, audU, perCam = parseDetectionLabels(CFG)
check("parseDetectionLabels returns a result", objU ~= nil)
check("object union spans all cameras", joined(objU) == "car,package,person", objU and joined(objU))
check("audio union spans all cameras", joined(audU) == "bark,glass,speech", audU and joined(audU))
check("per-camera objects for front_door",
      perCam and joined(perCam.front_door.objects) == "package,person",
      perCam and perCam.front_door and joined(perCam.front_door.objects))
check("per-camera audio for bbq excludes glass",
      perCam and joined(perCam.bbq.audio) == "bark,speech",
      perCam and perCam.bbq and joined(perCam.bbq.audio))

-- A camera with no audio block still contributes its objects.
local CFG2 = [[
{"objects":{"track":["person"]},"audio":{"listen":["bark"]},
 "cameras":{"cam1":{"objects":{"track":["person","dog"]}}}}
]]
local o2, a2, p2 = parseDetectionLabels(CFG2)
check("camera without audio block still parses", o2 ~= nil)
check("its objects are included", o2 and joined(o2) == "dog,person", o2 and joined(o2))

-- Malformed and empty payloads return nil rather than raising.
local ok3 = pcall(parseDetectionLabels, "not json")
check("malformed payload does not raise", ok3)
check("malformed payload returns nil", select(1, parseDetectionLabels("not json")) == nil)
check("empty payload returns nil", select(1, parseDetectionLabels("")) == nil)

------------------------------------------------------------------------
-- Subscriptions derived from resolved labels (#28, #29)
------------------------------------------------------------------------
local function has(list, v)
    for _, x in ipairs(list) do if x == v then return true end end
    return false
end

local topics = buildSubscriptionTopics({"person","package"}, {"bark","glass"})
check("subscribes to object counts", has(topics, "frigate/+/person") and has(topics, "frigate/+/package"))
-- Zone counts arrive on frigate/<zone>/<object>, already covered by
-- frigate/+/<object>. frigate/<camera>/<zone>/<object> does not exist.
check("does not subscribe to the nonexistent zone topic",
      not has(topics, "frigate/+/+/person") and not has(topics, "frigate/+/+/package"))
check("subscribes to review segments", has(topics, "frigate/reviews"))
check("subscribes to GenAI object descriptions", has(topics, "frigate/tracked_object_update"))
check("subscribes to audio labels", has(topics, "frigate/+/audio/bark") and has(topics, "frigate/+/audio/glass"))
check("still subscribes to frigate/events", has(topics, "frigate/events"))
check("still subscribes to motion", has(topics, "frigate/+/motion"))

-- The #23 protection: telemetry must never be subscribed to, whatever the config says.
check("never subscribes to audio rms", not has(topics, "frigate/+/audio/rms"))
check("never subscribes to audio dBFS", not has(topics, "frigate/+/audio/dBFS"))
local dirty = buildSubscriptionTopics({"person"}, {"bark","rms","dBFS"})
check("telemetry labels are filtered out of audio subscriptions",
      not has(dirty, "frigate/+/audio/rms") and not has(dirty, "frigate/+/audio/dBFS"))
check("no bare wildcard subscription", not has(topics, "frigate/+/+") and not has(topics, "frigate/#"))

-- Whitelist and subscriptions come from one source and cannot disagree.
setResolvedLabels({"person","package"}, {"bark","glass"})
check("whitelist matches resolved audio labels",
      AUDIO_DETECTION_TYPES.bark == true and AUDIO_DETECTION_TYPES.glass == true)
check("whitelist excludes unresolved audio labels", AUDIO_DETECTION_TYPES.speech == nil)
check("whitelist never contains telemetry",
      AUDIO_DETECTION_TYPES.rms == nil and AUDIO_DETECTION_TYPES.dBFS == nil)

-- An object label outside the old four must now be forwarded.
-- Uses "bbq", the only camera registered in the C4:PersistGetValue mock above;
-- an unmanaged camera name would be dropped by sendToCamera regardless of label.
sent = {}
handleMQTTForTest("frigate/bbq/package", "1")
local pk = findSent("FRIGATE_DETECTION")
check("package count message is forwarded", pk ~= nil)
check("forwarded with the right object type", pk and pk.params.object_type == "package",
      pk and pk.params.object_type)

-- The zone branch (frigate/<camera>/<zone>/<object>) has the same
-- resolved-set filter as the object branch above but was previously
-- untested end to end — a mutation there would pass silently otherwise.
sent = {}
handleMQTTForTest("frigate/bbq/driveway/package", "1")
local zn = findSent("FRIGATE_ZONE")
check("zone count message is forwarded", zn ~= nil)
check("forwarded with the right zone", zn and zn.params.zone == "driveway", zn and zn.params.zone)
check("forwarded with the right object type", zn and zn.params.object_type == "package",
      zn and zn.params.object_type)

-- The fallback label sets are what the driver uses when Frigate's config
-- cannot be read — pin their contents so a future edit can't silently
-- narrow them back (that exact regression, dropping "package", is #29).
local fbObj, fbAud = getFallbackLabels()
check("fallback objects include package", has(fbObj, "package"))
check("fallback objects include the original four",
      has(fbObj, "person") and has(fbObj, "car") and has(fbObj, "dog") and has(fbObj, "cat"))
check("fallback audio includes glass, shatter, car_alarm",
      has(fbAud, "glass") and has(fbAud, "shatter") and has(fbAud, "car_alarm"))
check("fallback audio includes the original five",
      has(fbAud, "speech") and has(fbAud, "bark") and has(fbAud, "scream")
      and has(fbAud, "yell") and has(fbAud, "fire_alarm"))
check("fallback audio never contains telemetry",
      not has(fbAud, "rms") and not has(fbAud, "dBFS"))

------------------------------------------------------------------------
-- Re-subscription when resolved labels change (final-fix Finding A)
--
-- setResolvedLabels() must push the updated set to the broker when MQTT is
-- already connected — otherwise the subscription list (fixed at connect
-- time) can permanently disagree with the whitelist it also derives, and a
-- label added via Discover Cameras never reaches Control4 until an
-- unrelated MQTT reconnect happens to occur.
------------------------------------------------------------------------
local mqttSubscribeCalls = {}
local mqttOnConnectCb = nil
function C4:MQTT(clientId)
    local client = {}
    function client:SetUsernameAndPassword(u, p) end
    function client:OnConnect(cb) mqttOnConnectCb = cb end
    function client:OnDisconnect(cb) end
    function client:OnMessage(cb) end
    function client:Connect(host, port, keepalive) end
    function client:Disconnect() end
    function client:Subscribe(topic, qos) mqttSubscribeCalls[#mqttSubscribeCalls + 1] = topic end
    function client:ReasonCodeToString(code) return tostring(code) end
    return client
end

Properties["MQTT Broker"] = "192.168.1.60"

-- Known baseline before connecting, independent of whatever earlier tests
-- above left RESOLVED_OBJECT_LABELS/RESOLVED_AUDIO_LABELS set to.
setResolvedLabels({"person", "car"}, {"bark"})

ExecuteCommand("ReconnectMQTT", {})
check("MQTT client created on ReconnectMQTT", mqttOnConnectCb ~= nil)

mqttOnConnectCb(nil, 0, nil, nil)  -- simulate broker CONNACK (reasonCode 0)
check("initial connect subscribes using the resolved set", #mqttSubscribeCalls > 0, #mqttSubscribeCalls)

mqttSubscribeCalls = {}
setResolvedLabels({"person", "car"}, {"bark"})
check("resolving an identical label set does not re-subscribe",
      #mqttSubscribeCalls == 0, #mqttSubscribeCalls)

mqttSubscribeCalls = {}
setResolvedLabels({"person", "car", "bicycle"}, {"bark"})
check("resolving a changed label set re-subscribes", #mqttSubscribeCalls > 0, #mqttSubscribeCalls)
check("re-subscription includes the new label's object-count topic",
      has(mqttSubscribeCalls, "frigate/+/bicycle"))
check("re-subscription adds no nonexistent zone topic for the new label",
      not has(mqttSubscribeCalls, "frigate/+/+/bicycle"))

------------------------------------------------------------------------
-- Per-camera label forwarding (#28, #29)
------------------------------------------------------------------------
RESOLVED_PER_CAMERA = {
    bbq        = { objects = {"person"},          audio = {"bark","speech"} },
    front_door = { objects = {"package","person"}, audio = {"bark","glass","speech"} },
}

sent = {}
sendCameraConfigForTest("front_door", 1586)
local cfg = findSent("SET_FRIGATE_CONFIG")
check("sends SET_FRIGATE_CONFIG", cfg ~= nil)
check("object_labels is a comma-separated string",
      cfg and cfg.params.object_labels == "package,person", cfg and cfg.params.object_labels)
check("audio_labels is a comma-separated string",
      cfg and cfg.params.audio_labels == "bark,glass,speech", cfg and cfg.params.audio_labels)
check("existing params still present",
      cfg and cfg.params.camera_name == "front_door" and cfg.params.host ~= nil)

-- A camera absent from the resolved map must still get a usable config.
sent = {}
sendCameraConfigForTest("unknown_cam", 1600)
local cfg2 = findSent("SET_FRIGATE_CONFIG")
check("unknown camera still receives config", cfg2 ~= nil)
check("unknown camera gets empty label lists",
      cfg2 and cfg2.params.object_labels == "" and cfg2.params.audio_labels == "",
      cfg2 and cfg2.params.object_labels)

-- Auto-update release selection (#34). The release after a rejected one used
-- to be skipped, so a prerelease at the top of GitHub's list hid the stable
-- release beneath it from every Release-channel install.
local function rel(tag, prerelease, draft)
    return '{"url":"u","html_url":"https://github.com/x/y/releases/tag/' .. tag .. '",'
        .. '"author":{"login":"a","html_url":"https://github.com/a"},'
        .. '"tag_name":"' .. tag .. '","draft":' .. tostring(draft or false)
        .. ',"prerelease":' .. tostring(prerelease)
        .. ',"assets":[{"name":"frigate-nvr.c4z","browser_download_url":"https://dl/' .. tag .. '/frigate-nvr.c4z"},'
        .. '{"name":"frigate-camera.c4z","browser_download_url":"https://dl/' .. tag .. '/frigate-camera.c4z"}]}'
end
local function list(...) return "[" .. table.concat({...}, ",") .. "]" end
local function pick(body, channel)
    local r = selectReleaseForTest(body, channel)
    return r and r.tag or nil, r
end

local betaOnTop = list(rel("v1.0.1-beta", true), rel("v1.0.0", false), rel("v0.9.0-rc.2", true))
check("Release channel finds the stable release beneath a prerelease",
      pick(betaOnTop, "Release") == "v1.0.0", (pick(betaOnTop, "Release")))
check("Beta channel takes the prerelease on top",
      pick(betaOnTop, "Beta") == "v1.0.1-beta", (pick(betaOnTop, "Beta")))

local twoBetas = list(rel("v1.1.0-beta", true), rel("v1.0.2-rc.1", true), rel("v1.0.1", false), rel("v1.0.0", false))
check("Release channel passes over consecutive prereleases",
      pick(twoBetas, "Release") == "v1.0.1", (pick(twoBetas, "Release")))

local draftOnTop = list(rel("v2.0.0", false, true), rel("v1.0.1-beta", true), rel("v1.0.0", false))
check("Beta channel takes the release right after a draft",
      pick(draftOnTop, "Beta") == "v1.0.1-beta", (pick(draftOnTop, "Beta")))
check("Release channel skips a draft and a prerelease",
      pick(draftOnTop, "Release") == "v1.0.0", (pick(draftOnTop, "Release")))

local stableOnTop = list(rel("v1.0.1", false), rel("v1.0.1-beta", true), rel("v1.0.0", false))
check("Release channel takes a stable release on top", pick(stableOnTop, "Release") == "v1.0.1")
check("Beta channel takes a stable release on top",    pick(stableOnTop, "Beta") == "v1.0.1")

local onlyBetas = list(rel("v0.9.0-rc.2", true), rel("v0.9.0-rc.1", true))
check("Release channel returns nothing when every release is a prerelease",
      pick(onlyBetas, "Release") == nil, (pick(onlyBetas, "Release")))

-- Assets and prerelease flag must come from the chosen release, not a neighbour.
local _, chosen = pick(betaOnTop, "Release")
check("chosen release carries its own assets",
      chosen and chosen.assets["frigate-nvr.c4z"] == "https://dl/v1.0.0/frigate-nvr.c4z",
      chosen and chosen.assets["frigate-nvr.c4z"])
check("chosen release carries its own prerelease flag", chosen and chosen.prerelease == false)
local _, chosenBeta = pick(betaOnTop, "Beta")
check("prerelease on top carries its own assets",
      chosenBeta and chosenBeta.assets["frigate-camera.c4z"] == "https://dl/v1.0.1-beta/frigate-camera.c4z",
      chosenBeta and chosenBeta.assets["frigate-camera.c4z"])

------------------------------------------------------------------------
-- frigate/reviews
------------------------------------------------------------------------
-- A review segment that has just ended, before any GenAI summary exists.
sent = {}
local okEnd = pcall(handleReviewJSON, [[
{"type":"end",
 "before":{"id":"1755012345.1-rev","camera":"bbq","severity":"alert",
           "start_time":1755012345.5,"end_time":null,
           "data":{"objects":["person"],"sub_labels":[],"zones":["driveway"],
                   "detections":["1755012345.1-abc"]}},
 "after":{"id":"1755012345.1-rev","camera":"bbq","severity":"alert",
          "start_time":1755012345.5,"end_time":1755012399.0,
          "data":{"objects":["person","car"],"sub_labels":["Joe"],
                  "zones":["driveway","street"],
                  "detections":["1755012345.1-abc"]}}}
]])
check("handleReviewJSON does not raise", okEnd, err)
local rev = findSent("FRIGATE_REVIEW")
check("sends FRIGATE_REVIEW", rev ~= nil)
check("routed to the camera's device id", rev and rev.deviceId == 1586,
      rev and rev.deviceId)
check("forwards the review id",
      rev and rev.params.id == "1755012345.1-rev", rev and rev.params.id)
check("forwards the message type", rev and rev.params.review_type == "end")
check("forwards the severity", rev and rev.params.severity == "alert")
-- Fields must come from `after`, not the first match inside `before`.
check("objects come from after, not before",
      rev and rev.params.objects == "person, car", rev and rev.params.objects)
check("sub labels come from after",
      rev and rev.params.sub_labels == "Joe", rev and rev.params.sub_labels)
check("zones come from after",
      rev and rev.params.zones == "driveway, street", rev and rev.params.zones)
check("start time is forwarded as a number",
      rev and rev.params.start_time == 1755012345.5, rev and rev.params.start_time)
check("no summary yet", rev and rev.params.title == "", rev and rev.params.title)

-- The GenAI summary, published separately once it has been generated.
sent = {}
pcall(handleReviewJSON, [[
{"type":"genai",
 "before":{"id":"1755012345.1-rev","camera":"bbq","severity":"alert",
           "start_time":1755012345.5,
           "data":{"objects":["person"],"sub_labels":[],"zones":[]}},
 "after":{"id":"1755012345.1-rev","camera":"bbq","severity":"alert",
          "start_time":1755012345.5,
          "data":{"objects":["person"],"sub_labels":[],"zones":[],
                  "metadata":{"title":"Person taking out trash",
                              "scene":"A person walks from the side gate...",
                              "shortSummary":"Someone took the bins out.",
                              "confidence":0.92,"other_concerns":[],
                              "potential_threat_level":0}}}}
]])
local gen = findSent("FRIGATE_REVIEW")
check("the genai message is forwarded", gen ~= nil)
check("message type is genai", gen and gen.params.review_type == "genai")
check("the title is extracted from data.metadata",
      gen and gen.params.title == "Person taking out trash", gen and gen.params.title)
check("the short summary is extracted",
      gen and gen.params.summary == "Someone took the bins out.", gen and gen.params.summary)
check("the threat level is extracted",
      gen and gen.params.threat_level == 0, gen and gen.params.threat_level)

-- A raised threat level must survive, not be read as the default.
sent = {}
pcall(handleReviewJSON, [[
{"type":"genai","before":{},
 "after":{"id":"r2","camera":"bbq","severity":"alert","start_time":1,
          "data":{"objects":["person"],
                  "metadata":{"title":"Someone trying door handles",
                              "shortSummary":"A person tried several doors.",
                              "potential_threat_level":2}}}}
]])
local threat = findSent("FRIGATE_REVIEW")
check("a raised threat level is forwarded",
      threat and threat.params.threat_level == 2, threat and threat.params.threat_level)

-- Interim messages are noise: one incident should not produce several entries.
sent = {}
pcall(handleReviewJSON, [[
{"type":"new","before":{},"after":{"id":"r3","camera":"bbq","severity":"alert",
 "start_time":1,"data":{"objects":["person"]}}}
]])
check("a 'new' review is not forwarded", findSent("FRIGATE_REVIEW") == nil)
sent = {}
pcall(handleReviewJSON, [[
{"type":"update","before":{},"after":{"id":"r3","camera":"bbq","severity":"alert",
 "start_time":1,"data":{"objects":["person"]}}}
]])
check("an 'update' review is not forwarded", findSent("FRIGATE_REVIEW") == nil)

sent = {}
check("a review with no camera does not raise",
      pcall(handleReviewJSON, [[{"type":"end","after":{"id":"r4","severity":"alert"}}]]))
check("a review with no camera is dropped", findSent("FRIGATE_REVIEW") == nil)
check("an empty review payload does not raise", pcall(handleReviewJSON, ""))

------------------------------------------------------------------------
-- frigate/tracked_object_update
------------------------------------------------------------------------
sent = {}
local okDesc = pcall(handleObjectDescription,
  [[{"type":"description","id":"1755012345.1-abc","camera":"bbq",
     "description":"A delivery driver leaves a parcel by the door."}]])
check("handleObjectDescription does not raise", okDesc)
local desc = findSent("FRIGATE_OBJECT_DESCRIPTION")
check("sends FRIGATE_OBJECT_DESCRIPTION", desc ~= nil)
check("routed to the camera's device id", desc and desc.deviceId == 1586)
check("forwards the description text",
      desc and desc.params.description == "A delivery driver leaves a parcel by the door.",
      desc and desc.params.description)
check("forwards the tracked object id",
      desc and desc.params.id == "1755012345.1-abc", desc and desc.params.id)

-- tracked_object_update carries other types too; only descriptions matter here.
sent = {}
pcall(handleObjectDescription,
  [[{"type":"end","id":"1755012345.1-abc","camera":"bbq"}]])
check("a non-description update is ignored",
      findSent("FRIGATE_OBJECT_DESCRIPTION") == nil)
sent = {}
pcall(handleObjectDescription,
  [[{"type":"description","id":"x","camera":"bbq","description":""}]])
check("an empty description is ignored",
      findSent("FRIGATE_OBJECT_DESCRIPTION") == nil)

------------------------------------------------------------------------
-- Zone topics are not cameras
------------------------------------------------------------------------
-- Frigate publishes zone counts on frigate/<zone>/<object>, the same shape
-- as frigate/<camera>/<object>. Without the configured zone names, every
-- zone looked like a camera that did not exist.
local CONFIG = [[
{"mqtt":{"host":"192.168.1.50","port":1883},
 "cameras":{
   "bbq":{"ffmpeg":{"inputs":[{"path":"rtsp://x","roles":["detect"]}]},
          "detect":{"width":1280,"height":720},
          "zones":{"valid_area":{"coordinates":"0,0,1,1"},
                   "valid_area_bottom":{"coordinates":"0,0,1,1"}}},
   "driveway":{"ffmpeg":{"inputs":[]},
               "zones":{"street":{"coordinates":"0,0,1,1"}}},
   "nozones":{"ffmpeg":{"inputs":[]}}}}
]]
buildZoneMap(CONFIG, { "bbq", "driveway", "nozones" })
check("a camera's zones are mapped to it",
      zoneToCamera["valid_area"] == "bbq"
      and zoneToCamera["valid_area_bottom"] == "bbq",
      tostring(zoneToCamera["valid_area"]))
check("each camera's zones map to that camera",
      zoneToCamera["street"] == "driveway", tostring(zoneToCamera["street"]))
check("a camera with no zones adds none", zoneToCamera["nozones"] == nil)
check("camera names are not treated as zones", zoneToCamera["bbq"] == nil)
-- The walker must skip into zones only, not pick up sibling config keys.
check("sibling config keys are not mistaken for zones",
      zoneToCamera["ffmpeg"] == nil and zoneToCamera["detect"] == nil
      and zoneToCamera["coordinates"] == nil,
      tostring(zoneToCamera["detect"]))

-- The live symptom: a zone count arriving as if it were a camera.
sent = {}
onMQTTMessageForTest("frigate/valid_area/person", "1")
local z = findSent("FRIGATE_ZONE")
check("a zone count is routed as a zone event", z ~= nil)
check("it goes to the camera that owns the zone",
      z and z.deviceId == 1586, z and z.deviceId)
check("the zone name is forwarded", z and z.params.zone == "valid_area",
      z and z.params.zone)
check("the object type is forwarded", z and z.params.object_type == "person",
      z and z.params.object_type)
check("the count is forwarded as a number", z and z.params.count == 1,
      z and z.params.count)
check("a zone is never reported as an unmatched camera",
      findSent("FRIGATE_DETECTION") == nil)

-- Zero means the zone cleared, which the camera driver reads as an exit.
sent = {}
onMQTTMessageForTest("frigate/valid_area/person", "0")
local zc = findSent("FRIGATE_ZONE")
check("a cleared zone is forwarded with count 0",
      zc and zc.params.count == 0, zc and zc.params.count)

-- Zone objects follow the same config-resolved label set as camera objects
-- (#28, #29): a package in a front-door zone is routed, an untracked label
-- is not.
local savedObj, savedAud = RESOLVED_OBJECT_LABELS, RESOLVED_AUDIO_LABELS
RESOLVED_OBJECT_LABELS = { "package", "person" }
sent = {}
onMQTTMessageForTest("frigate/valid_area/package", "1")
check("a zone count for a configured label is routed",
      findSent("FRIGATE_ZONE") ~= nil)
sent = {}
onMQTTMessageForTest("frigate/valid_area/bicycle", "1")
check("a zone count for an untracked label is not",
      findSent("FRIGATE_ZONE") == nil)
check("and is not mistaken for a camera either",
      findSent("FRIGATE_DETECTION") == nil)
RESOLVED_OBJECT_LABELS, RESOLVED_AUDIO_LABELS = savedObj, savedAud

-- A real camera must still be routed as a camera.
sent = {}
onMQTTMessageForTest("frigate/bbq/person", "1")
check("a camera count is still a detection", findSent("FRIGATE_DETECTION") ~= nil)
check("a camera count is not a zone event", findSent("FRIGATE_ZONE") == nil)

-- Other zone sub-topics must not fall through and look like a camera.
sent = {}
onMQTTMessageForTest("frigate/valid_area/person/active", "1")
check("a zone's /active topic is swallowed, not mistaken for a camera",
      #sent == 0, #sent)

-- MQTT connects before the config fetch returns and Frigate's zone counts are
-- retained, so a zone is usually recorded as an unmatched camera first.
-- Nothing else would ever clear it: unmatched entries are only cleared when a
-- name resolves to a camera device, which a zone never does.
zoneToCamera = {}
sent = {}
onMQTTMessageForTest("frigate/valid_area/person", "1")
check("before the config arrives, a zone is recorded as unmatched",
      unmatchedForTest()["valid_area"] == true)
buildZoneMap(CONFIG, { "bbq", "driveway", "nozones" })
check("learning the zones clears them from the unmatched list",
      unmatchedForTest()["valid_area"] == nil
      and unmatchedForTest()["valid_area_bottom"] == nil)
check("a genuinely unknown name is left in the unmatched list",
      (function()
          zoneToCamera = {}
          sent = {}
          onMQTTMessageForTest("frigate/not_a_camera/person", "1")
          buildZoneMap(CONFIG, { "bbq", "driveway", "nozones" })
          return unmatchedForTest()["not_a_camera"] == true
      end)())

-- An unknown name is still an unmatched camera, which is the real warning.
sent = {}
onMQTTMessageForTest("frigate/not_a_thing/person", "1")
check("an unknown name is still treated as a camera",
      findSent("FRIGATE_ZONE") == nil)

------------------------------------------------------------------------
-- Every topic shape survives the router
------------------------------------------------------------------------
-- A driver.lua is read top to bottom, so a local defined below its caller
-- is a global that was never set: the call raises only when that branch is
-- reached. frigate/available = online did exactly that in a shipped build,
-- because checkStatus is defined after the router that calls it. Driving
-- every topic shape through the router is what catches it.
buildZoneMap(CONFIG, { "bbq", "driveway", "nozones" })
local topics = {
    { "frigate/available",                    "online" },
    { "frigate/available",                    "offline" },
    { "frigate/events",                       '{"type":"new","after":{"camera":"bbq","label":"person"}}' },
    { "frigate/reviews",                      '{"type":"end","after":{"id":"r","camera":"bbq","severity":"alert","start_time":1,"data":{"objects":["person"]}}}' },
    { "frigate/tracked_object_update",        '{"type":"description","id":"e","camera":"bbq","description":"text"}' },
    { "frigate/bbq/person",                   "1" },
    { "frigate/bbq/person",                   "0" },
    { "frigate/bbq/car",                      "2" },
    { "frigate/bbq/motion",                   "ON" },
    { "frigate/bbq/motion",                   "OFF" },
    { "frigate/bbq/detect/state",             "ON" },
    { "frigate/bbq/recordings/state",         "OFF" },
    { "frigate/bbq/audio/speech",             "1" },
    { "frigate/bbq/audio/rms",                "0.4" },
    { "frigate/valid_area/person",            "1" },
    { "frigate/valid_area/person/active",     "1" },
    { "frigate/unknown_thing/person",         "1" },
    -- Shapes the driver should ignore without raising.
    { "frigate/available",                    "" },
    { "frigate/events",                       "" },
    { "frigate/reviews",                      "not json" },
    { "frigate/tracked_object_update",        "" },
    { "frigate",                              "x" },
    { "notfrigate/bbq/person",                "1" },
    { "frigate/bbq",                          "1" },
    { "frigate/bbq/person/extra/deep",        "1" },
}
local brokeTopics = {}
for _, t in ipairs(topics) do
    sent = {}
    local okT, errT = pcall(onMQTTMessageForTest, t[1], t[2])
    if not okT then
        brokeTopics[#brokeTopics + 1] = t[1] .. " = '" .. tostring(t[2])
                                        .. "' -> " .. tostring(errT)
    end
end
check("every MQTT topic shape survives the router", #brokeTopics == 0,
      table.concat(brokeTopics, " | "))

------------------------------------------------------------------------
-- Replaying reviews into the Timeline
------------------------------------------------------------------------
-- /api/review returns the same object shape as an MQTT review's `after`,
-- newest first. Shape taken from a live Frigate 0.18.3.
urlGetResponses = { ["/api/review"] = [[
[{"id":"1795557732.665197-02w8qb","camera":"bbq","start_time":1795557732.665197,
  "end_time":1795557755.062604,"severity":"alert",
  "thumb_path":"/media/frigate/clips/review/thumb-bbq-1795557732.webp",
  "has_been_reviewed":false,
  "data":{"detections":["1795557732.1-aaa"],"objects":["person"],
          "verified_objects":[],"sub_labels":[],"zones":[],"audio":[],
          "thumb_time":1795557740}},
 {"id":"1795547797.540353-xv4v6s","camera":"driveway","start_time":1795547797.540353,
  "end_time":1795547802.960775,"severity":"alert",
  "thumb_path":"/media/frigate/clips/review/thumb-driveway-1795547797.webp",
  "has_been_reviewed":false,
  "data":{"detections":["1795547796.887255-qdb6tc"],"objects":["car"],
          "verified_objects":[],"sub_labels":[],"zones":[],"audio":[],
          "thumb_time":1795547800,
          "metadata":{"observations":[],"scene":"A car pulls in and stops.",
                      "title":"Stationary Car in Driveway",
                      "shortSummary":"A silver car parked in the driveway.",
                      "confidence":0.91,"potential_threat_level":0,
                      "other_concerns":[],"time":"08:12"}}}]
]] }

sent, urlGetCalls = {}, {}
local okReplay, errReplay = pcall(replayReviews, 50)
check("replayReviews does not raise", okReplay, errReplay)
check("it asks the API for review items",
      (urlGetCalls[1] or ""):find("/api/review?limit=50", 1, true) ~= nil,
      urlGetCalls[1])

local forwarded = {}
for _, m in ipairs(sent) do
    if m.command == "FRIGATE_REVIEW" then forwarded[#forwarded + 1] = m end
end
-- Only "bbq" resolves to a device here; "driveway" is not managed in this
-- harness, so it is counted as unmatched rather than forwarded.
check("a review for a known camera is forwarded", #forwarded == 1, #forwarded)
check("it is sent as genai, so the child does not wait for a summary",
      forwarded[1] and forwarded[1].params.review_type == "genai",
      forwarded[1] and forwarded[1].params.review_type)
check("a live review is not flagged as a replay",
      (function()
          sent = {}
          handleReviewJSON([[{"type":"end","before":{},"after":{"id":"liveflag",
            "camera":"bbq","severity":"alert","start_time":1,
            "data":{"objects":["person"]}}}]])
          local m = findSent("FRIGATE_REVIEW")
          return m and m.params.replay == "false"
      end)())
check("the review id is carried, so the child can deduplicate",
      forwarded[1] and forwarded[1].params.id == "1795557732.665197-02w8qb",
      forwarded[1] and forwarded[1].params.id)
check("the original start time is carried, not the replay time",
      forwarded[1] and forwarded[1].params.start_time == 1795557732.665197,
      forwarded[1] and forwarded[1].params.start_time)
check("a replayed review is flagged as a replay",
      forwarded[1] and forwarded[1].params.replay == "true",
      forwarded[1] and forwarded[1].params.replay)
check("the tracked object is carried, so the entry can have a picture",
      forwarded[1] and forwarded[1].params.detections == "1795557732.1-aaa",
      forwarded[1] and forwarded[1].params.detections)

-- A row with a summary must keep it; one without must not invent one.
sent = {}
C4.PersistGetValue = function(self, key)
    if key == "managed_cameras" then
        return { bbq = { deviceId = 1586, proxyId = 5001 },
                 driveway = { deviceId = 1590, proxyId = 5002 } }
    end
end
replayReviews(50)
local byCam = {}
for _, m in ipairs(sent) do
    if m.command == "FRIGATE_REVIEW" then byCam[m.params.id] = m.params end
end
check("both cameras are forwarded when both are managed",
      byCam["1795557732.665197-02w8qb"] and byCam["1795547797.540353-xv4v6s"],
      tostring(#sent))
check("a replayed summary keeps its title",
      (byCam["1795547797.540353-xv4v6s"] or {}).title == "Stationary Car in Driveway",
      (byCam["1795547797.540353-xv4v6s"] or {}).title)
check("a row with no summary carries an empty title, not a made-up one",
      (byCam["1795557732.665197-02w8qb"] or {}).title == "",
      (byCam["1795557732.665197-02w8qb"] or {}).title)
check("the object list survives for the fallback label",
      (byCam["1795557732.665197-02w8qb"] or {}).objects == "person",
      (byCam["1795557732.665197-02w8qb"] or {}).objects)

-- Guard rails.
sent, urlGetCalls = {}, {}
replayReviews(9999)
check("an oversized limit is clamped",
      (urlGetCalls[1] or ""):find("limit=200", 1, true) ~= nil, urlGetCalls[1])
sent, urlGetCalls = {}, {}
replayReviews(nil)
check("no limit given uses the default",
      (urlGetCalls[1] or ""):find("limit=50", 1, true) ~= nil, urlGetCalls[1])

urlGetResponses = {}
sent = {}
check("an API error does not raise", pcall(replayReviews, 10))
check("an API error forwards nothing", #sent == 0, #sent)

urlGetResponses = { ["/api/review"] = "[]" }
sent = {}
check("an empty result does not raise", pcall(replayReviews, 10))
check("an empty result forwards nothing", #sent == 0, #sent)

------------------------------------------------------------------------
-- State classification
------------------------------------------------------------------------
sent = {}
onMQTTMessageForTest("frigate/bbq/classification/pool_shade_main", "Open")
local cls = findSent("FRIGATE_CLASSIFICATION")
check("a classification state is forwarded to its camera",
      cls ~= nil and cls.deviceId == 1586 and cls.params.model == "pool_shade_main"
      and cls.params.state == "Open", cls and (cls.params.model .. "=" .. cls.params.state))

sent = {}
onMQTTMessageForTest("frigate/bbq/classification/state", "Closed")
cls = findSent("FRIGATE_CLASSIFICATION")
check("a model named state is not taken for detect/state",
      cls ~= nil and cls.params.model == "state" and findSent("FRIGATE_STATE") == nil)

local classCfg = [[{"cameras":{"bbq":{"zones":{}},"pool":{"zones":{}}},
  "classification":{"bird":{"enabled":false},"custom":{
    "pool_shade_main":{"name":"pool_shade_main","threshold":0.8,
      "state_config":{"cameras":{"bbq":{"crop":[0,0,1,1]},"pool":{"crop":[0,0,1,1]}},"interval":10}},
    "visitor":{"name":"visitor","object_config":{"objects":["person"]}}}}}]]
local models = classificationModelsFrom(classCfg)
check("state models are read from classification.custom",
      #models == 1 and models[1].model == "pool_shade_main" and #models[1].cameras == 2,
      #models)

urlGetResponses = { ["/api/classification/pool_shade_main/dataset"] =
    [[{"categories":{"Open":["a.webp"],"Closed":["b.webp"],"Invalid":[]},"training_metadata":null}]] }
sent, urlGetCalls = {}, {}
sendClassificationModels(classCfg)
local modelMsgs = {}
for _, m in ipairs(sent) do
    if m.command == "FRIGATE_CLASSIFICATION_MODEL" then modelMsgs[#modelMsgs + 1] = m end
end
check("each camera with a driver gets its model and classes",
      #modelMsgs == 1 and modelMsgs[1].deviceId == 1586
      and modelMsgs[1].params.states == "Open,Closed,Invalid",
      #modelMsgs == 1 and modelMsgs[1].params.states or #modelMsgs)

urlGetResponses = {}
sent = {}
check("an unreadable dataset does not raise", pcall(sendClassificationModels, classCfg))
check("config without classification yields no models",
      #classificationModelsFrom([[{"cameras":{}}]]) == 0)

realWrite(failures == 0 and "\nALL PASS\n" or ("\n" .. failures .. " FAILURE(S)\n"))
os.exit(failures == 0 and 0 or 1)
