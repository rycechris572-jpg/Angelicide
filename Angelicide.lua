-- Angelicide: auto block for near M1s, and the side dash M1 with a predictor that reads side dashes only.

-- Check for table that is shared between executions.
if not shared then
	return warn("No shared, no script.")
end

-- Put a previous run away before anything else.
if shared.Angelicide then
	pcall(shared.Angelicide.detach)
end

-- Services.
local playersService = game:GetService("Players")
local runService = game:GetService("RunService")
local userInputService = game:GetService("UserInputService")
local statsService = game:GetService("Stats")
local httpService = game:GetService("HttpService")
local coreGui = game:GetService("CoreGui")

-- Constants.
local BLOCK_KEY = Enum.KeyCode.F
local MENU_KEY = Enum.KeyCode.RightShift
local BLOCK_MAX_LENGTH = 1.6
local DASH_SPEED = 30
local SIDE_BURST_SPEED = 34
local SIDE_SLOW_SPEED = 22
local SIDE_SIDEWAYS_DOT = 0.65
-- Seconds ahead the side dash predictor looks: roughly how long an M1 takes to land.
local SIDE_HORIZON = 0.32
local CONFIG_FOLDER = "angelicide"
local CONFIG_FILE = CONFIG_FOLDER .. "/config.json"

local DASH_TYPES = {
	["10480793962"] = "SIDE",
	["10480796021"] = "SIDE",
	["10491993682"] = "BACK",
	["10479335397"] = "FRONT",
}

local ACTION_PRIORITIES = {
	[Enum.AnimationPriority.Action] = true,
	[Enum.AnimationPriority.Action2] = true,
	[Enum.AnimationPriority.Action3] = true,
	[Enum.AnimationPriority.Action4] = true,
}

local DEFAULTS = {
	autoBlock = true,
	blockRange = 14,
	blockAim = 50,
	blockPad = 150,
	sideM1 = true,
	sidePredict = true,
	faceCatch = true,
	closeMode = true,
	closeRange = 15,
	closeDelay = 0,
	farMode = true,
	farRange = 40,
	farDelay = 100,
	logging = false,
}

local COLORS = {
	window = Color3.fromRGB(10, 9, 14),
	field = Color3.fromRGB(32, 30, 40),
	border = Color3.fromRGB(52, 48, 66),
	accent = Color3.fromRGB(154, 77, 255),
	text = Color3.fromRGB(240, 240, 244),
	dim = Color3.fromRGB(150, 146, 162),
}

-- State.
local localPlayer = playersService.LocalPlayer
local Angelicide = {}
local connections = {}
local Settings = {}
local Config = {}
local Input = { lastM1 = 0 }
local Block = { down = false, untilAt = 0, pausedUntil = 0 }
local Enemies = { map = {} }
local Threats = { active = {}, seen = setmetatable({}, { __mode = "k" }), pollAt = 0 }
local Handlers = {}
local Gui = { order = 0 }
local remoteCache = nil
local pingAverage = 60
local pingAt = 0
local saveQueued = false

for key, value in pairs(DEFAULTS) do
	Settings[key] = value
end

---Print a line when logging is on.
---@param text string
local function log(text)
	if Settings.logging then
		print("[angelicide] " .. text)
	end
end

---Connect a signal and keep the connection for detach.
---@param signal RBXScriptSignal
---@param callback function
---@return RBXScriptConnection
local function connect(signal, callback)
	local connection = signal:Connect(callback)
	table.insert(connections, connection)
	return connection
end

---Seconds the server is ahead of what we see.
---@return number
local function pingLead()
	return math.clamp(pingAverage / 2000, 0, 0.2)
end

---Our root and humanoid while we are alive.
---@return BasePart?, Humanoid?
local function getMe()
	local character = localPlayer.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if humanoid and root and humanoid.Health > 0 then
		return root, humanoid
	end

	return nil, nil
end

---The Communicate remote under our character.
---@return RemoteEvent?
local function getRemote()
	local character = localPlayer.Character
	if remoteCache and remoteCache.Parent and character and remoteCache:IsDescendantOf(character) then
		return remoteCache
	end

	remoteCache = nil
	local found = character and character:FindFirstChild("Communicate", true)
	if found and found:IsA("RemoteEvent") then
		remoteCache = found
	end

	return remoteCache
end

---Numeric id of a track's animation.
---@param track AnimationTrack
---@return string?
local function trackId(track)
	local animation = track.Animation
	return animation and string.match(animation.AnimationId, "%d+") or nil
end

---Flat speed of an enemy, to tell a dash from a swing.
---@param root BasePart
---@return number
local function flatSpeed(root)
	return (root.AssemblyLinearVelocity * Vector3.new(1, 0, 1)).Magnitude
end

---Whether we swung within the window: our own clicks and swing animations both count.
---@param now number
---@param window number
---@return boolean
local function weSwung(now, window)
	return now - (Threats.ownAt or 0) < window or now - Input.lastM1 < window
end

---Whether we really swung within the window: a click the script sent or an action animation of ours.
---@param now number
---@param window number
---@return boolean
local function weReallySwung(now, window)
	return now - Input.lastM1 < window or now - (Threats.ownSwingAt or 0) < window
end

-- Config.

---Load the saved settings over the defaults.
function Config.load()
	if not (isfile and readfile and isfile(CONFIG_FILE)) then
		return
	end

	local ok, data = pcall(function()
		return httpService:JSONDecode(readfile(CONFIG_FILE))
	end)
	if not ok or type(data) ~= "table" then
		return
	end

	for key, default in pairs(DEFAULTS) do
		if type(data[key]) == type(default) then
			Settings[key] = data[key]
		end
	end
end

---Write the settings to disk.
function Config.save()
	if not writefile then
		return
	end

	pcall(function()
		if isfolder and makefolder and not isfolder(CONFIG_FOLDER) then
			makefolder(CONFIG_FOLDER)
		end

		writefile(CONFIG_FILE, httpService:JSONEncode(Settings))
	end)
end

---Save a moment from now, so a dragged slider writes once.
function Config.queueSave()
	if saveQueued then
		return
	end

	saveQueued = true
	task.delay(1, function()
		saveQueued = false
		Config.save()
	end)
end

-- Block.

---Send the block key down or up.
---@param want boolean
local function sendBlock(want)
	local remote = getRemote()
	if remote then
		remote:FireServer({ Goal = want and "KeyPress" or "KeyRelease", Key = BLOCK_KEY })
	end
end

---Hold block for at least this long; overlapping requests extend it.
---@param duration number
---@return number Deadline of the hold.
function Block.request(duration)
	Block.untilAt = math.max(Block.untilAt, os.clock() + duration)
	Block.update()
	return Block.untilAt
end

---Cut a hold short, only if nothing later extended it.
---@param deadline number?
function Block.cut(deadline)
	if deadline and Block.untilAt == deadline then
		Block.untilAt = 0
		Block.update()
	end
end

---Let go of block for a moment, the hold comes back after the pause if it is still wanted.
---@param seconds number
function Block.pause(seconds)
	Block.pausedUntil = os.clock() + seconds
	Block.update()
end

---Press or release the key so it matches what is wanted right now.
function Block.update()
	local now = os.clock()
	local want = now < Block.untilAt and now >= Block.pausedUntil
	if want ~= Block.down then
		Block.down = want
		if want then
			Block.pressedAt = now
		end

		sendBlock(want)
	end
end

---Forget every hold and release the key.
function Block.reset()
	Block.untilAt = 0
	Block.pausedUntil = 0
	if Block.down then
		Block.down = false
		sendBlock(false)
	end
end

-- Input.

---Click M1 through the remote.
---@param reason string
---@return boolean
function Input.m1(reason)
	local remote = getRemote()
	if not remote then
		log("M1 failed, no remote (" .. reason .. ")")
		return false
	end

	Input.lastM1 = os.clock()
	remote:FireServer({ Goal = "LeftClick", Mobile = true })
	task.delay(0.06, function()
		local current = getRemote()
		if current then
			current:FireServer({ Goal = "LeftClickRelease", Mobile = true })
		end
	end)

	return true
end

---Turn toward a target, so an M1 thrown after a dash that went around us still points at them.
---@param target BasePart
function Input.face(target)
	local root = getMe()
	if not (root and target and target.Parent) then
		return
	end

	local ahead = target.Position + target.AssemblyLinearVelocity * (pingLead() * 0.5 + 0.03)
	local flat = Vector3.new(ahead.X - root.Position.X, 0, ahead.Z - root.Position.Z)
	if flat.Magnitude > 0.5 then
		pcall(function()
			root.CFrame = CFrame.lookAt(root.Position, root.Position + flat)
		end)
	end
end

---M1 that works even while blocking, whether the script or the player holds block: block is released on
---the server first, because a held key, a touch button or a controller can all be blocking unseen.
---@param reason string
---@return boolean
function Input.m1Break(reason)
	if os.clock() - Input.lastM1 < 0.12 then
		return false
	end

	local blocking = Block.down or userInputService:IsKeyDown(BLOCK_KEY)
	local maybe = blocking or (userInputService.TouchEnabled and not userInputService.KeyboardEnabled)

	-- A key still held goes back down; the script's own hold resumes by itself.
	local function restore()
		task.delay(0.26, function()
			Block.update()
			if not Block.down and userInputService:IsKeyDown(BLOCK_KEY) then
				sendBlock(true)
			end
		end)
	end

	-- Drop the hold so the server sees block released before the click arrives.
	Block.pause(0.25)
	sendBlock(false)

	-- Not blocking that we can see: the click follows the release in the same frame, nothing waits.
	if not blocking then
		local sent = Input.m1(reason)
		if maybe then
			restore()
		end

		return sent
	end

	-- Really blocking: the release gets a moment to land first.
	Input.lastM1 = os.clock()
	task.delay(0.012, function()
		Input.lastM1 = 0
		Input.m1(reason)
	end)
	restore()

	return true
end

-- Geometry.

---Flat distance to us and how directly the enemy points at us, as a dot product.
---@param enemyRoot BasePart
---@param myRoot BasePart
---@return number, number
local function measure(enemyRoot, myRoot)
	local offset = (myRoot.Position - enemyRoot.Position) * Vector3.new(1, 0, 1)
	local distance = offset.Magnitude
	local look = enemyRoot.CFrame.LookVector * Vector3.new(1, 0, 1)
	if distance < 0.1 or look.Magnitude < 0.1 then
		return distance, 1
	end

	return distance, look.Unit:Dot(offset.Unit)
end

---Whether the enemy points at us; point blank counts from any angle.
---@param distance number
---@param dot number
---@param cosLimit number
---@return boolean
local function aimedAt(distance, dot, cosLimit)
	return distance <= 4 or dot >= cosLimit
end

---How fast an enemy closes on us along the flat line between us; negative is moving away.
---@param enemyRoot BasePart
---@param myRoot BasePart
---@return number
local function closingSpeed(enemyRoot, myRoot)
	local offset = (myRoot.Position - enemyRoot.Position) * Vector3.new(1, 0, 1)
	if offset.Magnitude < 0.1 then
		return 0
	end

	local relative = (enemyRoot.AssemblyLinearVelocity - myRoot.AssemblyLinearVelocity) * Vector3.new(1, 0, 1)
	return relative:Dot(offset.Unit)
end

---The side dash predictor: how close an enemy will get to us within the horizon, from its real speed and
---heading. A dash that starts further out but sweeps across us counts as already inside. It only reads
---side dashes: anyone who is not in a side dash is read where they stand.
---@param enemyRoot BasePart
---@param myRoot BasePart
---@param record table Their record, for the movement measured from where they were seen.
---@return number
local function predictApproach(enemyRoot, myRoot, record)
	local horizon = pingLead() + SIDE_HORIZON
	local flat = Vector3.new(1, 0, 1)
	local offset = (enemyRoot.Position - myRoot.Position) * flat

	local dashing = record.sideAt ~= nil and os.clock() - record.sideAt < 0.9
	if not dashing then
		return offset.Magnitude
	end

	local velocity = (enemyRoot.AssemblyLinearVelocity - myRoot.AssemblyLinearVelocity) * flat

	-- The replicated velocity lags a fresh dash; the movement we saw frame to frame does not.
	local measured = record.vel
	if measured and measured.Magnitude > velocity.Magnitude then
		velocity = measured - myRoot.AssemblyLinearVelocity * flat
	end

	local speed = velocity.Magnitude
	if speed < 12 then
		return offset.Magnitude
	end

	-- The nearest point of their path inside the window, or where they are when it closes.
	local at = math.clamp(-offset:Dot(velocity) / (speed * speed), 0, horizon)
	return math.min((offset + velocity * at).Magnitude, (offset + velocity * horizon).Magnitude)
end

---Whether an enemy's swing is meant for us: nobody else stands closer in front of them.
---@param enemyRoot BasePart
---@param myRoot BasePart
---@param cosLimit number
---@return boolean
local function swingsAtUs(enemyRoot, myRoot, cosLimit)
	local look = enemyRoot.CFrame.LookVector * Vector3.new(1, 0, 1)
	if look.Magnitude < 0.1 then
		return true
	end

	look = look.Unit

	-- Lower is better: close and dead ahead wins.
	local function score(position)
		local offset = (position - enemyRoot.Position) * Vector3.new(1, 0, 1)
		local distance = offset.Magnitude
		if distance < 0.1 then
			return 0
		end

		local dot = look:Dot(offset.Unit)
		if distance > 4 and dot < cosLimit then
			return nil
		end

		return distance * (2 - dot)
	end

	local mine = score(myRoot.Position)
	if not mine then
		return false
	end

	for _, player in ipairs(playersService:GetPlayers()) do
		local character = player.Character
		if player ~= localPlayer and character and character ~= enemyRoot.Parent then
			local root = character:FindFirstChild("HumanoidRootPart")
			local humanoid = character:FindFirstChildOfClass("Humanoid")
			if root and humanoid and humanoid.Health > 0 then
				local other = score(root.Position)
				if other and other < mine * 0.85 then
					return false
				end
			end
		end
	end

	return true
end

---Delay, range and name of the side dash zone a distance falls in.
---@param distance number
---@return number?, number?, string?
local function pickZone(distance)
	if Settings.closeMode and distance <= Settings.closeRange then
		return Settings.closeDelay / 1000, Settings.closeRange, "close"
	end

	if Settings.farMode and distance <= Settings.farRange then
		return Settings.farDelay / 1000, Settings.farRange, "far"
	end

	return nil, nil, nil
end

-- Threats.

---Which kind of move an enemy animation is, or nil when it is none we react to.
---@param track AnimationTrack
---@param id string?
---@return string?
local function classify(track, id)
	if id and DASH_TYPES[id] then
		return DASH_TYPES[id]
	end

	-- A short one shot action animation is treated as an M1.
	if track.Looped or track.Length <= 0.1 or track.Length > BLOCK_MAX_LENGTH then
		return nil
	end

	return ACTION_PRIORITIES[track.Priority] and "M1" or nil
end

---Whether a side dash from this enemy is still going. It ends once they have been slow for a moment,
---so a dip in the replicated speed in the middle of a dash does not start a second one.
---@param record table
---@param now number
---@return boolean
local function sideActive(record, now)
	if not record.sideAt then
		return false
	end

	local age = now - record.sideAt
	if age > 1.2 then
		return false
	end

	return age < 0.35 or now - (record.fastAt or 0) < 0.2
end

---Note every swing, even one thrown mid dash: that is what makes a hook.
---@param record table
---@param track AnimationTrack
---@param now number
function Threats.noteSwing(record, track, now)
	if track.Looped or track.Length < 0.2 or track.Length > 6 or not ACTION_PRIORITIES[track.Priority] then
		return
	end

	-- A hit reaction is not a swing.
	if now - record.lastHurt < 0.3 or record.humanoid.PlatformStand or now - (record.downAt or 0) < 1.0 then
		return
	end

	record.swing = { at = now, length = track.Length }
end

---Start answering a side dash. It comes from the animation or from the speed burst, whichever is first.
---@param record table
---@param myRoot BasePart
---@param now number
---@param track AnimationTrack? Nil when the movement detector saw it first.
function Threats.startSide(record, myRoot, now, track)
	-- Nobody dashes while knocked down: an animation then is a roll or a getting up. A speed burst right
	-- after a hit is knockback, but a dash animation right after one is a real dash cancelling out.
	if now - (record.downAt or 0) < 1.0 or (not track and now - record.lastHurt < 0.8) then
		return
	end

	-- One dash is answered once, whichever signal arrives first and however often the speed flickers.
	if sideActive(record, now) then
		return
	end

	-- A dash is kept even when it starts outside the zones: it is answered the moment it sweeps in.
	local distance = measure(record.root, myRoot)
	if Settings.sidePredict then
		distance = math.min(distance, predictApproach(record.root, myRoot, record))
	end

	if not Settings.sideM1 or distance > math.max(Settings.farRange, Settings.closeRange) + 15 then
		return
	end

	local delay, range, name = pickZone(distance)
	record.sideAt = now
	local entry = {
		kind = "SIDE",
		record = record,
		track = track,
		startedAt = now,
		length = track and track.Length > 0 and track.Length or 0.5,
		t0 = track and track.TimePosition or 0,
		fired = false,
		delay = delay or math.huge,
		zoneRange = range or 0,
		zoneName = name or "none",
		-- They were facing us just before the dash, so it was thrown at us even if they turn mid dash.
		aimed = record.aimedAt ~= nil and now - record.aimedAt <= 0.6,
		source = track and "animation" or "movement",
	}

	-- Judge it right away, so a dash that qualifies is answered on this very frame.
	if not Threats.evaluate(entry, now, myRoot) then
		table.insert(Threats.active, entry)
	end
end

---Watch every near enemy's speed and aim each frame: remember who faced us, and catch a side dash
---from its speed burst without waiting for its animation to arrive.
---@param now number
function Threats.motion(now)
	local myRoot = getMe()
	if not myRoot or not Settings.sideM1 then
		return
	end

	local reach = math.max(Settings.farRange, Settings.closeRange) + 10
	for _, record in pairs(Enemies.map) do
		if record.alive and record.root.Parent then
			local root = record.root
			local distance, dot = measure(root, myRoot)
			if distance <= reach then
				if aimedAt(distance, dot, 0.5) then
					record.aimedAt = now
				end

				local velocity = root.AssemblyLinearVelocity * Vector3.new(1, 0, 1)
				local speed = velocity.Magnitude

				-- Their real movement from where they were seen, smoothed: it shows a dash a few frames
				-- before the replicated velocity does.
				local flatPosition = root.Position * Vector3.new(1, 0, 1)
				if record.lastPos and record.lastPosAt then
					local dt = now - record.lastPosAt
					if dt > 0.004 and dt < 0.2 then
						local raw = (flatPosition - record.lastPos) / dt
						if raw.Magnitude < 140 then
							record.vel = record.vel and record.vel:Lerp(raw, 0.65) or raw
						end
					end
				end

				record.lastPos, record.lastPosAt = flatPosition, now

				-- Knocked down or ragdolled: whatever they do next, a roll or a slide, is not a dash.
				local humanoid = record.humanoid
				local state = humanoid:GetState()
				if humanoid.PlatformStand or state == Enum.HumanoidStateType.Ragdoll or state == Enum.HumanoidStateType.FallingDown or state == Enum.HumanoidStateType.GettingUp then
					record.downAt = now
				end

				-- We swung at someone close: the roll after our shove or uppercut is knockback.
				if weReallySwung(now, 0.6) and distance <= 15 then
					record.nearSwingAt = now
				end

				local knocked = now - (record.downAt or 0) < 1.0 or now - record.lastHurt < 0.8
				local struck = now - (record.nearSwingAt or 0) < 1.5

				if speed < SIDE_SLOW_SPEED then
					record.slowAt = now
				else
					record.fastAt = now
				end

				-- The movement we measured shows a dash a few frames before the replicated speed does. It
				-- counts a little discounted, so position jitter cannot pass for a dash.
				local measuredVelocity = record.vel
				local useMeasured = measuredVelocity ~= nil and measuredVelocity.Magnitude * 0.9 > speed
				local burstSpeed = useMeasured and measuredVelocity.Magnitude * 0.9 or speed
				local burstVelocity = useMeasured and measuredVelocity or velocity

				if burstSpeed >= SIDE_BURST_SPEED and now - (record.slowAt or 0) < 0.25 and not knocked and not struck then
					local look = root.CFrame.LookVector * Vector3.new(1, 0, 1)
					local sideways = look.Magnitude > 0.1 and burstVelocity.Magnitude > 0.1 and math.abs(look.Unit:Dot(burstVelocity.Unit)) < SIDE_SIDEWAYS_DOT
					local grounded = humanoid.FloorMaterial ~= Enum.Material.Air

					-- A hit sends people flying too, that is not a dash.
					if sideways and grounded and now - record.lastHurt > 0.5 then
						Threats.startSide(record, myRoot, now, nil)
					end
				end
			end
		end
	end
end

---An animation of an enemy started: answer it when it is a swing or a side dash.
---@param record table
---@param track AnimationTrack
---@param polled boolean True when the poll found it instead of the event.
function Threats.onTrack(record, track, polled)
	local now = os.clock()
	local last = Threats.seen[track]
	if last and (polled or now - last < 0.05) then
		-- A polled track that just restarted is a new play whose event was missed.
		if not (polled and track.TimePosition < 0.12 and now - last > 0.3) then
			return
		end
	end
	Threats.seen[track] = now

	-- A polled track that is already far into its animation did not just start.
	if polled and track.TimePosition > 0.3 then
		return
	end

	local id = trackId(track)
	if not (id and DASH_TYPES[id]) then
		Threats.noteSwing(record, track, now)
	end

	local kind = classify(track, id)
	if kind ~= "M1" and kind ~= "SIDE" then
		return
	end

	-- Someone already dashing is not swinging: the animation is the dash.
	if kind == "M1" and flatSpeed(record.root) >= DASH_SPEED then
		local me = getMe()
		if not (me and closingSpeed(record.root, me) > 8) then
			return
		end
	end

	-- Their hurt animation right after our own M1 is a reaction, not a swing.
	if kind == "M1" and now - record.lastHurt < 0.4 and weSwung(now, 1.2) then
		return
	end

	local myRoot = getMe()
	if not myRoot then
		return
	end

	if kind == "SIDE" then
		Threats.startSide(record, myRoot, now, track)
		return
	end

	if not Settings.autoBlock then
		return
	end

	-- Two tracks of one swing start together; the first one is enough.
	for _, other in ipairs(Threats.active) do
		if other.record == record and other.kind == kind and now - other.startedAt < 0.08 then
			return
		end
	end

	local entry = {
		kind = kind,
		record = record,
		track = track,
		startedAt = now,
		length = track.Length > 0 and track.Length or 0.5,
		t0 = track.TimePosition,
	}

	-- Judge it right away, so a move that qualifies is answered on this very frame.
	if not Threats.evaluate(entry, now, myRoot) then
		table.insert(Threats.active, entry)
	end
end

---One reading of an enemy against us, shared by every answer so they all judge the same way.
---@param record table
---@param myRoot BasePart
---@param now number
---@param startedAt number
---@return table
local function readThreat(record, myRoot, now, startedAt)
	local root = record.root
	local distance, dot = measure(root, myRoot)
	local closing = closingSpeed(root, myRoot)

	return {
		distance = distance,
		dot = dot,
		closing = closing,
		elapsed = now - startedAt,
		-- Where the gap will be when our answer lands, not where it is now.
		landing = math.min(distance, distance - math.max(closing, 0) * (pingLead() + 0.05)),
		-- Where a side dash will be by the time our M1 lands.
		predicted = Settings.sidePredict and predictApproach(root, myRoot, record) or distance,
		-- They turn and slide through a move, so facing us a moment ago still counts.
		recentAim = now - (record.aimedAt or 0) < 0.25,
		name = record.character.Name,
	}
end

---A swing: block it when it is meant for us and near enough.
---@param entry table
---@param r table
---@param now number
---@param myRoot BasePart
---@return boolean True when the move is dealt with.
function Handlers.M1(entry, r, now, myRoot)
	local record = entry.record

	-- Switching auto block off lets go right away, and the finished entry cuts its own hold.
	if not Settings.autoBlock then
		return true
	end

	if entry.holding then
		return now >= entry.blockEnd
	end

	-- A swing waits no longer than its own length: after that it has been and gone.
	if r.elapsed > math.min(entry.length, 0.6) then
		return true
	end

	-- Their hurt animation right after our own M1 is a reaction, not a swing.
	if now - record.lastHurt < 0.4 and weSwung(now, 1.2) then
		return true
	end

	-- A dash shows its speed right after it starts, a swing does not, so a swing waits a moment.
	if flatSpeed(record.root) >= DASH_SPEED and r.closing <= 8 then
		return true
	end

	if weSwung(now, 0.3) and now - record.lastHurt < 0.5 then
		return true
	end

	-- A swing right after one we blocked is a string: they are already on us, so it is blocked
	-- without the aim and target checks, which a string sliding past us would fail.
	local chained = record.lastBlockedAt ~= nil and now - record.lastBlockedAt < 0.9
	local cosLimit = math.cos(math.rad(Settings.blockAim))
	local facing = chained or aimedAt(r.distance, r.dot, cosLimit) or r.recentAim
	local backingOff = r.distance > 8 and r.closing < -8
	local atUs = r.landing <= Settings.blockRange + (chained and 3 or 0)
		and facing
		and (r.distance > 4 or r.dot > 0 or r.recentAim or chained)
		and not backingOff
		and (chained or swingsAtUs(record.root, myRoot, cosLimit))
	if not atUs then
		return false
	end

	-- Hold for the rest of the swing, plus the pad and the ping.
	local remaining = math.clamp(entry.length - (r.elapsed + entry.t0), 0.3, 1.2)
	local hold = remaining + Settings.blockPad / 1000 + pingLead()

	-- Inside a string the hold has to bridge to the next swing.
	if chained then
		hold = math.max(hold, remaining + math.max(Settings.blockPad, 300) / 1000 + pingLead())
	end

	entry.blockEnd = Block.request(hold)
	record.lastBlockedAt = now
	log(string.format("%s M1%s: block held %.2fs, d=%.1f", r.name, chained and " string" or "", hold, r.distance))

	-- Stay pending until the hold ends so turning auto block off can cut it.
	entry.holding = true
	return false
end

---A side dash: M1 it when it is inside a zone, instantly when it is coming at us.
---@param entry table
---@param r table
---@param now number
---@return boolean True when the move is dealt with.
function Handlers.SIDE(entry, r, now)
	if not Settings.sideM1 or r.elapsed > math.max(entry.length, 0.7) then
		if Settings.sideM1 and not entry.fired and entry.why then
			log(string.format("%s side dash: no M1, %s", r.name, entry.why))
		end

		return true
	end

	-- The predictor decides the zone: a dash about to sweep inside the close range gets the close delay now.
	local reach = math.min(r.landing, r.predicted)
	local zoneDelay, zoneRange, zoneName = pickZone(math.min(r.distance, r.predicted))
	if zoneDelay and zoneDelay < entry.delay then
		entry.delay, entry.zoneRange, entry.zoneName = zoneDelay, zoneRange, zoneName
	end

	-- A hook is a swing thrown with the dash: the M1 goes out the moment it shows, with no delay.
	local swing = entry.record.swing
	local hooked = swing ~= nil and swing.at >= entry.startedAt - 0.15 and swing.at - entry.startedAt <= 0.6

	-- A dash turned at us, or thrown with a swing, is answered the moment it shows. The zone delay only
	-- holds back a dash that is not coming at us yet.
	-- The predictor counts too: a dash that sweeps in toward us is coming at us, whichever way they face.
	local coming = entry.aimed or r.recentAim or r.dot >= 0.3 or r.closing > 3 or (r.predicted < r.distance - 2 and r.predicted <= entry.zoneRange and flatSpeed(entry.record.root) >= DASH_SPEED)
	local wait = (hooked or coming) and 0 or entry.delay

	-- A dash coming at us gets a little extra reach, so it is caught on the way in and not after.
	local limit = entry.zoneRange + (coming and 3 or 0)

	-- Face them every frame while the answer is pending, so the turn has reached the server by the M1.
	if Settings.faceCatch and reach <= limit + 4 then
		Input.face(entry.record.root)
	end

	-- The zone is the whole test: inside it, once the delay has passed, the M1 goes out.
	if reach > limit or r.elapsed < wait then
		entry.why = reach > limit and string.format("out of range (d=%.0f, predicted %.0f, limit %.0f)", r.distance, r.predicted, limit) or "waiting on the delay"
		return false
	end

	-- We already swung, by hand or from an earlier answer: another M1 now would only be a stray one.
	if weReallySwung(now, hooked and 0.2 or 0.3) then
		log(string.format("%s side dash: no M1, we just swung", r.name))
		return true
	end

	if Input.m1Break("side dash") then
		entry.fired = true
		log(string.format("%s side dash (%s mode, seen by %s): M1 sent after %.0f ms%s, d=%.1f, predicted %.1f", r.name, entry.zoneName, entry.source, r.elapsed * 1000, hooked and " (hook)" or (coming and " (instant)" or ""), r.distance, r.predicted))
		return true
	end

	-- Never retry later: a late second M1 is the stray one.
	log(string.format("%s side dash: no M1, an M1 went out a moment before", r.name))
	return true
end

---Judge one pending move and answer it once it qualifies.
---@param entry table
---@param now number
---@param myRoot BasePart
---@return boolean True when the entry is finished.
function Threats.evaluate(entry, now, myRoot)
	local handler = Handlers[entry.kind]
	if not handler then
		return true
	end

	return handler(entry, readThreat(entry.record, myRoot, now, entry.startedAt), now, myRoot)
end

---Judge every pending move.
function Threats.step()
	local now = os.clock()
	local myRoot = getMe()
	for index = #Threats.active, 1, -1 do
		local entry = Threats.active[index]
		local finished = true
		if myRoot and entry.record.alive and entry.record.root.Parent then
			finished = Threats.evaluate(entry, now, myRoot)
		end

		if finished then
			if entry.blockEnd then
				Block.cut(entry.blockEnd)
			end

			table.remove(Threats.active, index)
		end
	end
end

---Safety net for missed animation events: look at what near enemies are playing.
function Threats.poll()
	local myRoot = getMe()
	if not myRoot then
		return
	end

	for _, record in pairs(Enemies.map) do
		if record.alive and (record.root.Position - myRoot.Position).Magnitude <= 60 then
			for _, track in ipairs(record.animator:GetPlayingAnimationTracks()) do
				Threats.onTrack(record, track, true)
			end
		end
	end
end

-- Enemies.

---Stop watching a character and forget its moves.
---@param character Model
function Enemies.remove(character)
	local record = Enemies.map[character]
	if not record then
		return
	end

	record.alive = false

	for _, connection in ipairs(record.connections) do
		connection:Disconnect()
	end

	Enemies.map[character] = nil
end

---Start watching a character's animations and health.
---@param character Model
function Enemies.watch(character)
	if Enemies.map[character] or character == localPlayer.Character then
		return
	end

	task.spawn(function()
		local humanoid = character:FindFirstChildOfClass("Humanoid") or character:WaitForChild("Humanoid", 5)
		local root = character:FindFirstChild("HumanoidRootPart") or character:WaitForChild("HumanoidRootPart", 5)
		local animator = humanoid and (humanoid:FindFirstChildOfClass("Animator") or humanoid:WaitForChild("Animator", 5))
		if not (humanoid and root and animator and character.Parent) or Enemies.map[character] then
			return
		end

		local record = {
			character = character,
			humanoid = humanoid,
			root = root,
			animator = animator,
			health = humanoid.Health,
			lastHurt = 0,
			alive = true,
			connections = {},
		}
		Enemies.map[character] = record

		table.insert(record.connections, animator.AnimationPlayed:Connect(function(track)
			Threats.onTrack(record, track, false)
		end))
		table.insert(record.connections, humanoid.HealthChanged:Connect(function(health)
			if health < record.health then
				record.lastHurt = os.clock()
			end

			record.health = health
		end))
		table.insert(record.connections, character.AncestryChanged:Connect(function()
			if not character:IsDescendantOf(workspace) then
				Enemies.remove(character)
			end
		end))
	end)
end

---Watch players' characters and the Live folder.
function Enemies.start()
	local function watchPlayer(player)
		if player == localPlayer then
			return
		end

		connect(player.CharacterAdded, Enemies.watch)
		if player.Character then
			Enemies.watch(player.Character)
		end
	end

	for _, player in ipairs(playersService:GetPlayers()) do
		watchPlayer(player)
	end

	connect(playersService.PlayerAdded, watchPlayer)

	local function watchLive(folder)
		for _, child in ipairs(folder:GetChildren()) do
			if child:IsA("Model") then
				Enemies.watch(child)
			end
		end

		connect(folder.ChildAdded, function(child)
			if child:IsA("Model") then
				Enemies.watch(child)
			end
		end)
	end

	local live = workspace:FindFirstChild("Live")
	if live then
		watchLive(live)
	else
		connect(workspace.ChildAdded, function(child)
			if child.Name == "Live" then
				watchLive(child)
			end
		end)
	end
end

---Follow our own animator, again after every respawn, to know when we swing.
function Enemies.bindSelf()
	local function bindCharacter(character)
		Block.reset()
		task.spawn(function()
			local humanoid = character:WaitForChild("Humanoid", 10)
			local animator = humanoid and (humanoid:FindFirstChildOfClass("Animator") or humanoid:WaitForChild("Animator", 10))
			if not animator then
				return
			end

			connect(animator.AnimationPlayed, function(track)
				if track.Looped then
					return
				end

				-- The block animation that starts when we hold F is not a swing.
				local guarding = Block.down or os.clock() - (Block.pressedAt or 0) < 0.45 or userInputService:IsKeyDown(BLOCK_KEY)
				if ACTION_PRIORITIES[track.Priority] and track.Length > 0.15 and not guarding then
					Threats.ownAt = os.clock()

					local ownId = trackId(track)
					if not (ownId and DASH_TYPES[ownId]) then
						Threats.ownSwingAt = os.clock()
					end
				end
			end)
		end)
	end

	connect(localPlayer.CharacterAdded, bindCharacter)
	if localPlayer.Character then
		bindCharacter(localPlayer.Character)
	end

	-- Our own clicks count as a swing even before the animation shows.
	connect(userInputService.InputBegan, function(input, processed)
		if not processed and (input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch) then
			Threats.ownAt = os.clock()
		end
	end)
end

-- Gui.

---Create an instance with properties and a parent.
---@param className string
---@param properties table
---@param parent Instance?
---@return Instance
local function create(className, properties, parent)
	local instance = Instance.new(className)
	for key, value in pairs(properties) do
		instance[key] = value
	end

	instance.Parent = parent
	return instance
end

---Round the corners of a frame.
---@param instance Instance
---@param radius number?
local function corner(instance, radius)
	create("UICorner", { CornerRadius = UDim.new(0, radius or 8) }, instance)
end

---Whether an input is a mouse press or a touch.
---@param input InputObject
---@return boolean
local function isPointer(input)
	return input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch
end

---The next layout order, so rows keep the order they were built in.
---@return number
function Gui.nextOrder()
	Gui.order = Gui.order + 1
	return Gui.order
end

---A heading between groups of rows.
---@param parent Instance
---@param text string
function Gui.section(parent, text)
	create("TextLabel", {
		LayoutOrder = Gui.nextOrder(),
		Size = UDim2.new(1, 0, 0, 24),
		BackgroundTransparency = 1,
		Text = text,
		TextColor3 = COLORS.accent,
		TextXAlignment = Enum.TextXAlignment.Left,
		Font = Enum.Font.GothamBold,
		TextSize = 13,
	}, parent)
end

---A switch bound to one setting.
---@param parent Instance
---@param text string
---@param key string
function Gui.toggle(parent, text, key)
	local button = create("TextButton", {
		LayoutOrder = Gui.nextOrder(),
		Size = UDim2.new(1, 0, 0, 34),
		BackgroundColor3 = COLORS.field,
		AutoButtonColor = false,
		Text = "",
	}, parent)
	corner(button)

	create("TextLabel", {
		Size = UDim2.new(1, -60, 1, 0),
		Position = UDim2.fromOffset(10, 0),
		BackgroundTransparency = 1,
		Text = text,
		TextColor3 = COLORS.text,
		TextXAlignment = Enum.TextXAlignment.Left,
		Font = Enum.Font.GothamMedium,
		TextSize = 13,
	}, button)

	local box = create("Frame", {
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -10, 0.5, 0),
		Size = UDim2.fromOffset(34, 18),
	}, button)
	corner(box, 9)

	local knob = create("Frame", { Size = UDim2.fromOffset(14, 14), BackgroundColor3 = COLORS.text }, box)
	corner(knob, 7)

	local function render()
		local on = Settings[key]
		box.BackgroundColor3 = on and COLORS.accent or COLORS.border
		knob.Position = on and UDim2.fromOffset(18, 2) or UDim2.fromOffset(2, 2)
	end

	render()
	connect(button.Activated, function()
		Settings[key] = not Settings[key]
		render()
		Config.queueSave()
	end)
end

---A slider bound to one setting.
---@param parent Instance
---@param scroll ScrollingFrame Paused while a slider is dragged, so a touch does not scroll the list.
---@param text string
---@param key string
---@param minimum number
---@param maximum number
---@param step number
---@param suffix string
function Gui.slider(parent, scroll, text, key, minimum, maximum, step, suffix)
	local row = create("Frame", {
		LayoutOrder = Gui.nextOrder(),
		Size = UDim2.new(1, 0, 0, 48),
		BackgroundColor3 = COLORS.field,
	}, parent)
	corner(row)

	local caption = create("TextLabel", {
		Size = UDim2.new(1, -20, 0, 22),
		Position = UDim2.fromOffset(10, 3),
		BackgroundTransparency = 1,
		TextColor3 = COLORS.text,
		TextXAlignment = Enum.TextXAlignment.Left,
		Font = Enum.Font.GothamMedium,
		TextSize = 13,
	}, row)

	local track = create("Frame", {
		Position = UDim2.new(0, 10, 0, 30),
		Size = UDim2.new(1, -20, 0, 10),
		BackgroundColor3 = COLORS.border,
	}, row)
	corner(track, 5)

	local fill = create("Frame", { Size = UDim2.fromScale(0, 1), BackgroundColor3 = COLORS.accent }, track)
	corner(fill, 5)

	local function render()
		local alpha = (Settings[key] - minimum) / (maximum - minimum)
		fill.Size = UDim2.fromScale(math.clamp(alpha, 0, 1), 1)
		caption.Text = string.format("%s: %s%s", text, tostring(Settings[key]), suffix)
	end

	local function setFromX(x)
		local alpha = math.clamp((x - track.AbsolutePosition.X) / math.max(track.AbsoluteSize.X, 1), 0, 1)
		local value = minimum + alpha * (maximum - minimum)
		Settings[key] = math.floor(value / step + 0.5) * step
		render()
		Config.queueSave()
	end

	local dragging = false
	connect(row.InputBegan, function(input)
		if isPointer(input) then
			dragging = true
			scroll.ScrollingEnabled = false
			setFromX(input.Position.X)
		end
	end)
	connect(userInputService.InputChanged, function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			setFromX(input.Position.X)
		end
	end)
	connect(userInputService.InputEnded, function(input)
		if dragging and isPointer(input) then
			dragging = false
			scroll.ScrollingEnabled = true
		end
	end)

	render()
end

---Build the window, the list of rows and the button that opens it.
function Gui.build()
	local screen = create("ScreenGui", {
		Name = "Angelicide",
		ResetOnSpawn = false,
		DisplayOrder = 999,
		IgnoreGuiInset = true,
	})
	screen.Parent = (gethui and gethui()) or coreGui
	Gui.screen = screen

	local window = create("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(300, 380),
		BackgroundColor3 = COLORS.window,
		Visible = true,
	}, screen)
	corner(window, 10)
	create("UIStroke", { Color = COLORS.border, Thickness = 1 }, window)

	local header = create("Frame", { Size = UDim2.new(1, 0, 0, 38), BackgroundTransparency = 1 }, window)
	create("TextLabel", {
		Size = UDim2.new(1, -50, 1, 0),
		Position = UDim2.fromOffset(12, 0),
		BackgroundTransparency = 1,
		Text = "Angelicide",
		TextColor3 = COLORS.text,
		TextXAlignment = Enum.TextXAlignment.Left,
		Font = Enum.Font.GothamBold,
		TextSize = 16,
	}, header)

	local closeButton = create("TextButton", {
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -8, 0.5, 0),
		Size = UDim2.fromOffset(28, 28),
		BackgroundColor3 = COLORS.field,
		Text = "X",
		TextColor3 = COLORS.dim,
		Font = Enum.Font.GothamBold,
		TextSize = 13,
		AutoButtonColor = false,
	}, header)
	corner(closeButton, 6)
	connect(closeButton.Activated, function()
		window.Visible = false
	end)

	-- Drag the window by its header.
	local dragStart, startPosition
	connect(header.InputBegan, function(input)
		if isPointer(input) then
			dragStart, startPosition = input.Position, window.Position
		end
	end)
	connect(userInputService.InputChanged, function(input)
		if dragStart and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			local delta = input.Position - dragStart
			window.Position = UDim2.new(startPosition.X.Scale, startPosition.X.Offset + delta.X, startPosition.Y.Scale, startPosition.Y.Offset + delta.Y)
		end
	end)
	connect(userInputService.InputEnded, function(input)
		if isPointer(input) then
			dragStart = nil
		end
	end)

	local scroll = create("ScrollingFrame", {
		Position = UDim2.fromOffset(8, 42),
		Size = UDim2.new(1, -16, 1, -50),
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		ScrollBarThickness = 3,
		CanvasSize = UDim2.new(),
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
	}, window)
	create("UIListLayout", { Padding = UDim.new(0, 6), SortOrder = Enum.SortOrder.LayoutOrder }, scroll)

	Gui.section(scroll, "AUTO BLOCK")
	Gui.toggle(scroll, "Block near M1s", "autoBlock")
	Gui.slider(scroll, scroll, "Block range", "blockRange", 0, 40, 1, " studs")
	Gui.slider(scroll, scroll, "Aim angle", "blockAim", 20, 90, 5, " deg")
	Gui.slider(scroll, scroll, "Hold pad", "blockPad", 0, 500, 10, " ms")

	Gui.section(scroll, "SIDE DASH M1")
	Gui.toggle(scroll, "Enabled", "sideM1")
	Gui.toggle(scroll, "Predictor", "sidePredict")
	Gui.toggle(scroll, "Face them on catch", "faceCatch")
	Gui.toggle(scroll, "Close mode", "closeMode")
	Gui.slider(scroll, scroll, "Close range", "closeRange", 0, 40, 1, " studs")
	Gui.slider(scroll, scroll, "Close delay", "closeDelay", 0, 1000, 10, " ms")
	Gui.toggle(scroll, "Far mode", "farMode")
	Gui.slider(scroll, scroll, "Far range", "farRange", 0, 60, 1, " studs")
	Gui.slider(scroll, scroll, "Far delay", "farDelay", 0, 1000, 10, " ms")

	Gui.section(scroll, "MISC")
	Gui.toggle(scroll, "Log to console", "logging")

	-- A small button, so the menu opens on a phone too. RightShift does the same on a keyboard.
	local opener = create("TextButton", {
		Position = UDim2.fromOffset(12, 140),
		Size = UDim2.fromOffset(40, 40),
		BackgroundColor3 = COLORS.window,
		Text = "A",
		TextColor3 = COLORS.accent,
		Font = Enum.Font.GothamBold,
		TextSize = 18,
		AutoButtonColor = false,
	}, screen)
	corner(opener, 20)
	create("UIStroke", { Color = COLORS.accent, Thickness = 1 }, opener)
	connect(opener.Activated, function()
		window.Visible = not window.Visible
	end)

	connect(userInputService.InputBegan, function(input, processed)
		if not processed and input.KeyCode == MENU_KEY then
			window.Visible = not window.Visible
		end
	end)
end

-- Main loop.

---Everything that runs every frame, in order.
local function onHeartbeat()
	local now = os.clock()

	if now - pingAt > 0.5 then
		pingAt = now
		local ok, value = pcall(function()
			return statsService.Network.ServerStatsItem["Data Ping"]:GetValue()
		end)
		if ok and value then
			pingAverage = pingAverage * 0.7 + value * 0.3
		end
	end

	if now - Threats.pollAt >= 0.05 then
		Threats.pollAt = now
		Threats.poll()
	end

	Threats.motion(now)
	Threats.step()
	Block.update()
end

---Unload everything and release block.
function Angelicide.detach()
	for _, connection in ipairs(connections) do
		connection:Disconnect()
	end
	table.clear(connections)

	for character in pairs(Enemies.map) do
		Enemies.remove(character)
	end

	Block.reset()
	Config.save()
	if Gui.screen then
		Gui.screen:Destroy()
	end

	if shared.Angelicide == Angelicide then
		shared.Angelicide = nil
	end
end

---Start everything.
local function initializeScript()
	Config.load()
	Gui.build()
	Enemies.start()
	Enemies.bindSelf()
	connect(runService.Heartbeat, onHeartbeat)
	connect(localPlayer.CharacterRemoving, function()
		Block.reset()
		table.clear(Threats.active)
	end)
	shared.Angelicide = Angelicide
	log("loaded")
end

---@param error string
local function onInitializeError(error)
	warn("[angelicide] failed to initialize")
	warn(error)
	warn(debug.traceback())
	Angelicide.detach()
end

xpcall(initializeScript, onInitializeError)
