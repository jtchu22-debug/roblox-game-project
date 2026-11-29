--!strict
--[[
	Controller: UIController
	Purpose: Receives OwnerStateDTO snapshots from SyncOwnerState and manages the Safe-Area responsive HUD,
	         non-blocking contextual guidance, toasts, Keep-vs-Sell Bag drawer (preserving Gamepad focus &
	         scroll across Coin ticks), and Accessibility Settings.
	Connections: Requires SoundController and PlotVisualController; communicates with RequestPlotAction and RequestBuyUpgrade.
	How to Test in Studio: Press Play (F5), check HUD layout across 320px+ viewports, press Bag (B / Y), verify
	                       focus & scroll survive passive Coin updates, and test Keep-vs-Sell & Settings toggles.
]]

local CollectionService = game:GetService("CollectionService")
local GuiService = game:GetService("GuiService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Stats = game:GetService("Stats")

local ControllersFolder = script.Parent
local SoundController = require(ControllersFolder:WaitForChild("SoundController"))
local PlotVisualController = require(ControllersFolder:WaitForChild("PlotVisualController"))

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Constants = require(Shared:WaitForChild("Constants"))
local Types = require(Shared:WaitForChild("Types"))
local ConfigFolder = Shared:WaitForChild("Config")
local ArtAssetConfig = require(ConfigFolder:WaitForChild("ArtAssetConfig"))
local CritterConfig = require(ConfigFolder:WaitForChild("CritterConfig"))
local MeteorConfig = require(ConfigFolder:WaitForChild("MeteorConfig"))
local UpgradeConfig = require(ConfigFolder:WaitForChild("UpgradeConfig"))
local EconomyMath = require(Shared:WaitForChild("Util"):WaitForChild("EconomyMath"))
local FormatUtil = require(Shared:WaitForChild("Util"):WaitForChild("FormatUtil"))

export type InputMode = "Touch" | "Keyboard" | "Gamepad"
export type ToastKind = "Info" | "Success" | "Warn"

export type TopHudLayout = {
	Stacked: boolean,
	ResourceX: number,
	ResourceY: number,
	ResourceWidth: number,
	ResourceHeight: number,
	ActionsX: number,
	ActionsY: number,
	ActionsWidth: number,
	ActionsHeight: number,
	ToastY: number,
	SettingsX: number,
	SettingsY: number,
	SettingsWidth: number,
}

export type DrawerLayout = {
	X: number,
	Y: number,
	Width: number,
	Height: number,
}

export type HudRect = {
	X: number,
	Y: number,
	Width: number,
	Height: number,
}

export type GameplayHudLayout = {
	IsTouchLayout: boolean,
	IsCompactPortrait: boolean,
	IsCompactTopStrip: boolean,
	TravelBar: HudRect,
	Ledger: HudRect,
	UtilityBar: HudRect,
	Beacon: HudRect,
	ToastY: number,
	PerfOverlayY: number,
	SettingsX: number,
	SettingsY: number,
	SettingsWidth: number,
}

export type BeaconActionKind = "Hatch" | "CrackMeteor" | "Incubate" | "PlaceInPen"

export type MeteorBeaconCandidate = {
	Model: Model?,
	UID: string,
	Trait: Types.MeteorTraitId,
	Position: Vector3,
	IsStarter: boolean,
	OwnerUserId: number,
	LuredByUserId: number,
	PromptEnabled: boolean,
}

export type BeaconContext = {
	NowClock: number,
	ReadyIncubatorSlot: string?,
	ReadyIncubatorInRange: boolean,
	NearbyMeteorModel: Model?,
	NearbyMeteorUID: string?,
	NearbyMeteorTrait: Types.MeteorTraitId?,
	NearbyMeteorLockedUpgradeId: Types.UpgradeId?,
	FreeIncubatorSlot: string?,
	FreeIncubatorInRange: boolean,
	FreePenSlot: string?,
	FreePenInRange: boolean,
}

export type BeaconState = {
	Visible: boolean,
	Text: string,
	TextColor: Color3,
	ActionKind: BeaconActionKind?,
	ActionLabel: string?,
	ActionTargetId: string?,
	ActionItemUID: string?,
	ActionColor: Color3?,
	ArtEntry: ArtAssetConfig.ArtEntry?,
	PulseAmber: boolean,
}

export type BagRowLayout = {
	Stacked: boolean,
	RowHeight: number,
	MedallionY: number,
	TextOffsetX: number,
	TextWidthMargin: number,
	ActionY: number,
	ButtonHeight: number,
	SingleBtnPos: UDim2,
	SingleBtnSize: UDim2,
	LeftBtnPos: UDim2,
	LeftBtnSize: UDim2,
	RightBtnPos: UDim2,
	RightBtnSize: UDim2,
}

type TimerBinding = {
	Label: TextLabel,
	MaturesAt: number,
	DisplayName: string,
	WasMature: boolean,
}

local WIDE_TOP_HUD_MIN_WIDTH = 560
local DESKTOP_SINGLE_ROW_MIN_WIDTH = 720
local NARROW_BAG_DRAWER_MAX_WIDTH = 460
local ACTION_TRAY_WIDTH = 288
local SETTINGS_DRAWER_HEIGHT = 272

local PALETTE = {
	PanelDark = Color3.fromRGB(24, 22, 38),
	EnamelNavy = Color3.fromRGB(23, 29, 53),
	EnamelInner = Color3.fromRGB(34, 42, 74),
	BrassTrim = Color3.fromRGB(210, 164, 82),
	TealGlow = Color3.fromRGB(85, 195, 185),
	CardDark = Color3.fromRGB(36, 33, 56),
	BorderSoft = Color3.fromRGB(78, 72, 114),
	TextCream = Color3.fromRGB(245, 240, 232),
	TextMuted = Color3.fromRGB(185, 180, 205),
	OrbitalCyan = Color3.fromRGB(65, 210, 255),
	StarlightGold = Color3.fromRGB(255, 205, 45),
	MeadowMint = Color3.fromRGB(95, 215, 145),
	AstralViolet = Color3.fromRGB(205, 115, 255),
	EmberCoral = Color3.fromRGB(255, 120, 80),
	DangerRed = Color3.fromRGB(220, 72, 72),
}

local UIController = {
	Name = "UIController",
}

local latestOwnerState: Types.OwnerStateDTO? = nil
local stateChangedCallbacks: { (dto: Types.OwnerStateDTO) -> () } = {}
local syncConn: RBXScriptConnection? = nil
local sizeChangedConn: RBXScriptConnection? = nil
local layoutChangedConn: RBXScriptConnection? = nil
local guideLayoutChangedConn: RBXScriptConnection? = nil
local plotActionRemote: RemoteEvent? = nil
local buyUpgradeRemote: RemoteFunction? = nil
local navigateRemote: RemoteFunction? = nil
local navigateDispatcher: ((target: Types.NavigationTarget, customInvoker: ((Types.NavigationTarget) -> any)?) -> boolean)? = nil

local hudGui: ScreenGui? = nil
local resourceBarFrame: Frame? = nil
local travelBarFrame: Frame? = nil
local utilityBarFrame: Frame? = nil
local actionRowFrame: Frame? = nil
local coinsLabel: TextLabel? = nil
local rateLabel: TextLabel? = nil
local bagLabel: TextLabel? = nil
local hubButton: TextButton? = nil
local ranchButton: TextButton? = nil
local bagButton: TextButton? = nil
local bagButtonLabel: TextLabel? = nil
local guideButton: TextButton? = nil
local settingsButton: TextButton? = nil
local toastLabel: TextLabel? = nil
local hintBarFrame: Frame? = nil
local hintLabel: TextLabel? = nil
local beaconIconHolder: Frame? = nil
local beaconActionButton: TextButton? = nil
local beaconStroke: UIStroke? = nil
local currentBeaconState: BeaconState? = nil
local beaconPulsePhase = false
local meteorActionHandler: ((meteorModel: Model, expectedUID: string?) -> boolean)? = nil
local beaconCrackDispatcher: ((expectedUID: string?, handler: ((Model, string?) -> boolean)?) -> boolean)? = nil

local bagDrawer: Frame? = nil
local bagCapacityLabel: TextLabel? = nil
local bagScrollFrame: ScrollingFrame? = nil
local bagScrollLayout: UIListLayout? = nil
local bagCloseButton: TextButton? = nil
local firstBagSelectable: GuiObject? = nil
local bagButtonsByKey: { [string]: GuiObject } = {}
local upgradeBuyButtons: { [Types.UpgradeId]: TextButton } = {}
local feedButtonsBySlot: { [string]: TextButton } = {}
local frostLureButton: TextButton? = nil
local lastFocusedBagKey: string? = nil
local lastBagStructureSignature: string? = nil
local bagRebuildCount = 0
local bagRestoreToken = 0
local bagRestoreInFlight = false
local lastBagDrawerNarrow: boolean? = nil

local guideDrawer: Frame? = nil
local guideProgressLabel: TextLabel? = nil
local guideProgressFill: Frame? = nil
local guideScrollFrame: ScrollingFrame? = nil
local guideScrollLayout: UIListLayout? = nil
local guideCloseButton: TextButton? = nil
local firstGuideSelectable: GuiObject? = nil
local guideButtonsByKey: { [string]: GuiObject } = {}
local lastFocusedGuideKey: string? = nil
local lastGuideStructureSignature: string? = nil
local guideRebuildCount = 0
local guideRestoreToken = 0
local guideRestoreInFlight = false
local lastGuideDrawerNarrow: boolean? = nil

local settingsDrawer: Frame? = nil
local muteToggleButton: TextButton? = nil
local motionToggleButton: TextButton? = nil
local perfToggleButton: TextButton? = nil
local controlsHintLabel: TextLabel? = nil

local perfOverlayFrame: Frame? = nil
local perfLine1Label: TextLabel? = nil
local perfLine2Label: TextLabel? = nil
local perfRenderConn: RBXScriptConnection? = nil
local perfOverlayEnabled = false
local perfStartClock = 0
local perfWindowFrames = 0
local perfWindowDt = 0
local perfTotalFrames = 0
local perfTotalDt = 0
local perfMinFps = math.huge
local perfLastLogMinute = -1
local perfBaselineMemMb = 0

local bagOpen = false
local guideOpen = false
local settingsOpen = false
local currentInputMode: InputMode = "Keyboard"
local toastToken = 0
local pendingSellConfirmUID: string? = nil
local pendingSellConfirmExpiresAt = 0
local pendingUpgradeBuy = false
local pendingNavigate = false
local lastNavRequestClock = -Constants.NAVIGATE_CLIENT_COOLDOWN_SECONDS
local activeTimerBindings: { TimerBinding } = {}
local timerLoopStarted = false

local function addCorner(inst: GuiObject, radiusPx: number): ()
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, radiusPx)
	corner.Parent = inst
end

local function addStroke(inst: GuiObject, color: Color3, thickness: number): ()
	local stroke = Instance.new("UIStroke")
	stroke.Color = color
	stroke.Thickness = thickness
	stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	stroke.Parent = inst
end

local function makeTextButton(
	parent: Instance,
	name: string,
	text: string,
	bgColor: Color3,
	textColor: Color3,
	size: UDim2,
	textSize: number?
): TextButton
	local btn = Instance.new("TextButton")
	btn.Name = name
	btn.Size = size
	btn.BackgroundColor3 = bgColor
	btn.TextColor3 = textColor
	btn.Text = text
	btn.Font = Enum.Font.GothamBold
	btn.TextSize = textSize or 15
	btn.AutoButtonColor = true
	btn.Selectable = true
	btn.BorderSizePixel = 0
	addCorner(btn, 10)
	btn.Parent = parent
	return btn
end

local function trapGamepadFocus(frame: Frame): ()
	frame.SelectionGroup = true
	frame.SelectionBehaviorUp = Enum.SelectionBehavior.Stop
	frame.SelectionBehaviorDown = Enum.SelectionBehavior.Stop
	frame.SelectionBehaviorLeft = Enum.SelectionBehavior.Stop
	frame.SelectionBehaviorRight = Enum.SelectionBehavior.Stop
end

local function attachArtMedallion(
	parent: Instance,
	artEntry: ArtAssetConfig.ArtEntry?,
	options: {
		SizePx: number?,
		Position: UDim2?,
		Undiscovered: boolean?,
		Radiant: boolean?,
	}?
): Frame
	local sizePx = if options ~= nil and options.SizePx ~= nil then options.SizePx else 42
	local undiscovered = options ~= nil and options.Undiscovered == true
	local radiant = options ~= nil and options.Radiant == true

	local frame = Instance.new("Frame")
	frame.Name = "ArtMedallion"
	frame.Size = UDim2.fromOffset(sizePx, sizePx)
	frame.Position = if options ~= nil and options.Position ~= nil then options.Position else UDim2.new(0, 8, 0.5, -math.floor(sizePx * 0.5))
	frame.BackgroundColor3 = if undiscovered then Color3.fromRGB(32, 30, 46) elseif artEntry ~= nil then artEntry.PrimaryColor else PALETTE.CardDark
	frame.BorderSizePixel = 0
	addCorner(frame, 8)
	addStroke(
		frame,
		if radiant then PALETTE.StarlightGold elseif undiscovered then PALETTE.BorderSoft elseif artEntry ~= nil then artEntry.AccentColor else PALETTE.BorderSoft,
		if radiant then 2 else 1.2
	)
	frame:SetAttribute("ArtKey", if artEntry ~= nil then artEntry.Id else "Unknown")
	frame:SetAttribute("ArtUndiscovered", undiscovered)
	frame.Parent = parent

	if not undiscovered and artEntry ~= nil and artEntry.SecondaryColor ~= nil then
		local lower = Instance.new("Frame")
		lower.Name = "SecondaryBand"
		lower.Size = UDim2.new(1, 0, 0.38, 0)
		lower.Position = UDim2.fromScale(0, 0.62)
		lower.BackgroundColor3 = artEntry.SecondaryColor
		lower.BorderSizePixel = 0
		addCorner(lower, 6)
		lower.Parent = frame
	end

	if not undiscovered and artEntry ~= nil and artEntry.ImageId ~= "" then
		local img = Instance.new("ImageLabel")
		img.Name = "ArtworkImage"
		img.Size = UDim2.fromScale(0.86, 0.86)
		img.Position = UDim2.fromScale(0.07, 0.07)
		img.BackgroundTransparency = 1
		img.ScaleType = Enum.ScaleType.Fit
		img.Image = artEntry.ImageId
		img.Parent = frame
	else
		local glyph = Instance.new("TextLabel")
		glyph.Name = "ArtworkGlyph"
		glyph.Size = UDim2.fromScale(1, 1)
		glyph.BackgroundTransparency = 1
		glyph.Font = Enum.Font.GothamBold
		glyph.TextSize = math.max(16, math.floor(sizePx * 0.45))
		glyph.Text = if undiscovered then "?" elseif artEntry ~= nil then artEntry.Glyph else "✦"
		glyph.TextColor3 = if undiscovered then PALETTE.TextMuted else PALETTE.PanelDark
		glyph.Parent = frame
	end

	if radiant and not undiscovered then
		local star = Instance.new("TextLabel")
		star.Name = "RadiantBadge"
		star.Size = UDim2.fromOffset(14, 14)
		star.Position = UDim2.new(1, -12, 0, -2)
		star.BackgroundColor3 = PALETTE.StarlightGold
		star.Font = Enum.Font.GothamBold
		star.TextSize = 10
		star.Text = "★"
		star.TextColor3 = PALETTE.PanelDark
		addCorner(star, 7)
		star.Parent = frame
	end

	return frame
end

function UIController.ComputeTopHudLayout(safeWidth: number): TopHudLayout
	local width = if typeof(safeWidth) == "number" and safeWidth == safeWidth and safeWidth > 0 then safeWidth else 320

	if width >= WIDE_TOP_HUD_MIN_WIDTH then
		local actWidth = ACTION_TRAY_WIDTH
		local resWidth = math.clamp(width - 28 - actWidth, 180, 380)
		local settingsWidth = 278
		return {
			Stacked = false,
			ResourceX = 10,
			ResourceY = 8,
			ResourceWidth = resWidth,
			ResourceHeight = 42,
			ActionsX = width - 10 - actWidth,
			ActionsY = 8,
			ActionsWidth = actWidth,
			ActionsHeight = 44,
			ToastY = 58,
			SettingsX = width - 10 - settingsWidth,
			SettingsY = 58,
			SettingsWidth = settingsWidth,
		}
	end

	local resWidth = math.max(200, width - 16)
	local actWidth = math.min(ACTION_TRAY_WIDTH, math.max(138, width - 16))
	local settingsWidth = math.clamp(width - 16, 220, 278)
	return {
		Stacked = true,
		ResourceX = math.floor((width - resWidth) * 0.5),
		ResourceY = 8,
		ResourceWidth = resWidth,
		ResourceHeight = 40,
		ActionsX = width - 8 - actWidth,
		ActionsY = 54,
		ActionsWidth = actWidth,
		ActionsHeight = 44,
		ToastY = 104,
		SettingsX = width - 8 - settingsWidth,
		SettingsY = 104,
		SettingsWidth = settingsWidth,
	}
end

function UIController.ComputeGameplayHudLayout(safeWidth: number, safeHeight: number, inputMode: InputMode?): GameplayHudLayout
	local w = if typeof(safeWidth) == "number" and safeWidth == safeWidth and safeWidth > 0 then safeWidth else 320
	local h = if typeof(safeHeight) == "number" and safeHeight == safeHeight and safeHeight > 0 then safeHeight else 568
	local isTouch = inputMode == "Touch"

	if w < WIDE_TOP_HUD_MIN_WIDTH then
		local travelW = math.min(258, w - 16)
		local travelX = math.max(8, w - 8 - travelW)
		local utilW = 152
		local utilX = w - 8 - utilW
		local ledgerW = math.max(138, utilX - 14)
		local settingsW = math.clamp(w - 16, 220, 278)
		local beaconW = math.max(240, w - 16)
		return {
			IsTouchLayout = isTouch,
			IsCompactPortrait = true,
			IsCompactTopStrip = false,
			TravelBar = { X = travelX, Y = 6, Width = travelW, Height = 46 },
			Ledger = { X = 8, Y = 58, Width = ledgerW, Height = 46 },
			UtilityBar = { X = utilX, Y = 58, Width = utilW, Height = 46 },
			Beacon = { X = math.floor((w - beaconW) * 0.5), Y = 110, Width = beaconW, Height = 44 },
			ToastY = 160,
			PerfOverlayY = 160,
			SettingsX = w - 8 - settingsW,
			SettingsY = 110,
			SettingsWidth = settingsW,
		}
	end

	-- Use the compact upper-strip layout for Touch viewports AND narrow Keyboard/Gamepad windows (< 720px)
	-- so the Beacon never clips off-screen at 560-719px widths.
	if isTouch or w < DESKTOP_SINGLE_ROW_MIN_WIDTH then
		local travelW = 218
		local travelX = w - 8 - travelW
		local utilW = 158
		local utilX = travelX - 6 - utilW
		local ledgerW = math.clamp(utilX - 14, 150, 250)
		local settingsW = 278
		local beaconW = if isTouch then math.clamp(w - 310, 220, 320) else math.clamp(w - 24, 240, 420)
		return {
			IsTouchLayout = isTouch,
			IsCompactPortrait = false,
			IsCompactTopStrip = true,
			TravelBar = { X = travelX, Y = 6, Width = travelW, Height = 46 },
			UtilityBar = { X = utilX, Y = 6, Width = utilW, Height = 46 },
			Ledger = { X = 8, Y = 6, Width = ledgerW, Height = 46 },
			Beacon = { X = math.floor((w - beaconW) * 0.5), Y = h - 54, Width = beaconW, Height = if isTouch then 44 else 46 },
			ToastY = 58,
			PerfOverlayY = 58,
			SettingsX = w - 8 - settingsW,
			SettingsY = 58,
			SettingsWidth = settingsW,
		}
	end

	local travelW = 260
	local travelX = w - 12 - travelW
	local ledgerW = 226
	local utilW = 188
	local utilX = 12 + ledgerW + 8
	local minBeaconX = utilX + utilW + 12
	local maxBeaconW = math.max(240, w - minBeaconX - 12)
	local beaconW = math.min(maxBeaconW, math.clamp(math.floor(w * 0.34), 240, 420))
	local beaconX = math.clamp(math.floor((w - beaconW) * 0.5), minBeaconX, math.max(minBeaconX, w - beaconW - 12))
	local settingsW = 278
	return {
		IsTouchLayout = false,
		IsCompactPortrait = false,
		IsCompactTopStrip = false,
		TravelBar = { X = travelX, Y = 8, Width = travelW, Height = 46 },
		Ledger = { X = 12, Y = h - 66, Width = ledgerW, Height = 54 },
		UtilityBar = { X = utilX, Y = h - 66, Width = utilW, Height = 54 },
		Beacon = { X = beaconX, Y = h - 63, Width = beaconW, Height = 48 },
		ToastY = 62,
		PerfOverlayY = 12,
		SettingsX = w - 12 - settingsW,
		SettingsY = 62,
		SettingsWidth = settingsW,
	}
end

function UIController.ComputeDrawerLayout(safeWidth: number, safeHeight: number): DrawerLayout
	local w = if typeof(safeWidth) == "number" and safeWidth == safeWidth and safeWidth > 0 then safeWidth else 320
	local h = if typeof(safeHeight) == "number" and safeHeight == safeHeight and safeHeight > 0 then safeHeight else 568
	local hudL = UIController.ComputeGameplayHudLayout(w, h, currentInputMode)
	local topClear = if hudL.IsCompactPortrait then 112 elseif hudL.IsCompactTopStrip then 58 else 62
	local bottomClear = if hudL.IsCompactPortrait then 10 elseif hudL.IsCompactTopStrip then 58 else 74
	local availH = math.max(180, h - topClear - bottomClear)
	local drawerW = math.clamp(math.floor(w * 0.94), math.min(280, w - 12), 600)
	local drawerH = math.clamp(math.floor(h * 0.72), math.min(210, availH), math.min(520, availH))
	local drawerX = math.floor((w - drawerW) * 0.5)
	local drawerY = math.clamp(math.floor((h - drawerH) * 0.5), topClear, math.max(topClear, h - drawerH - bottomClear))
	return {
		X = drawerX,
		Y = drawerY,
		Width = drawerW,
		Height = drawerH,
	}
end

function UIController.ComputeBagRowLayout(drawerWidth: number, actionCount: number): BagRowLayout
	local w = if typeof(drawerWidth) == "number" and drawerWidth == drawerWidth and drawerWidth > 0 then drawerWidth else 520
	local actions = if actionCount == 2 then 2 else 1
	local stacked = w < NARROW_BAG_DRAWER_MAX_WIDTH
	if stacked then
		return {
			Stacked = true,
			RowHeight = 112,
			MedallionY = 9,
			TextOffsetX = 58,
			TextWidthMargin = 66,
			ActionY = 60,
			ButtonHeight = 44,
			SingleBtnPos = UDim2.new(0, 8, 0, 60),
			SingleBtnSize = UDim2.new(1, -16, 0, 44),
			LeftBtnPos = UDim2.new(0, 8, 0, 60),
			LeftBtnSize = UDim2.new(0.5, -12, 0, 44),
			RightBtnPos = UDim2.new(0.5, 4, 0, 60),
			RightBtnSize = UDim2.new(0.5, -12, 0, 44),
		}
	end

	return {
		Stacked = false,
		RowHeight = 62,
		MedallionY = 10,
		TextOffsetX = 58,
		TextWidthMargin = if actions == 2 then 234 else 174,
		ActionY = 9,
		ButtonHeight = 44,
		SingleBtnPos = UDim2.new(1, -108, 0.5, -22),
		SingleBtnSize = UDim2.fromOffset(100, 44),
		LeftBtnPos = UDim2.new(1, -172, 0.5, -22),
		LeftBtnSize = UDim2.fromOffset(80, 44),
		RightBtnPos = UDim2.new(1, -88, 0.5, -22),
		RightBtnSize = UDim2.fromOffset(80, 44),
	}
end

local function getActiveDrawerWidth(drawer: Frame?): number
	if drawer == nil then
		return 520
	end
	if drawer.Size.X.Offset > 0 then
		return drawer.Size.X.Offset
	end
	if drawer.AbsoluteSize.X > 0 then
		return drawer.AbsoluteSize.X
	end
	return 520
end

local function sizeHudButtonsForLayout(hudL: GameplayHudLayout): ()
	local travelBtnH = hudL.TravelBar.Height
	local utilBtnH = hudL.UtilityBar.Height
	if hudL.IsCompactPortrait then
		if hubButton ~= nil then
			hubButton.Size = UDim2.fromOffset(96, travelBtnH)
		end
		if ranchButton ~= nil then
			ranchButton.Size = UDim2.fromOffset(104, travelBtnH)
		end
		if settingsButton ~= nil then
			settingsButton.Size = UDim2.fromOffset(46, travelBtnH)
		end
		if bagButton ~= nil then
			bagButton.Size = UDim2.fromOffset(74, utilBtnH)
		end
		if guideButton ~= nil then
			guideButton.Size = UDim2.fromOffset(72, utilBtnH)
		end
	elseif hudL.IsCompactTopStrip then
		if hubButton ~= nil then
			hubButton.Size = UDim2.fromOffset(76, travelBtnH)
		end
		if ranchButton ~= nil then
			ranchButton.Size = UDim2.fromOffset(86, travelBtnH)
		end
		if settingsButton ~= nil then
			settingsButton.Size = UDim2.fromOffset(46, travelBtnH)
		end
		if bagButton ~= nil then
			bagButton.Size = UDim2.fromOffset(78, utilBtnH)
		end
		if guideButton ~= nil then
			guideButton.Size = UDim2.fromOffset(74, utilBtnH)
		end
	else
		if hubButton ~= nil then
			hubButton.Size = UDim2.fromOffset(96, travelBtnH)
		end
		if ranchButton ~= nil then
			ranchButton.Size = UDim2.fromOffset(106, travelBtnH)
		end
		if settingsButton ~= nil then
			settingsButton.Size = UDim2.fromOffset(46, travelBtnH)
		end
		if bagButton ~= nil then
			bagButton.Size = UDim2.fromOffset(94, utilBtnH)
		end
		if guideButton ~= nil then
			guideButton.Size = UDim2.fromOffset(88, utilBtnH)
		end
	end
end

local function applyResponsiveTopLayout(): ()
	local screenGui = hudGui
	if screenGui == nil then
		return
	end

	local rawWidth = screenGui.AbsoluteSize.X
	local rawHeight = screenGui.AbsoluteSize.Y
	local safeWidth = if rawWidth > 0 then rawWidth else 320
	local safeHeight = if rawHeight > 0 then rawHeight else 568
	local hudL = UIController.ComputeGameplayHudLayout(safeWidth, safeHeight, currentInputMode)
	local dLayout = UIController.ComputeDrawerLayout(safeWidth, safeHeight)

	if resourceBarFrame ~= nil then
		resourceBarFrame.AnchorPoint = Vector2.new(0, 0)
		resourceBarFrame.Position = UDim2.fromOffset(hudL.Ledger.X, hudL.Ledger.Y)
		resourceBarFrame.Size = UDim2.fromOffset(hudL.Ledger.Width, hudL.Ledger.Height)
	end
	if travelBarFrame ~= nil then
		travelBarFrame.AnchorPoint = Vector2.new(0, 0)
		travelBarFrame.Position = UDim2.fromOffset(hudL.TravelBar.X, hudL.TravelBar.Y)
		travelBarFrame.Size = UDim2.fromOffset(hudL.TravelBar.Width, hudL.TravelBar.Height)
	end
	if utilityBarFrame ~= nil then
		utilityBarFrame.AnchorPoint = Vector2.new(0, 0)
		utilityBarFrame.Position = UDim2.fromOffset(hudL.UtilityBar.X, hudL.UtilityBar.Y)
		utilityBarFrame.Size = UDim2.fromOffset(hudL.UtilityBar.Width, hudL.UtilityBar.Height)
	end
	sizeHudButtonsForLayout(hudL)

	if hintBarFrame ~= nil then
		hintBarFrame.AnchorPoint = Vector2.new(0, 0)
		hintBarFrame.Position = UDim2.fromOffset(hudL.Beacon.X, hudL.Beacon.Y)
		hintBarFrame.Size = UDim2.fromOffset(hudL.Beacon.Width, hudL.Beacon.Height)
	end
	if toastLabel ~= nil then
		toastLabel.Position = UDim2.new(0.5, 0, 0, hudL.ToastY)
	end
	if perfOverlayFrame ~= nil then
		local perfWidth = math.min(296, safeWidth - 20)
		perfOverlayFrame.AnchorPoint = Vector2.new(0, 0)
		perfOverlayFrame.Position = UDim2.fromOffset(10, hudL.PerfOverlayY)
		perfOverlayFrame.Size = UDim2.fromOffset(perfWidth, 44)
	end
	if bagDrawer ~= nil then
		bagDrawer.AnchorPoint = Vector2.new(0, 0)
		bagDrawer.Position = UDim2.fromOffset(dLayout.X, dLayout.Y)
		bagDrawer.Size = UDim2.fromOffset(dLayout.Width, dLayout.Height)
	end
	if guideDrawer ~= nil then
		guideDrawer.AnchorPoint = Vector2.new(0, 0)
		guideDrawer.Position = UDim2.fromOffset(dLayout.X, dLayout.Y)
		guideDrawer.Size = UDim2.fromOffset(dLayout.Width, dLayout.Height)
	end
	if settingsDrawer ~= nil then
		settingsDrawer.AnchorPoint = Vector2.new(0, 0)
		settingsDrawer.Position = UDim2.fromOffset(hudL.SettingsX, hudL.SettingsY)
		settingsDrawer.Size = UDim2.fromOffset(hudL.SettingsWidth, SETTINGS_DRAWER_HEIGHT)
	end

	local nextNarrow = dLayout.Width < NARROW_BAG_DRAWER_MAX_WIDTH
	if bagOpen and latestOwnerState ~= nil and lastBagDrawerNarrow ~= nil and lastBagDrawerNarrow ~= nextNarrow and rebuildBagContents ~= nil then
		rebuildBagContents(true)
	end
	if guideOpen and latestOwnerState ~= nil and lastGuideDrawerNarrow ~= nil and lastGuideDrawerNarrow ~= nextNarrow and rebuildFieldGuideContents ~= nil then
		rebuildFieldGuideContents(true)
	end
end

function UIController.ComputeGuideStructureSignature(dto: Types.OwnerStateDTO): string
	local radiantBySpecies: { [Types.SpeciesId]: boolean } = {}
	for _, item in pairs(dto.Items) do
		if item.Variant == "Radiant" then
			radiantBySpecies[item.SpeciesId] = true
		end
	end
	local parts: { string } = {}
	for _, speciesId in ipairs(CritterConfig.OrderedIds) do
		local discFlag = if dto.DiscoveredSpecies[speciesId] == true then "1" else "0"
		local radFlag = if radiantBySpecies[speciesId] == true then "1" else "0"
		table.insert(parts, string.format("%s:%s:%s", speciesId, discFlag, radFlag))
	end
	return table.concat(parts, ";")
end

function UIController.ComputeBagStructureSignature(dto: Types.OwnerStateDTO, pendingSellUID: string?): string
	local itemKeys: { string } = {}
	for uid in pairs(dto.Items) do
		table.insert(itemKeys, uid)
	end
	table.sort(itemKeys)

	local parts: { string } = {
		string.format("cap:%d|res:%d|sell:%s", dto.BagCap, dto.ReservedBagSlots or 0, pendingSellUID or ""),
	}

	for _, upgradeId in ipairs(UpgradeConfig.OrderedIds) do
		table.insert(parts, string.format("u:%s=%s", upgradeId, if dto.Upgrades[upgradeId] == true then "1" else "0"))
	end

	for _, speciesId in ipairs(CritterConfig.OrderedIds) do
		table.insert(
			parts,
			string.format("d:%s=%s", speciesId, if dto.DiscoveredSpecies[speciesId] == true then "1" else "0")
		)
	end

	for _, uid in ipairs(itemKeys) do
		local item = dto.Items[uid]
		table.insert(
			parts,
			string.format(
				"i:%s|%s|%s|%s|%s|%s|%s",
				item.UID,
				item.SpeciesId,
				item.Variant,
				item.State,
				item.AssignedSlot or "",
				tostring(item.MaturesAt or 0),
				tostring(item.FeedLevel or 0)
			)
		)
	end

	return table.concat(parts, ";")
end

local function countBagAndIncome(dto: Types.OwnerStateDTO): (number, number, number, number)
	local bagCount = 0
	local totalRate = 0
	local penCount = 0
	local incubatingCount = 0
	for _, item in pairs(dto.Items) do
		if item.State == "PodInBag" or item.State == "HatchedInBag" then
			bagCount += 1
		elseif item.State == "Incubating" then
			incubatingCount += 1
		elseif item.State == "InPen" then
			penCount += 1
			totalRate += EconomyMath.GetCritterCoinsPerSecond(item.SpeciesId, item.Variant, item.FeedLevel)
		end
	end
	return bagCount, incubatingCount, penCount, totalRate
end

local function findEmptyUnlockedIncubator(dto: Types.OwnerStateDTO): string?
	if dto.Slots["Incubator_1"] == nil then
		return "Incubator_1"
	end
	if dto.Upgrades["Incubator_2"] == true and dto.Slots["Incubator_2"] == nil then
		return "Incubator_2"
	end
	return nil
end

local function findEmptyUnlockedPen(dto: Types.OwnerStateDTO): string?
	if dto.Slots["Pen_1"] == nil then
		return "Pen_1"
	end
	if dto.Upgrades["PenSlot_2"] == true and dto.Slots["Pen_2"] == nil then
		return "Pen_2"
	end
	if dto.Upgrades["PenSlot_3"] == true and dto.Slots["Pen_3"] == nil then
		return "Pen_3"
	end
	if dto.Upgrades["PenSlot_4"] == true and dto.Slots["Pen_4"] == nil then
		return "Pen_4"
	end
	if dto.Upgrades["PenSlot_5"] == true and dto.Slots["Pen_5"] == nil then
		return "Pen_5"
	end
	return nil
end

local function isWithinStationRange(stationKind: string, targetId: string): (boolean, string)
	local player = Players.LocalPlayer
	if player == nil then
		return false, "PlayerUnavailable"
	end
	local char = player.Character
	local humanoid = if char ~= nil then char:FindFirstChildOfClass("Humanoid") else nil
	local rootPart = if char ~= nil then char:FindFirstChild("HumanoidRootPart") else nil
	if humanoid == nil or humanoid.Health <= 0 or rootPart == nil or not rootPart:IsA("BasePart") then
		return false, "CharacterUnavailable"
	end

	local anchor = PlotVisualController.GetStationPartForUserId(player.UserId, stationKind, targetId)
	if anchor == nil then
		return false, "MissingStation"
	end

	local dist = (rootPart.Position - anchor.Position).Magnitude
	if dist ~= dist or dist > Constants.MAX_STATION_INTERACT_DISTANCE then
		return false, "OutOfRange"
	end
	return true, "Ok"
end

function UIController.ShowToast(message: string, kind: ToastKind?): ()
	local label = toastLabel
	if label == nil then
		return
	end

	toastToken += 1
	local myToken = toastToken
	local resolvedKind: ToastKind = kind or "Info"
	if resolvedKind == "Success" then
		label.BackgroundColor3 = Color3.fromRGB(28, 72, 54)
		label.TextColor3 = PALETTE.MeadowMint
	elseif resolvedKind == "Warn" then
		label.BackgroundColor3 = Color3.fromRGB(82, 42, 34)
		label.TextColor3 = PALETTE.StarlightGold
	else
		label.BackgroundColor3 = PALETTE.PanelDark
		label.TextColor3 = PALETTE.OrbitalCyan
	end

	label.Text = message
	label.Visible = true

	task.delay(2.8, function()
		if toastToken == myToken and toastLabel ~= nil then
			toastLabel.Visible = false
		end
	end)
end

local function updateActionButtonsText(): ()
	local count = 0
	if latestOwnerState ~= nil then
		local bCount = countBagAndIncome(latestOwnerState)
		count = bCount
	end
	if bagButtonLabel ~= nil then
		bagButtonLabel.Text = string.format("Bag (%d)", count)
	elseif bagButton ~= nil then
		bagButton.Text = string.format("Bag (%d)", count)
	end

	if controlsHintLabel ~= nil then
		if currentInputMode == "Touch" then
			controlsHintLabel.Text = "Touch: Tap Meteors, Prompts, Bag & Guide buttons"
		elseif currentInputMode == "Gamepad" then
			controlsHintLabel.Text = "Gamepad: X Rescue | Y Bag | L1 Guide | B Close Drawer"
		else
			controlsHintLabel.Text = "Keyboard: E Interact / Space Burst | B Bag | G Guide"
		end
	end
end

local function readPerfStatsSnapshot(): (number, number, number, number)
	local okTotal, rawTotal = pcall(function()
		return Stats:GetTotalMemoryUsageMb()
	end)
	local totalMem = if okTotal and typeof(rawTotal) == "number" then rawTotal else 0

	local okLua, rawLua = pcall(function()
		return Stats:GetMemoryUsageMbForTag(Enum.DeveloperMemoryTag.LuaHeap)
	end)
	local luaMem = if okLua and typeof(rawLua) == "number" then rawLua else 0

	local visualsFolder = workspace:FindFirstChild("StarfallClientVisuals")
	local visCount = if visualsFolder ~= nil then #visualsFolder:GetChildren() else 0
	local metCount = #CollectionService:GetTagged(Constants.TAG_ACTIVE_METEOR)

	return totalMem, luaMem, visCount, metCount
end

local function updatePerfReadout(fps: number, avgFps: number, minFps: number, frameMs: number, elapsedSec: number, emitLog: boolean): ()
	local totalMem, luaMem, visCount, metCount = readPerfStatsSnapshot()
	local deltaMem = totalMem - perfBaselineMemMb
	local deltaSign = if deltaMem >= 0 then "+" else ""
	local elapsedStr = FormatUtil.FormatTimer(math.floor(elapsedSec))

	if perfLine1Label ~= nil then
		if fps > 0 then
			perfLine1Label.Text = string.format(
				"FPS: %.0f (Avg %.0f / Min %.0f) | %.1fms | T+%s",
				fps,
				avgFps,
				minFps,
				frameMs,
				elapsedStr
			)
			perfLine1Label.TextColor3 = if fps >= 30
				then PALETTE.MeadowMint
				elseif fps >= 24 then PALETTE.StarlightGold
				else PALETTE.DangerRed
		else
			perfLine1Label.Text = string.format("FPS: sampling... | T+%s", elapsedStr)
			perfLine1Label.TextColor3 = PALETTE.OrbitalCyan
		end
	end

	if perfLine2Label ~= nil then
		perfLine2Label.Text = string.format("Mem: %.0fMB (%s%.0f) | Vis: %d | Met: %d", totalMem, deltaSign, deltaMem, visCount, metCount)
	end

	if emitLog then
		if fps > 0 then
			print(string.format(
				"[SoakTelemetry] Elapsed=%s | FPS=%.1f (Avg=%.1f Min=%.1f) | FrameMs=%.1f | TotalMemMB=%.1f | DeltaMemMB=%s%.1f | LuaHeapMB=%.1f | Visuals=%d | Meteors=%d",
				elapsedStr,
				fps,
				avgFps,
				minFps,
				frameMs,
				totalMem,
				deltaSign,
				deltaMem,
				luaMem,
				visCount,
				metCount
			))
		else
			print(string.format(
				"[SoakTelemetry] Elapsed=%s | BaselineTotalMemMB=%.1f | DeltaMemMB=+0.0 | LuaHeapMB=%.1f | Visuals=%d | Meteors=%d",
				elapsedStr,
				totalMem,
				luaMem,
				visCount,
				metCount
			))
		end
	end
end

local function updatePerfToggleButtonUI(): ()
	if perfToggleButton ~= nil then
		perfToggleButton.Text = if perfOverlayEnabled then "Soak Perf Stats: ON" else "Soak Perf Stats: OFF"
		perfToggleButton.BackgroundColor3 = if perfOverlayEnabled then PALETTE.OrbitalCyan else PALETTE.CardDark
		perfToggleButton.TextColor3 = if perfOverlayEnabled then PALETTE.PanelDark else PALETTE.TextCream
	end
end

local function setPerfOverlayEnabled(enabled: boolean): ()
	if perfRenderConn ~= nil then
		perfRenderConn:Disconnect()
		perfRenderConn = nil
	end

	perfOverlayEnabled = enabled
	updatePerfToggleButtonUI()

	if perfOverlayFrame ~= nil then
		perfOverlayFrame.Visible = enabled
	end

	if not enabled then
		return
	end

	perfStartClock = os.clock()
	perfWindowFrames = 0
	perfWindowDt = 0
	perfTotalFrames = 0
	perfTotalDt = 0
	perfMinFps = math.huge
	perfLastLogMinute = 0
	local baseTotal = readPerfStatsSnapshot()
	perfBaselineMemMb = baseTotal
	updatePerfReadout(0, 0, 0, 0, 0, true)

	perfRenderConn = RunService.RenderStepped:Connect(function(dt: number)
		if not perfOverlayEnabled then
			return
		end
		if typeof(dt) ~= "number" or dt ~= dt or dt <= 0 then
			return
		end

		perfWindowFrames += 1
		perfWindowDt += dt
		perfTotalFrames += 1
		perfTotalDt += dt

		if perfWindowDt >= 1.0 then
			local fps = perfWindowFrames / perfWindowDt
			local avgFps = perfTotalFrames / math.max(0.001, perfTotalDt)
			perfMinFps = math.min(perfMinFps, fps)
			local frameMs = (perfWindowDt / perfWindowFrames) * 1000
			local elapsed = math.max(0, os.clock() - perfStartClock)
			local minuteIdx = math.floor(elapsed / 60)
			local shouldLog = minuteIdx > perfLastLogMinute
			if shouldLog then
				perfLastLogMinute = minuteIdx
			end

			updatePerfReadout(fps, avgFps, perfMinFps, frameMs, elapsed, shouldLog)
			perfWindowFrames = 0
			perfWindowDt = 0
		end
	end)
end

local function updateSettingsTogglesUI(muted: boolean, reducedMotion: boolean): ()
	if muteToggleButton ~= nil then
		muteToggleButton.Text = if muted then "Mute Sound: ON" else "Mute Sound: OFF"
		muteToggleButton.BackgroundColor3 = if muted then PALETTE.EmberCoral else PALETTE.CardDark
		muteToggleButton.TextColor3 = if muted then PALETTE.PanelDark else PALETTE.TextCream
	end
	if motionToggleButton ~= nil then
		motionToggleButton.Text = if reducedMotion then "Reduced Motion: ON" else "Reduced Motion: OFF"
		motionToggleButton.BackgroundColor3 = if reducedMotion then PALETTE.OrbitalCyan else PALETTE.CardDark
		motionToggleButton.TextColor3 = if reducedMotion then PALETTE.PanelDark else PALETTE.TextCream
	end
	updatePerfToggleButtonUI()
end

function UIController.SetMeteorActionHandler(handler: ((meteorModel: Model, expectedUID: string?) -> boolean)?): ()
	meteorActionHandler = handler
end

function UIController.SelectBeaconMeteorCandidate(
	candidates: { MeteorBeaconCandidate },
	playerUserId: number,
	playerPos: Vector3,
	ownedUpgrades: { [string]: boolean }?
): (MeteorBeaconCandidate?, Types.UpgradeId?)
	local upgrades = ownedUpgrades or {}
	local bestEligible: MeteorBeaconCandidate? = nil
	local bestEligibleDist = Constants.MAX_CRACK_START_DISTANCE
	local bestBlocked: MeteorBeaconCandidate? = nil
	local bestBlockedDist = Constants.MAX_CRACK_START_DISTANCE
	local bestBlockedUpgrade: Types.UpgradeId? = nil

	for _, cand in ipairs(candidates) do
		local starterOk = not cand.IsStarter or cand.OwnerUserId == playerUserId
		local lureOk = cand.LuredByUserId == 0 or cand.LuredByUserId == playerUserId
		if cand.UID ~= "" and cand.PromptEnabled and starterOk and lureOk then
			local dist = (playerPos - cand.Position).Magnitude
			if dist == dist and dist <= Constants.MAX_CRACK_START_DISTANCE then
				local mDef = MeteorConfig.ById[cand.Trait]
				if mDef ~= nil then
					local reqUpgrade = mDef.RequiredUpgradeId
					local toolOwned = reqUpgrade == nil or upgrades[reqUpgrade] == true
					if toolOwned then
						if bestEligible == nil or dist < bestEligibleDist then
							bestEligible = cand
							bestEligibleDist = dist
						end
					else
						if bestBlocked == nil or dist < bestBlockedDist then
							bestBlocked = cand
							bestBlockedDist = dist
							bestBlockedUpgrade = reqUpgrade
						end
					end
				end
			end
		end
	end

	if bestEligible ~= nil then
		return bestEligible, nil
	end
	if bestBlocked ~= nil then
		return bestBlocked, bestBlockedUpgrade
	end
	return nil, nil
end

function UIController.ComputeBeaconState(dto: Types.OwnerStateDTO?, ctx: BeaconContext): BeaconState
	if dto == nil then
		return {
			Visible = true,
			Text = "Connecting to Ranch...",
			TextColor = PALETTE.StarlightGold,
			ActionKind = nil,
			ActionLabel = nil,
			ActionTargetId = nil,
			ActionItemUID = nil,
			ActionColor = nil,
			ArtEntry = ArtAssetConfig.GetNavArt("Hub"),
			PulseAmber = false,
		}
	end

	local nowClock = ctx.NowClock
	local hasMatureIncubator = false
	local matureSlotId = ctx.ReadyIncubatorSlot
	local shortestRemaining = math.huge
	local firstPodUID: string? = nil
	local firstHatchedUID: string? = nil
	local activePenCount = 0

	for uid, item in pairs(dto.Items) do
		if item.State == "Incubating" and item.MaturesAt ~= nil then
			local rem = item.MaturesAt - nowClock
			if rem <= 0 then
				hasMatureIncubator = true
				if matureSlotId == nil then
					matureSlotId = item.AssignedSlot or "Incubator_1"
				end
			elseif rem < shortestRemaining then
				shortestRemaining = rem
			end
		elseif item.State == "PodInBag" then
			if firstPodUID == nil then
				firstPodUID = uid
			end
		elseif item.State == "HatchedInBag" then
			if firstHatchedUID == nil then
				firstHatchedUID = uid
			end
		elseif item.State == "InPen" then
			activePenCount += 1
		end
	end

	local freePen = ctx.FreePenSlot or findEmptyUnlockedPen(dto)
	local freeIncubator = ctx.FreeIncubatorSlot or findEmptyUnlockedIncubator(dto)
	local hasAnyReadyHatch = hasMatureIncubator or ctx.ReadyIncubatorSlot ~= nil

	-- 1. In-Range Ready Incubator (highest priority)
	if hasAnyReadyHatch and ctx.ReadyIncubatorInRange and matureSlotId ~= nil then
		return {
			Visible = true,
			Text = "Hatch Ready at your Incubator!",
			TextColor = PALETTE.StarlightGold,
			ActionKind = "Hatch",
			ActionLabel = "Hatch Ready",
			ActionTargetId = matureSlotId,
			ActionItemUID = nil,
			ActionColor = PALETTE.StarlightGold,
			ArtEntry = ArtAssetConfig.GetUpgradeArt("Incubator_2"),
			PulseAmber = true,
		}
	end

	-- 2A. Nearby Eligible Active Meteor (in range, enabled RescuePrompt, tool unlocked)
	if ctx.NearbyMeteorTrait ~= nil and ctx.NearbyMeteorLockedUpgradeId == nil then
		local trait = ctx.NearbyMeteorTrait
		local meteorDef = MeteorConfig.ById[trait]
		local meteorArt = ArtAssetConfig.GetMeteorArt(trait)
		local label = if trait == "Astral"
			then "Crack Astral"
			elseif trait == "Frost" then "Crack Frost"
			else "Crack Meteor"
		local actionColor = if trait == "Astral"
			then PALETTE.AstralViolet
			elseif trait == "Frost" then PALETTE.OrbitalCyan
			else PALETTE.StarlightGold
		return {
			Visible = true,
			Text = string.format("%s nearby — ready to rescue!", meteorDef.DisplayName),
			TextColor = PALETTE.TextCream,
			ActionKind = "CrackMeteor",
			ActionLabel = label,
			ActionTargetId = trait,
			ActionItemUID = ctx.NearbyMeteorUID,
			ActionColor = actionColor,
			ArtEntry = meteorArt,
			PulseAmber = trait == "Astral",
		}
	end

	-- 2B. Pod in Bag + Free Incubator in range
	if firstPodUID ~= nil and freeIncubator ~= nil and ctx.FreeIncubatorInRange then
		return {
			Visible = true,
			Text = "Incubator ready for your Star-Pod!",
			TextColor = PALETTE.OrbitalCyan,
			ActionKind = "Incubate",
			ActionLabel = "Incubate Pod",
			ActionTargetId = freeIncubator,
			ActionItemUID = firstPodUID,
			ActionColor = PALETTE.OrbitalCyan,
			ArtEntry = ArtAssetConfig.GetUpgradeArt("Incubator_2"),
			PulseAmber = false,
		}
	end

	-- 2C. Hatched Critter in Bag + Free Pen in range
	if firstHatchedUID ~= nil and freePen ~= nil and ctx.FreePenInRange then
		return {
			Visible = true,
			Text = "Open Habitat Pen slot ready!",
			TextColor = PALETTE.MeadowMint,
			ActionKind = "PlaceInPen",
			ActionLabel = "Place Critter",
			ActionTargetId = freePen,
			ActionItemUID = firstHatchedUID,
			ActionColor = PALETTE.MeadowMint,
			ArtEntry = ArtAssetConfig.GetUpgradeArt("PenSlot_2"),
			PulseAmber = false,
		}
	end

	-- 3. Out-of-Range Ready Incubator reminder (shown only when no usable nearby action exists)
	if hasAnyReadyHatch then
		return {
			Visible = true,
			Text = "Head to your Incubator — Hatch Ready!",
			TextColor = PALETTE.StarlightGold,
			ActionKind = nil,
			ActionLabel = nil,
			ActionTargetId = nil,
			ActionItemUID = nil,
			ActionColor = nil,
			ArtEntry = ArtAssetConfig.GetUpgradeArt("Incubator_2"),
			PulseAmber = true,
		}
	end

	-- 4. Tool-locked nearby Meteor hint
	if ctx.NearbyMeteorTrait ~= nil and ctx.NearbyMeteorLockedUpgradeId ~= nil then
		local meteorArt = ArtAssetConfig.GetMeteorArt(ctx.NearbyMeteorTrait)
		local upDef = (UpgradeConfig.ById :: { [string]: Types.UpgradeDefinition })[ctx.NearbyMeteorLockedUpgradeId]
		local upName = if upDef ~= nil then upDef.DisplayName else tostring(ctx.NearbyMeteorLockedUpgradeId)
		return {
			Visible = true,
			Text = string.format("Needs %s (Hub Workbench)", upName),
			TextColor = PALETTE.EmberCoral,
			ActionKind = nil,
			ActionLabel = nil,
			ActionTargetId = nil,
			ActionItemUID = nil,
			ActionColor = nil,
			ArtEntry = meteorArt,
			PulseAmber = false,
		}
	end

	-- 5. Onboarding loop hints (exact S4-04 strings preserved)
	if activePenCount == 0 then
		if firstHatchedUID ~= nil and freePen ~= nil then
			return {
				Visible = true,
				Text = "Walk to Pen #1 to place your Critter!",
				TextColor = PALETTE.MeadowMint,
				ArtEntry = ArtAssetConfig.GetUpgradeArt("PenSlot_2"),
				PulseAmber = false,
			}
		elseif firstPodUID ~= nil and freeIncubator ~= nil then
			return {
				Visible = true,
				Text = "Walk to Incubator #1 to hatch!",
				TextColor = PALETTE.OrbitalCyan,
				ArtEntry = ArtAssetConfig.GetUpgradeArt("Incubator_2"),
				PulseAmber = false,
			}
		elseif shortestRemaining < math.huge then
			return {
				Visible = true,
				Text = string.format("Hatching (%s) — crack Basin Meteors!", FormatUtil.FormatTimer(shortestRemaining)),
				TextColor = PALETTE.TextCream,
				ArtEntry = ArtAssetConfig.GetUpgradeArt("Incubator_2"),
				PulseAmber = false,
			}
		elseif dto.StarterMeteorCompleted == true then
			return {
				Visible = true,
				Text = "Explore Ember Basin to crack an Ember Meteor!",
				TextColor = PALETTE.OrbitalCyan,
				ArtEntry = ArtAssetConfig.GetMeteorArt("Ember"),
				PulseAmber = false,
			}
		end
		return {
			Visible = true,
			Text = "Rescue your glowing Starter Meteor!",
			TextColor = PALETTE.StarlightGold,
			ArtEntry = ArtAssetConfig.GetMeteorArt("Ember"),
			PulseAmber = false,
		}
	end

	return {
		Visible = false,
		Text = "",
		TextColor = PALETTE.TextCream,
		ArtEntry = nil,
		PulseAmber = false,
	}
end

local function gatherBeaconContext(dto: Types.OwnerStateDTO?, nowClock: number): BeaconContext
	local readySlot: string? = nil
	local readyInRange = false
	local freeInc = if dto ~= nil then findEmptyUnlockedIncubator(dto) else nil
	local freeIncInRange = false
	local freePen = if dto ~= nil then findEmptyUnlockedPen(dto) else nil
	local freePenInRange = false

	if dto ~= nil then
		for _, item in pairs(dto.Items) do
			if item.State == "Incubating" and item.MaturesAt ~= nil and (item.MaturesAt - nowClock) <= 0 then
				local slotId = item.AssignedSlot or "Incubator_1"
				local inRange = isWithinStationRange("Incubator", slotId)
				if readySlot == nil or inRange then
					readySlot = slotId
					readyInRange = inRange
					if inRange then
						break
					end
				end
			end
		end
		if freeInc ~= nil then
			freeIncInRange = isWithinStationRange("Incubator", freeInc)
		end
		if freePen ~= nil then
			freePenInRange = isWithinStationRange("Pen", freePen)
		end
	end

	local nearbyMeteor: Model? = nil
	local nearbyUID: string? = nil
	local nearbyTrait: Types.MeteorTraitId? = nil
	local nearbyLocked: Types.UpgradeId? = nil
	local player = Players.LocalPlayer
	local char = if player ~= nil then player.Character else nil
	local rootPart = if char ~= nil then char:FindFirstChild("HumanoidRootPart") else nil
	if player ~= nil and rootPart ~= nil and rootPart:IsA("BasePart") then
		local candidates: { MeteorBeaconCandidate } = {}
		for _, inst in ipairs(CollectionService:GetTagged(Constants.TAG_ACTIVE_METEOR)) do
			if inst:IsA("Model") then
				local rawUid = inst:GetAttribute("MeteorUID")
				local rawTrait = inst:GetAttribute("Trait")
				local rescuePrompt = inst:FindFirstChild("RescuePrompt", true)
				local promptEnabled = rescuePrompt ~= nil and rescuePrompt:IsA("ProximityPrompt") and rescuePrompt.Enabled
				if typeof(rawUid) == "string" and rawUid ~= "" and typeof(rawTrait) == "string"
					and (MeteorConfig.ById :: { [string]: Types.MeteorTraitDefinition })[rawTrait] ~= nil
				then
					local ownerAttr = inst:GetAttribute("OwnerUserId")
					local luredAttr = inst:GetAttribute("LuredByUserId")
					table.insert(candidates, {
						Model = inst,
						UID = rawUid,
						Trait = rawTrait :: Types.MeteorTraitId,
						Position = inst:GetPivot().Position,
						IsStarter = inst:GetAttribute("IsStarter") == true,
						OwnerUserId = if typeof(ownerAttr) == "number" then ownerAttr else 0,
						LuredByUserId = if typeof(luredAttr) == "number" then luredAttr else 0,
						PromptEnabled = promptEnabled,
					})
				end
			end
		end
		local selected, lockedUp = UIController.SelectBeaconMeteorCandidate(
			candidates,
			player.UserId,
			rootPart.Position,
			if dto ~= nil then dto.Upgrades else nil
		)
		if selected ~= nil then
			nearbyMeteor = selected.Model
			nearbyUID = selected.UID
			nearbyTrait = selected.Trait
			nearbyLocked = lockedUp
		end
	end

	return {
		NowClock = nowClock,
		ReadyIncubatorSlot = readySlot,
		ReadyIncubatorInRange = readyInRange,
		NearbyMeteorModel = nearbyMeteor,
		NearbyMeteorUID = nearbyUID,
		NearbyMeteorTrait = nearbyTrait,
		NearbyMeteorLockedUpgradeId = nearbyLocked,
		FreeIncubatorSlot = freeInc,
		FreeIncubatorInRange = freeIncInRange,
		FreePenSlot = freePen,
		FreePenInRange = freePenInRange,
	}
end

local function updateContextualHint(togglePulse: boolean?): ()
	local label = hintLabel
	local bar = hintBarFrame
	if label == nil then
		return
	end

	local nowClock = workspace:GetServerTimeNow()
	local ctx = gatherBeaconContext(latestOwnerState, nowClock)
	local bState = UIController.ComputeBeaconState(latestOwnerState, ctx)
	currentBeaconState = bState
	if bar ~= nil then
		bar:SetAttribute("ActiveMeteorUID", if bState.ActionKind == "CrackMeteor" then (bState.ActionItemUID or "") else "")
	end

	label.Text = bState.Text
	label.TextColor3 = bState.TextColor

	if beaconActionButton ~= nil then
		if bState.ActionKind ~= nil and bState.ActionLabel ~= nil then
			beaconActionButton.Visible = true
			beaconActionButton.Text = bState.ActionLabel
			beaconActionButton.BackgroundColor3 = bState.ActionColor or PALETTE.StarlightGold
			beaconActionButton.TextColor3 = PALETTE.PanelDark
			label.Size = UDim2.new(1, -158, 1, 0)
			label.Position = UDim2.fromOffset(44, 0)
		else
			beaconActionButton.Visible = false
			label.Size = UDim2.new(1, -54, 1, 0)
			label.Position = UDim2.fromOffset(44, 0)
		end
	end

	if beaconIconHolder ~= nil then
		for _, ch in ipairs(beaconIconHolder:GetChildren()) do
			ch:Destroy()
		end
		if bState.ArtEntry ~= nil then
			attachArtMedallion(beaconIconHolder, bState.ArtEntry, {
				SizePx = 30,
				Position = UDim2.fromOffset(0, 0),
			})
		end
	end

	if beaconStroke ~= nil then
		if bState.PulseAmber then
			if togglePulse == true then
				beaconPulsePhase = not beaconPulsePhase
			end
			local reduced = SoundController.IsReducedMotion()
			beaconStroke.Color = if not reduced and beaconPulsePhase then PALETTE.EmberCoral else PALETTE.StarlightGold
			beaconStroke.Thickness = if not reduced and beaconPulsePhase then 2.2 else 1.8
		else
			beaconPulsePhase = false
			beaconStroke.Color = PALETTE.BrassTrim
			beaconStroke.Thickness = 1.5
		end
	end

	if bar ~= nil then
		bar.Visible = bState.Visible
	end
end

local function syncScrollCanvasSize(scroll: ScrollingFrame?, layout: UIListLayout?, minHeight: number?): ()
	if scroll == nil or layout == nil then
		return
	end
	local contentH = math.ceil(layout.AbsoluteContentSize.Y) + 16
	if minHeight ~= nil then
		contentH = math.max(contentH, minHeight)
	end
	scroll.CanvasSize = UDim2.fromOffset(0, contentH)
end

local function getMaxScrollY(scroll: ScrollingFrame?, layout: UIListLayout?): number
	if scroll == nil then
		return 0
	end
	local layoutH = if layout ~= nil then math.ceil(layout.AbsoluteContentSize.Y) + 16 else 0
	local canvasH = math.max(scroll.AbsoluteCanvasSize.Y, layoutH)
	return math.max(0, canvasH - scroll.AbsoluteWindowSize.Y)
end

local function syncBagCanvasSize(minHeight: number?): ()
	syncScrollCanvasSize(bagScrollFrame, bagScrollLayout, minHeight)
end

local function getMaxBagScrollY(): number
	return getMaxScrollY(bagScrollFrame, bagScrollLayout)
end

local function canSelectGuiObject(target: GuiObject?): boolean
	if target == nil then
		return false
	end
	if not GuiService.GuiNavigationEnabled then
		return false
	end
	local root = hudGui
	if root == nil or not root.Enabled or not target:IsDescendantOf(root) then
		return false
	end
	if not target.Selectable or not target.Visible then
		return false
	end

	local current: Instance? = target.Parent
	while current ~= nil and current ~= root do
		if current:IsA("GuiObject") and not current.Visible then
			return false
		end
		current = current.Parent
	end

	local absSize = target.AbsoluteSize
	if absSize.X <= 0 or absSize.Y <= 0 then
		return false
	end
	return true
end

local function safeSetSelectedObject(target: GuiObject?): boolean
	if target == nil then
		GuiService.SelectedObject = nil
		return true
	end
	if not canSelectGuiObject(target) then
		return false
	end
	GuiService.SelectedObject = target
	return GuiService.SelectedObject == target
end

local function resolveBagSelectionTarget(preferredKey: string?): GuiObject?
	if preferredKey ~= nil then
		if bagButtonsByKey[preferredKey] ~= nil then
			return bagButtonsByKey[preferredKey]
		end
		if preferredKey == "CloseBag" and bagCloseButton ~= nil then
			return bagCloseButton
		end
	end
	return firstBagSelectable or bagCloseButton
end

local function resolveGuideSelectionTarget(preferredKey: string?): GuiObject?
	if preferredKey ~= nil then
		if guideButtonsByKey[preferredKey] ~= nil then
			return guideButtonsByKey[preferredKey]
		end
		if preferredKey == "CloseGuide" and guideCloseButton ~= nil then
			return guideCloseButton
		end
	end
	return firstGuideSelectable or guideCloseButton
end

local rebuildBagContents: (preserveFocusAndScroll: boolean?) -> ()
local rebuildFieldGuideContents: (preserveFocusAndScroll: boolean?) -> ()

local function applyDrawerVisibility(preferredBagKey: string?, preferredGuideKey: string?): ()
	if bagDrawer ~= nil then
		bagDrawer.Visible = bagOpen
	end
	if guideDrawer ~= nil then
		guideDrawer.Visible = guideOpen
	end
	if settingsDrawer ~= nil then
		settingsDrawer.Visible = settingsOpen
	end

	if currentInputMode ~= "Gamepad" then
		return
	end

	if bagOpen then
		if not bagRestoreInFlight then
			local currentSelected = GuiService.SelectedObject
			local insideBag = currentSelected ~= nil and bagDrawer ~= nil and currentSelected:IsDescendantOf(bagDrawer)
			if preferredBagKey ~= nil or not insideBag then
				local target = resolveBagSelectionTarget(preferredBagKey or lastFocusedBagKey)
				safeSetSelectedObject(target)
			end
		end
	elseif guideOpen then
		if not guideRestoreInFlight then
			local currentSelected = GuiService.SelectedObject
			local insideGuide = currentSelected ~= nil and guideDrawer ~= nil and currentSelected:IsDescendantOf(guideDrawer)
			if preferredGuideKey ~= nil or not insideGuide then
				local target = resolveGuideSelectionTarget(preferredGuideKey or lastFocusedGuideKey)
				safeSetSelectedObject(target)
			end
		end
	elseif settingsOpen then
		local currentSelected = GuiService.SelectedObject
		local insideSettings = currentSelected ~= nil and settingsDrawer ~= nil and currentSelected:IsDescendantOf(settingsDrawer)
		if not insideSettings then
			if canSelectGuiObject(muteToggleButton) then
				safeSetSelectedObject(muteToggleButton)
			else
				task.spawn(function()
					RunService.RenderStepped:Wait()
					if settingsOpen and currentInputMode == "Gamepad" then
						safeSetSelectedObject(muteToggleButton)
					end
				end)
			end
		end
	else
		safeSetSelectedObject(nil)
	end
end

local function refreshUpgradeAffordabilityInPlace(dto: Types.OwnerStateDTO): ()
	for _, upgradeId in ipairs(UpgradeConfig.OrderedIds) do
		local btn = upgradeBuyButtons[upgradeId]
		if btn ~= nil then
			local def = UpgradeConfig.ById[upgradeId]
			local canAfford = dto.Coins >= def.Cost
			btn.BackgroundColor3 = if canAfford then PALETTE.MeadowMint else PALETTE.CardDark
			btn.TextColor3 = if canAfford then PALETTE.PanelDark else PALETTE.TextMuted
		end
	end

	local canFeed = dto.Coins >= Constants.CRITTER_FEED_COST
	for _, feedBtn in pairs(feedButtonsBySlot) do
		feedBtn.BackgroundColor3 = if canFeed then PALETTE.MeadowMint else PALETTE.CardDark
		feedBtn.TextColor3 = if canFeed then PALETTE.PanelDark else PALETTE.TextMuted
	end

	if frostLureButton ~= nil then
		local canLure = dto.Upgrades["FrostCracker"] == true and dto.Coins >= Constants.FROST_LURE_COST
		frostLureButton.BackgroundColor3 = if canLure then PALETTE.MeadowMint else PALETTE.CardDark
		frostLureButton.TextColor3 = if canLure then PALETTE.PanelDark else PALETTE.TextMuted
	end
end

local function createSectionHeader(parent: Instance, title: string, accent: Color3, layoutOrder: number): ()
	local header = Instance.new("TextLabel")
	header.Name = "Section_" .. title
	header.Size = UDim2.new(1, 0, 0, 26)
	header.BackgroundTransparency = 1
	header.Text = title
	header.TextColor3 = accent
	header.Font = Enum.Font.GothamBold
	header.TextSize = 14
	header.TextXAlignment = Enum.TextXAlignment.Left
	header.LayoutOrder = layoutOrder
	header.Parent = parent
end

local function createEmptyNote(parent: Instance, text: string, layoutOrder: number): ()
	local note = Instance.new("TextLabel")
	note.Size = UDim2.new(1, 0, 0, 30)
	note.BackgroundColor3 = PALETTE.CardDark
	note.BackgroundTransparency = 0.4
	note.TextColor3 = PALETTE.TextMuted
	note.Text = text
	note.Font = Enum.Font.GothamMedium
	note.TextSize = 13
	note.LayoutOrder = layoutOrder
	addCorner(note, 8)
	note.Parent = parent
end

local function createRowCard(
	parent: Instance,
	swatchColor: Color3,
	layoutOrder: number,
	artEntry: ArtAssetConfig.ArtEntry?,
	medallionOpts: { Undiscovered: boolean?, Radiant: boolean? }?,
	rowLayout: BagRowLayout?
): (Frame, TextLabel, TextLabel)
	local effectiveLayout = if rowLayout ~= nil
		then rowLayout
		else UIController.ComputeBagRowLayout(getActiveDrawerWidth(bagDrawer), 1)

	local row = Instance.new("Frame")
	row.Size = UDim2.new(1, 0, 0, effectiveLayout.RowHeight)
	row.BackgroundColor3 = PALETTE.CardDark
	row.BorderSizePixel = 0
	row.LayoutOrder = layoutOrder
	addCorner(row, 10)
	addStroke(row, PALETTE.BorderSoft, 1)
	row.Parent = parent

	local textOffsetX = 24
	local textWidthMargin = math.max(32, effectiveLayout.TextWidthMargin - 34)
	if artEntry ~= nil then
		attachArtMedallion(row, artEntry, {
			SizePx = 42,
			Position = UDim2.fromOffset(8, effectiveLayout.MedallionY),
			Undiscovered = if medallionOpts ~= nil then medallionOpts.Undiscovered else false,
			Radiant = if medallionOpts ~= nil then medallionOpts.Radiant else false,
		})
		textOffsetX = effectiveLayout.TextOffsetX
		textWidthMargin = effectiveLayout.TextWidthMargin
	else
		local swatch = Instance.new("Frame")
		swatch.Size = UDim2.fromOffset(10, 44)
		swatch.Position = UDim2.fromOffset(8, effectiveLayout.MedallionY)
		swatch.BackgroundColor3 = swatchColor
		swatch.BorderSizePixel = 0
		addCorner(swatch, 4)
		swatch.Parent = row
	end

	local title = Instance.new("TextLabel")
	title.Name = "RowTitle"
	title.Size = UDim2.new(1, -textWidthMargin, 0, 24)
	title.Position = UDim2.fromOffset(textOffsetX, 7)
	title.BackgroundTransparency = 1
	title.TextColor3 = PALETTE.TextCream
	title.Font = Enum.Font.GothamBold
	title.TextSize = 14
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.TextTruncate = Enum.TextTruncate.AtEnd
	title.Parent = row

	local subtitle = Instance.new("TextLabel")
	subtitle.Name = "RowSubtitle"
	subtitle.Size = UDim2.new(1, -textWidthMargin, 0, 20)
	subtitle.Position = UDim2.fromOffset(textOffsetX, 33)
	subtitle.BackgroundTransparency = 1
	subtitle.TextColor3 = PALETTE.TextMuted
	subtitle.Font = Enum.Font.GothamMedium
	subtitle.TextSize = 12
	subtitle.TextXAlignment = Enum.TextXAlignment.Left
	subtitle.TextTruncate = Enum.TextTruncate.AtEnd
	subtitle.Parent = row

	return row, title, subtitle
end

local function applyRowButtonLayout(layout: BagRowLayout, primaryBtn: GuiObject, secondaryBtn: GuiObject?): ()
	if secondaryBtn ~= nil then
		primaryBtn.Position = layout.LeftBtnPos
		primaryBtn.Size = layout.LeftBtnSize
		secondaryBtn.Position = layout.RightBtnPos
		secondaryBtn.Size = layout.RightBtnSize
	else
		primaryBtn.Position = layout.SingleBtnPos
		primaryBtn.Size = layout.SingleBtnSize
	end
end

rebuildBagContents = function(preserveFocusAndScroll: boolean?): ()
	local scroll = bagScrollFrame
	if scroll == nil then
		return
	end

	local preserve = preserveFocusAndScroll == true
	local savedCanvasPos = if preserve then scroll.CanvasPosition else Vector2.zero
	local prevCanvasHeight = if preserve then math.max(scroll.AbsoluteCanvasSize.Y, scroll.CanvasSize.Y.Offset, 1) else 0
	local preferredKey: string? = nil
	if preserve then
		local currentSelected = GuiService.SelectedObject
		if currentSelected ~= nil and bagDrawer ~= nil and currentSelected:IsDescendantOf(bagDrawer) then
			local attr = currentSelected:GetAttribute("BagActionKey")
			if typeof(attr) == "string" then
				preferredKey = attr
			end
		end
		if preferredKey == nil then
			preferredKey = lastFocusedBagKey
		end
	end

	bagRestoreToken += 1
	local myToken = bagRestoreToken
	bagRestoreInFlight = true

	-- Keep CanvasSize height and clear selection before destroying rows so Roblox does not
	-- synchronously clamp CanvasPosition or log invalid SelectedObject fallback jumps.
	local currentSelected = GuiService.SelectedObject
	if currentSelected ~= nil and currentSelected:IsDescendantOf(scroll) then
		GuiService.SelectedObject = nil
	end
	if preserve then
		scroll.CanvasSize = UDim2.fromOffset(0, prevCanvasHeight)
	end

	for _, child in ipairs(scroll:GetChildren()) do
		if not child:IsA("UIListLayout") and not child:IsA("UIPadding") then
			child:Destroy()
		end
	end
	activeTimerBindings = {}
	bagButtonsByKey = {}
	upgradeBuyButtons = {}
	feedButtonsBySlot = {}
	frostLureButton = nil
	firstBagSelectable = nil

	local function registerBagButton(actionKey: string, btn: GuiObject): ()
		btn:SetAttribute("BagActionKey", actionKey)
		bagButtonsByKey[actionKey] = btn
		btn.SelectionGained:Connect(function()
			lastFocusedBagKey = actionKey
		end)
		if firstBagSelectable == nil then
			firstBagSelectable = btn
		end
	end

	local dto = latestOwnerState
	if dto == nil then
		createEmptyNote(scroll, "Loading Ranch Bag...", 1)
		lastBagStructureSignature = nil
		syncBagCanvasSize(nil)
		bagRestoreInFlight = false
		applyDrawerVisibility(nil)
		return
	end

	local bagCount, incubatingCount = countBagAndIncome(dto)
	local committed = bagCount + incubatingCount
	if bagCapacityLabel ~= nil then
		bagCapacityLabel.Text = string.format(
			"Bag: %d/%d committed (%d in Incubators)",
			committed,
			dto.BagCap,
			dto.ReservedBagSlots or incubatingCount
		)
	end

	local hatchedList: { Types.CritterItemRecord } = {}
	local podList: { Types.CritterItemRecord } = {}
	local incubatingList: { Types.CritterItemRecord } = {}
	local inPenList: { Types.CritterItemRecord } = {}

	for _, item in pairs(dto.Items) do
		if item.State == "HatchedInBag" then
			table.insert(hatchedList, item)
		elseif item.State == "PodInBag" then
			table.insert(podList, item)
		elseif item.State == "Incubating" then
			table.insert(incubatingList, item)
		elseif item.State == "InPen" then
			table.insert(inPenList, item)
		end
	end

	local function sortItems(list: { Types.CritterItemRecord }): ()
		table.sort(list, function(a: Types.CritterItemRecord, b: Types.CritterItemRecord): boolean
			local defA = CritterConfig.ById[a.SpeciesId]
			local defB = CritterConfig.ById[b.SpeciesId]
			if defA.CoinsPerSecond ~= defB.CoinsPerSecond then
				return defA.CoinsPerSecond > defB.CoinsPerSecond
			end
			if a.Variant ~= b.Variant then
				return a.Variant == "Radiant"
			end
			if a.CreatedAt ~= b.CreatedAt then
				return a.CreatedAt < b.CreatedAt
			end
			return a.UID < b.UID
		end)
	end

	sortItems(hatchedList)
	sortItems(podList)
	sortItems(incubatingList)
	sortItems(inPenList)

	local activeBagWidth = getActiveDrawerWidth(bagDrawer)
	local oneActionLayout = UIController.ComputeBagRowLayout(activeBagWidth, 1)
	local twoActionLayout = UIController.ComputeBagRowLayout(activeBagWidth, 2)
	lastBagDrawerNarrow = oneActionLayout.Stacked

	local order = 1
	local nowClock = workspace:GetServerTimeNow()

	-- 1. Hatched Critters (Keep vs. Sell)
	createSectionHeader(scroll, string.format("Hatched Critters — Keep vs. Sell (%d)", #hatchedList), PALETTE.MeadowMint, order)
	order += 1
	if #hatchedList == 0 then
		createEmptyNote(scroll, "No hatched critters in your Bag. Hatch a Star-Pod first!", order)
		order += 1
	else
		for _, item in ipairs(hatchedList) do
			local def = CritterConfig.ById[item.SpeciesId]
			local row, title, subtitle = createRowCard(scroll, def.BodyColor, order, ArtAssetConfig.GetSpeciesArt(item.SpeciesId), {
				Radiant = item.Variant == "Radiant",
			}, twoActionLayout)
			order += 1

			local variantTag = if item.Variant == "Radiant" then " [RADIANT]" else ""
			local fedTag = if (item.FeedLevel or 0) >= 1 then " ★" else ""
			local effRate = EconomyMath.GetCritterCoinsPerSecond(item.SpeciesId, item.Variant, item.FeedLevel)
			local effSell = EconomyMath.GetCritterSellPrice(item.SpeciesId, item.Variant, item.FeedLevel)
			title.Text = def.DisplayName .. variantTag .. fedTag
			subtitle.Text = string.format("Keep: +%d Coins/s  |  Sell: +%d Coins", effRate, effSell)

			local placeBtn = makeTextButton(row, "PlaceBtn", "Place", PALETTE.MeadowMint, PALETTE.PanelDark, UDim2.fromOffset(72, 44), 13)
			registerBagButton("Place:" .. item.UID, placeBtn)
			placeBtn.Activated:Connect(function()
				local currentDto = latestOwnerState
				if currentDto == nil then
					return
				end
				local freePen = findEmptyUnlockedPen(currentDto)
				if freePen == nil then
					SoundController.Play("Error")
					UIController.ShowToast("All unlocked Pen slots are full! Buy Slot #2 or Sell extras.", "Warn")
					return
				end
				local okRange = isWithinStationRange("Pen", freePen)
				if not okRange then
					SoundController.Play("Error")
					UIController.ShowToast("Walk closer to your open Pen Slot (" .. freePen .. ") to place!", "Warn")
					return
				end
				SoundController.Play("Click")
				if plotActionRemote ~= nil then
					plotActionRemote:FireServer("PlaceInPen", freePen, item.UID)
				end
			end)

			local isArmed = pendingSellConfirmUID == item.UID and os.clock() <= pendingSellConfirmExpiresAt
			local sellText = if isArmed then "Confirm Sell?" else string.format("Sell +%d", effSell)
			local sellBg = if isArmed then PALETTE.DangerRed else PALETTE.StarlightGold
			local sellFg = if isArmed then PALETTE.TextCream else PALETTE.PanelDark
			local sellBtn = makeTextButton(row, "SellBtn", sellText, sellBg, sellFg, UDim2.fromOffset(84, 44), 12)
			applyRowButtonLayout(twoActionLayout, placeBtn, sellBtn)
			registerBagButton("Sell:" .. item.UID, sellBtn)
			sellBtn.Activated:Connect(function()
				local okRange = isWithinStationRange("SellStand", "SellStand")
				if not okRange then
					SoundController.Play("Error")
					UIController.ShowToast("Walk closer to your Ranch Gate Sell Stand to sell!", "Warn")
					return
				end
				if pendingSellConfirmUID == item.UID and os.clock() <= pendingSellConfirmExpiresAt then
					pendingSellConfirmUID = nil
					pendingSellConfirmExpiresAt = 0
					SoundController.Play("Click")
					if plotActionRemote ~= nil then
						plotActionRemote:FireServer("SellCritter", item.UID)
					end
				else
					pendingSellConfirmUID = item.UID
					pendingSellConfirmExpiresAt = os.clock() + 3.0
					lastFocusedBagKey = "Sell:" .. item.UID
					SoundController.Play("Click")
					rebuildBagContents(true)
					task.delay(3.1, function()
						if pendingSellConfirmUID == item.UID and os.clock() > pendingSellConfirmExpiresAt then
							pendingSellConfirmUID = nil
							if bagOpen then
								rebuildBagContents(true)
							end
						end
					end)
				end
			end)
		end
	end

	-- 2. Star-Pods in Bag
	createSectionHeader(scroll, string.format("Star-Pods in Bag (%d)", #podList), PALETTE.OrbitalCyan, order)
	order += 1
	if #podList == 0 then
		createEmptyNote(scroll, "No Star-Pods in Bag. Rescue Meteors in Central Crater!", order)
		order += 1
	else
		for _, item in ipairs(podList) do
			local def = CritterConfig.ById[item.SpeciesId]
			local row, title, subtitle = createRowCard(scroll, def.AccentColor, order, ArtAssetConfig.GetSpeciesArt(item.SpeciesId), {
				Radiant = item.Variant == "Radiant",
			}, oneActionLayout)
			order += 1

			title.Text = def.DisplayName .. " Pod"
			subtitle.Text = string.format("Hatch: %ds  |  Earns +%d Coins/s", def.HatchSeconds, def.CoinsPerSecond)

			local incBtn = makeTextButton(row, "IncubateBtn", "Incubate", PALETTE.OrbitalCyan, PALETTE.PanelDark, UDim2.fromOffset(100, 44), 14)
			applyRowButtonLayout(oneActionLayout, incBtn, nil)
			registerBagButton("Incubate:" .. item.UID, incBtn)
			incBtn.Activated:Connect(function()
				local currentDto = latestOwnerState
				if currentDto == nil then
					return
				end
				local freeInc = findEmptyUnlockedIncubator(currentDto)
				if freeInc == nil then
					SoundController.Play("Error")
					UIController.ShowToast("All unlocked Incubator pads are busy!", "Warn")
					return
				end
				local okRange = isWithinStationRange("Incubator", freeInc)
				if not okRange then
					SoundController.Play("Error")
					UIController.ShowToast("Walk closer to " .. freeInc .. " to incubate this Pod!", "Warn")
					return
				end
				SoundController.Play("Click")
				if plotActionRemote ~= nil then
					plotActionRemote:FireServer("StartIncubate", freeInc, item.UID)
				end
			end)
		end
	end

	-- 3. Active Incubators
	createSectionHeader(scroll, string.format("Active Incubators (%d)", #incubatingList), PALETTE.StarlightGold, order)
	order += 1
	if #incubatingList == 0 then
		createEmptyNote(scroll, "Incubator pads are empty right now.", order)
		order += 1
	else
		for _, item in ipairs(incubatingList) do
			local def = CritterConfig.ById[item.SpeciesId]
			local slotId = item.AssignedSlot or "Incubator_1"
			local maturesAt = item.MaturesAt or nowClock
			local remaining = maturesAt - nowClock
			local mature = remaining <= 0

			local row, title, subtitle = createRowCard(
				scroll,
				if mature then PALETTE.StarlightGold else PALETTE.OrbitalCyan,
				order,
				ArtAssetConfig.GetSpeciesArt(item.SpeciesId),
				{ Radiant = item.Variant == "Radiant" },
				oneActionLayout
			)
			order += 1

			title.Text = string.format("%s — %s Pod", slotId, def.DisplayName)
			subtitle.Text = if mature then "READY TO HATCH!" else string.format("Hatching in %s", FormatUtil.FormatTimer(remaining))

			table.insert(activeTimerBindings, {
				Label = subtitle,
				MaturesAt = maturesAt,
				DisplayName = def.DisplayName,
				WasMature = mature,
			})

			local hatchBtn = makeTextButton(
				row,
				"HatchBtn",
				if mature then "Hatch!" else "Wait...",
				if mature then PALETTE.StarlightGold else PALETTE.CardDark,
				if mature then PALETTE.PanelDark else PALETTE.TextMuted,
				UDim2.fromOffset(100, 44),
				14
			)
			applyRowButtonLayout(oneActionLayout, hatchBtn, nil)
			registerBagButton("Hatch:" .. slotId, hatchBtn)
			hatchBtn.Activated:Connect(function()
				if workspace:GetServerTimeNow() < maturesAt then
					SoundController.Play("Error")
					UIController.ShowToast("Still incubating! Wait until the timer finishes.", "Info")
					return
				end
				local okRange = isWithinStationRange("Incubator", slotId)
				if not okRange then
					SoundController.Play("Error")
					UIController.ShowToast("Walk closer to " .. slotId .. " to hatch your Critter!", "Warn")
					return
				end
				SoundController.Play("Click")
				if plotActionRemote ~= nil then
					plotActionRemote:FireServer("Hatch", slotId)
				end
			end)
		end
	end

	-- 4. Habitat Pen Critters (Protected — NO Sell Button)
	createSectionHeader(scroll, string.format("Habitat Pen Critters — Protected (%d)", #inPenList), PALETTE.StarlightGold, order)
	order += 1
	if #inPenList == 0 then
		createEmptyNote(scroll, "Your Habitat Pen is empty. Place a hatched Critter to earn Coins/s!", order)
		order += 1
	else
		for _, item in ipairs(inPenList) do
			local def = CritterConfig.ById[item.SpeciesId]
			local slotId = item.AssignedSlot or "Pen_1"
			local row, title, subtitle = createRowCard(scroll, def.BodyColor, order, ArtAssetConfig.GetSpeciesArt(item.SpeciesId), {
				Radiant = item.Variant == "Radiant",
			}, twoActionLayout)
			order += 1

			local variantTag = if item.Variant == "Radiant" then " [RADIANT]" else ""
			local feedLevel = item.FeedLevel or 0
			local isFed = feedLevel >= Constants.MAX_CRITTER_FEED_LEVEL
			local effRate = EconomyMath.GetCritterCoinsPerSecond(item.SpeciesId, item.Variant, item.FeedLevel)
			title.Text = string.format("%s — %s%s%s", slotId, def.DisplayName, variantTag, if isFed then " ★" else "")
			subtitle.Text = string.format(
				"In Pen (Safe)  |  +%d Coins/s%s",
				effRate,
				if isFed then " (Star-Fed!)" else ""
			)

			local leftPenBtn: TextButton
			if isFed then
				local fedTagBtn = makeTextButton(row, "FedTag", "Fed ★", PALETTE.PanelDark, PALETTE.StarlightGold, UDim2.fromOffset(84, 44), 13)
				fedTagBtn.AutoButtonColor = false
				fedTagBtn.Selectable = false
				leftPenBtn = fedTagBtn
			else
				local canFeed = dto.Coins >= Constants.CRITTER_FEED_COST
				local feedBtn = makeTextButton(
					row,
					"FeedBtn",
					string.format("Feed (%d)", Constants.CRITTER_FEED_COST),
					if canFeed then PALETTE.MeadowMint else PALETTE.CardDark,
					if canFeed then PALETTE.PanelDark else PALETTE.TextMuted,
					UDim2.fromOffset(84, 44),
					12
				)
				feedButtonsBySlot[slotId] = feedBtn
				registerBagButton("Feed:" .. slotId, feedBtn)
				leftPenBtn = feedBtn
				feedBtn.Activated:Connect(function()
					local currentDto = latestOwnerState
					if currentDto == nil then
						return
					end
					if currentDto.Coins < Constants.CRITTER_FEED_COST then
						SoundController.Play("Error")
						UIController.ShowToast(
							string.format(
								"Need %d Coins to Feed your Critter (+%d Coins/s)!",
								Constants.CRITTER_FEED_COST,
								Constants.CRITTER_FEED_BONUS_COINS_PER_SEC
							),
							"Warn"
						)
						return
					end
					local okRange = isWithinStationRange("Pen", slotId)
					if not okRange then
						SoundController.Play("Error")
						UIController.ShowToast("Walk closer to " .. slotId .. " to Feed this Critter!", "Warn")
						return
					end
					SoundController.Play("Click")
					if plotActionRemote ~= nil then
						plotActionRemote:FireServer("FeedCritter", slotId)
					end
				end)
			end

			local pickUpBtn = makeTextButton(row, "PickUpBtn", "Pick Up", PALETTE.CardDark, PALETTE.TextCream, UDim2.fromOffset(76, 44), 13)
			addStroke(pickUpBtn, PALETTE.OrbitalCyan, 1)
			applyRowButtonLayout(twoActionLayout, leftPenBtn, pickUpBtn)
			registerBagButton("PickUp:" .. slotId, pickUpBtn)
			pickUpBtn.Activated:Connect(function()
				local currentDto = latestOwnerState
				if currentDto == nil then
					return
				end
				local curBagCount, curIncCount = countBagAndIncome(currentDto)
				if (curBagCount + curIncCount) >= currentDto.BagCap then
					SoundController.Play("Error")
					UIController.ShowToast("Bag Full! Sell a hatched critter before picking up.", "Warn")
					return
				end
				local okRange = isWithinStationRange("Pen", slotId)
				if not okRange then
					SoundController.Play("Error")
					UIController.ShowToast("Walk closer to " .. slotId .. " to pick up this Critter!", "Warn")
					return
				end
				SoundController.Play("Click")
				if plotActionRemote ~= nil then
					plotActionRemote:FireServer("RemoveFromPen", slotId)
				end
			end)
		end
	end

	-- 5. Visible Ranch Upgrades
	createSectionHeader(scroll, "Ranch Upgrades", PALETTE.OrbitalCyan, order)
	order += 1
	for _, upgradeId in ipairs(UpgradeConfig.OrderedIds) do
		local def = UpgradeConfig.ById[upgradeId]
		local owned = dto.Upgrades[upgradeId] == true
		local prereqId = def.RequiresUpgradeId
		local prereqMet = true
		local prereqDef: Types.UpgradeDefinition? = nil
		if prereqId ~= nil then
			prereqMet = dto.Upgrades[prereqId] == true
			prereqDef = UpgradeConfig.ById[prereqId]
		end

		local unownedAccent = if upgradeId == "FrostCracker" or upgradeId == "BagCap_20"
			then PALETTE.OrbitalCyan
			elseif def.SlotCategory == "Tool" then PALETTE.AstralViolet
			elseif upgradeId == "PenSlot_4" or upgradeId == "PenSlot_5" then PALETTE.StarlightGold
			else PALETTE.MeadowMint
		local row, title, subtitle = createRowCard(
			scroll,
			if owned then PALETTE.OrbitalCyan elseif prereqMet then unownedAccent else PALETTE.BorderSoft,
			order,
			ArtAssetConfig.GetUpgradeArt(upgradeId),
			nil,
			oneActionLayout
		)
		order += 1

		title.Text = def.DisplayName
		if not owned and not prereqMet and prereqDef ~= nil then
			subtitle.Text = string.format("%s (%s Coins  |  Needs %s)", def.Description, FormatUtil.FormatCoins(def.Cost), prereqDef.DisplayName)
		else
			subtitle.Text = string.format("%s (%s Coins)", def.Description, FormatUtil.FormatCoins(def.Cost))
		end

		if owned then
			local ownedBtn = makeTextButton(row, "OwnedTag", "Owned", PALETTE.PanelDark, PALETTE.OrbitalCyan, UDim2.fromOffset(100, 44), 14)
			applyRowButtonLayout(oneActionLayout, ownedBtn, nil)
			ownedBtn.AutoButtonColor = false
			ownedBtn.Selectable = false
		elseif not prereqMet then
			local lockedBtn = makeTextButton(row, "LockedTag", "Locked", PALETTE.PanelDark, PALETTE.TextMuted, UDim2.fromOffset(100, 44), 13)
			applyRowButtonLayout(oneActionLayout, lockedBtn, nil)
			lockedBtn.AutoButtonColor = false
			lockedBtn.Selectable = false
		else
			local canAfford = dto.Coins >= def.Cost
			local buyBtn = makeTextButton(
				row,
				"BuyBtn",
				string.format("Buy (%s)", FormatUtil.FormatCoins(def.Cost)),
				if canAfford then PALETTE.MeadowMint else PALETTE.CardDark,
				if canAfford then PALETTE.PanelDark else PALETTE.TextMuted,
				UDim2.fromOffset(100, 44),
				13
			)
			applyRowButtonLayout(oneActionLayout, buyBtn, nil)
			upgradeBuyButtons[upgradeId] = buyBtn
			registerBagButton("Buy:" .. upgradeId, buyBtn)
			buyBtn.Activated:Connect(function()
				if pendingUpgradeBuy then
					return
				end
				local currentDto = latestOwnerState
				if currentDto == nil then
					return
				end
				if currentDto.Coins < def.Cost then
					SoundController.Play("Error")
					UIController.ShowToast(string.format("Need %s Coins for %s!", FormatUtil.FormatCoins(def.Cost), def.DisplayName), "Warn")
					return
				end
				local okRange = isWithinStationRange("UpgradePad", upgradeId)
				if not okRange then
					SoundController.Play("Error")
					if def.StationZone == "Hub" then
						UIController.ShowToast("Walk to the Hub Tool Workbench for " .. def.DisplayName .. "!", "Warn")
					else
						UIController.ShowToast("Walk closer to the " .. def.DisplayName .. " Upgrade Pad!", "Warn")
					end
					return
				end
				pendingUpgradeBuy = true
				SoundController.Play("Click")
				task.spawn(function()
					local fn = buyUpgradeRemote
					if fn ~= nil then
						local okCall, res = pcall(function()
							return fn:InvokeServer(upgradeId)
						end)
						if not okCall or typeof(res) ~= "table" or not res.Ok then
							SoundController.Play("Error")
							local reason = if typeof(res) == "table" and res.Reason then tostring(res.Reason) else "Failed"
							UIController.ShowToast("Upgrade failed: " .. reason, "Warn")
						end
					end
					pendingUpgradeBuy = false
				end)
			end)
		end
	end

	-- 5B. Crater Lures (Frost Cracker required)
	createSectionHeader(scroll, "Crater Lures", PALETTE.OrbitalCyan, order)
	order += 1
	do
		local hasFrostTool = dto.Upgrades["FrostCracker"] == true
		local lureRow, lureTitle, lureSubtitle = createRowCard(
			scroll,
			if hasFrostTool then PALETTE.OrbitalCyan else PALETTE.BorderSoft,
			order,
			ArtAssetConfig.GetUpgradeArt("FrostLure"),
			nil,
			oneActionLayout
		)
		order += 1
		lureTitle.Text = "Frost Lure Beacon"
		lureSubtitle.Text = string.format(
			"Summons your own Frost Meteor on the Ridge (%d Coins — requires Frost Cracker)",
			Constants.FROST_LURE_COST
		)

		if not hasFrostTool then
			local lockedTag = makeTextButton(lureRow, "LockedTag", "Locked", PALETTE.PanelDark, PALETTE.TextMuted, UDim2.fromOffset(100, 44), 13)
			applyRowButtonLayout(oneActionLayout, lockedTag, nil)
			lockedTag.AutoButtonColor = false
			lockedTag.Selectable = false
		else
			local canAffordLure = dto.Coins >= Constants.FROST_LURE_COST
			local lureBtn = makeTextButton(
				lureRow,
				"LureBtn",
				string.format("Summon (%d)", Constants.FROST_LURE_COST),
				if canAffordLure then PALETTE.MeadowMint else PALETTE.CardDark,
				if canAffordLure then PALETTE.PanelDark else PALETTE.TextMuted,
				UDim2.fromOffset(100, 44),
				12
			)
			applyRowButtonLayout(oneActionLayout, lureBtn, nil)
			frostLureButton = lureBtn
			registerBagButton("Lure:Frost", lureBtn)
			lureBtn.Activated:Connect(function()
				local currentDto = latestOwnerState
				if currentDto == nil then
					return
				end
				if currentDto.Upgrades["FrostCracker"] ~= true then
					SoundController.Play("Error")
					UIController.ShowToast(
						string.format("Unlock Frost Cracker (%d Coins) before using a Frost Lure!", UpgradeConfig.ById.FrostCracker.Cost),
						"Warn"
					)
					return
				end
				local curBagCount, curIncCount = countBagAndIncome(currentDto)
				if (curBagCount + curIncCount) >= currentDto.BagCap then
					SoundController.Play("Error")
					UIController.ShowToast("Bag full! Sell a critter before using a Frost Lure.", "Warn")
					return
				end
				if currentDto.Coins < Constants.FROST_LURE_COST then
					SoundController.Play("Error")
					UIController.ShowToast(string.format("Need %d Coins to summon a Frost Meteor!", Constants.FROST_LURE_COST), "Warn")
					return
				end
				local okRange = isWithinStationRange("LureStand", "LureStand")
				if not okRange then
					SoundController.Play("Error")
					UIController.ShowToast("Walk to the Frost Lure Kiosk in the Observatory Hub!", "Warn")
					return
				end
				SoundController.Play("Click")
				if plotActionRemote ~= nil then
					plotActionRemote:FireServer("UseFrostLure", "LureStand")
				end
			end)
		end
	end

	-- 6. Cosmic Field Guide
	local discoveredCount = 0
	for _, speciesId in ipairs(CritterConfig.OrderedIds) do
		if dto.DiscoveredSpecies[speciesId] == true then
			discoveredCount += 1
		end
	end
	createSectionHeader(
		scroll,
		string.format("Field Guide (Discovered: %d / %d)", discoveredCount, #CritterConfig.OrderedIds),
		PALETTE.StarlightGold,
		order
	)
	order += 1

	for _, speciesId in ipairs(CritterConfig.OrderedIds) do
		local def = CritterConfig.ById[speciesId]
		local discovered = dto.DiscoveredSpecies[speciesId] == true
		local row, title, subtitle = createRowCard(
			scroll,
			if discovered then def.BodyColor else PALETTE.BorderSoft,
			order,
			ArtAssetConfig.GetSpeciesArt(speciesId),
			{ Undiscovered = not discovered },
			oneActionLayout
		)
		order += 1

		if discovered then
			title.Text = string.format("%s [%s]", def.DisplayName, def.Rarity)
			subtitle.Text = string.format(
				"+%d Coins/s  |  Sell %d  |  Hatch %ds",
				def.CoinsPerSecond,
				def.SellPrice,
				def.HatchSeconds
			)
			local foundTag = makeTextButton(row, "FoundTag", "Found", PALETTE.PanelDark, PALETTE.MeadowMint, UDim2.fromOffset(100, 44), 13)
			applyRowButtonLayout(oneActionLayout, foundTag, nil)
			foundTag.AutoButtonColor = false
			foundTag.Selectable = false
		else
			title.Text = string.format("??? [%s]", def.Rarity)
			subtitle.Text = def.FieldClue
			local unknownTag = makeTextButton(row, "UnknownTag", "???", PALETTE.PanelDark, PALETTE.TextMuted, UDim2.fromOffset(100, 44), 13)
			applyRowButtonLayout(oneActionLayout, unknownTag, nil)
			unknownTag.AutoButtonColor = false
			unknownTag.Selectable = false
		end
	end

	bagRebuildCount += 1
	lastBagStructureSignature = UIController.ComputeBagStructureSignature(dto, pendingSellConfirmUID)

	if bagDrawer ~= nil then
		bagDrawer.Visible = bagOpen
	end
	if guideDrawer ~= nil then
		guideDrawer.Visible = guideOpen
	end
	if settingsDrawer ~= nil then
		settingsDrawer.Visible = settingsOpen
	end

	task.spawn(function()
		RunService.RenderStepped:Wait()
		if myToken ~= bagRestoreToken then
			return
		end
		syncBagCanvasSize(nil)
		if bagScrollLayout ~= nil and bagScrollLayout.AbsoluteContentSize.Y == 0 and #scroll:GetChildren() > 1 then
			RunService.RenderStepped:Wait()
			if myToken ~= bagRestoreToken then
				return
			end
			syncBagCanvasSize(nil)
		end

		if not bagOpen then
			bagRestoreInFlight = false
			return
		end

		local maxScrollY = getMaxBagScrollY()
		if preserve then
			scroll.CanvasPosition = Vector2.new(savedCanvasPos.X, math.clamp(savedCanvasPos.Y, 0, maxScrollY))
		else
			scroll.CanvasPosition = Vector2.zero
		end

		if currentInputMode == "Gamepad" then
			local target = resolveBagSelectionTarget(if preserve then preferredKey else lastFocusedBagKey)
			safeSetSelectedObject(target)
			if preserve and target ~= nil then
				local winTop = scroll.AbsolutePosition.Y
				local winBottom = winTop + scroll.AbsoluteWindowSize.Y
				local targetTop = target.AbsolutePosition.Y
				local targetBottom = targetTop + target.AbsoluteSize.Y
				if targetTop >= winTop - 2 and targetBottom <= winBottom + 2 then
					scroll.CanvasPosition = Vector2.new(savedCanvasPos.X, math.clamp(savedCanvasPos.Y, 0, maxScrollY))
				end
			end
		end

		if myToken == bagRestoreToken then
			bagRestoreInFlight = false
		end
	end)
end

local function getTraitBadgeForSpecies(speciesId: Types.SpeciesId): string
	local traits: { string } = {}
	for _, traitId in ipairs(MeteorConfig.OrderedIds) do
		local tDef = MeteorConfig.ById[traitId]
		if tDef ~= nil and (tDef.DropWeights[speciesId] or 0) > 0 then
			table.insert(traits, tDef.IconText)
		end
	end
	if #traits == 0 then
		return "[CRATER]"
	end
	return "[" .. table.concat(traits, " / ") .. "]"
end

local function syncGuideCanvasSize(minHeight: number?): ()
	syncScrollCanvasSize(guideScrollFrame, guideScrollLayout, minHeight)
end

local function getMaxGuideScrollY(): number
	return getMaxScrollY(guideScrollFrame, guideScrollLayout)
end

rebuildFieldGuideContents = function(preserveFocusAndScroll: boolean?): ()
	local scroll = guideScrollFrame
	if scroll == nil then
		return
	end

	local preserve = preserveFocusAndScroll == true
	local savedCanvasPos = if preserve then scroll.CanvasPosition else Vector2.zero
	local prevCanvasHeight = if preserve then math.max(scroll.AbsoluteCanvasSize.Y, scroll.CanvasSize.Y.Offset, 1) else 0
	local preferredKey: string? = nil
	if preserve then
		local currentSelected = GuiService.SelectedObject
		if currentSelected ~= nil and guideDrawer ~= nil and currentSelected:IsDescendantOf(guideDrawer) then
			local attr = currentSelected:GetAttribute("GuideActionKey")
			if typeof(attr) == "string" then
				preferredKey = attr
			end
		end
		if preferredKey == nil then
			preferredKey = lastFocusedGuideKey
		end
	end

	guideRestoreToken += 1
	local myToken = guideRestoreToken
	guideRestoreInFlight = true

	local currentSelected = GuiService.SelectedObject
	if currentSelected ~= nil and currentSelected:IsDescendantOf(scroll) then
		GuiService.SelectedObject = nil
	end
	if preserve then
		scroll.CanvasSize = UDim2.fromOffset(0, prevCanvasHeight)
	end

	for _, child in ipairs(scroll:GetChildren()) do
		if not child:IsA("UIListLayout") and not child:IsA("UIPadding") then
			child:Destroy()
		end
	end
	guideButtonsByKey = {}
	firstGuideSelectable = nil

	local function registerGuideButton(actionKey: string, btn: GuiObject): ()
		btn:SetAttribute("GuideActionKey", actionKey)
		guideButtonsByKey[actionKey] = btn
		btn.SelectionGained:Connect(function()
			lastFocusedGuideKey = actionKey
		end)
		if firstGuideSelectable == nil then
			firstGuideSelectable = btn
		end
	end

	local dto = latestOwnerState
	if dto == nil then
		createEmptyNote(scroll, "Loading Cosmic Field Guide...", 1)
		lastGuideStructureSignature = nil
		syncGuideCanvasSize(nil)
		guideRestoreInFlight = false
		applyDrawerVisibility(nil, nil)
		return
	end

	local radiantBySpecies: { [Types.SpeciesId]: boolean } = {}
	for _, item in pairs(dto.Items) do
		if item.Variant == "Radiant" then
			radiantBySpecies[item.SpeciesId] = true
		end
	end

	local discoveredCount = 0
	for _, speciesId in ipairs(CritterConfig.OrderedIds) do
		if dto.DiscoveredSpecies[speciesId] == true then
			discoveredCount += 1
		end
	end
	local totalSpecies = #CritterConfig.OrderedIds

	if guideProgressLabel ~= nil then
		guideProgressLabel.Text = string.format(
			"Discovered: %d / %d  •  Cosmetic Checklist (No Stat Bonuses)",
			discoveredCount,
			totalSpecies
		)
	end
	if guideProgressFill ~= nil then
		local ratio = if totalSpecies > 0 then math.clamp(discoveredCount / totalSpecies, 0, 1) else 0
		guideProgressFill.Size = UDim2.fromScale(ratio, 1)
	end

	local isNarrowGuide = getActiveDrawerWidth(guideDrawer) < NARROW_BAG_DRAWER_MAX_WIDTH
	lastGuideDrawerNarrow = isNarrowGuide

	local order = 1
	for _, speciesId in ipairs(CritterConfig.OrderedIds) do
		local def = CritterConfig.ById[speciesId]
		local discovered = dto.DiscoveredSpecies[speciesId] == true
		local hasRadiant = radiantBySpecies[speciesId] == true
		local traitBadge = getTraitBadgeForSpecies(speciesId)

		local card = Instance.new("TextButton")
		card.Name = "GuideCard_" .. speciesId
		card.Size = UDim2.new(1, 0, 0, 82)
		card.BackgroundColor3 = PALETTE.CardDark
		card.BorderSizePixel = 0
		card.Text = ""
		card.AutoButtonColor = false
		card.Selectable = true
		card.LayoutOrder = order
		order += 1
		addCorner(card, 10)
		addStroke(card, if discovered then def.BodyColor else PALETTE.BorderSoft, if hasRadiant then 1.8 else 1.2)
		card.Parent = scroll
		registerGuideButton("Species:" .. speciesId, card)

		attachArtMedallion(card, ArtAssetConfig.GetSpeciesArt(speciesId), {
			SizePx = 48,
			Position = UDim2.new(0, 10, 0.5, -24),
			Undiscovered = not discovered,
			Radiant = hasRadiant,
		})

		local title = Instance.new("TextLabel")
		title.Size = UDim2.new(1, if isNarrowGuide then -142 else -164, 0, 22)
		title.Position = UDim2.fromOffset(68, 8)
		title.BackgroundTransparency = 1
		title.Font = Enum.Font.GothamBold
		title.TextSize = 14
		title.TextXAlignment = Enum.TextXAlignment.Left
		title.TextTruncate = Enum.TextTruncate.AtEnd
		title.TextColor3 = if discovered then PALETTE.TextCream else PALETTE.TextMuted
		title.Text = if discovered
			then (string.format("%s [%s]%s", def.DisplayName, def.Rarity, if hasRadiant then "  ★ Radiant" else ""))
			else string.format("??? [%s]", def.Rarity)
		title.Parent = card

		local details = Instance.new("TextLabel")
		details.Size = UDim2.new(1, if isNarrowGuide then -76 else -164, 0, 18)
		details.Position = UDim2.fromOffset(68, 32)
		details.BackgroundTransparency = 1
		details.Font = Enum.Font.GothamMedium
		details.TextSize = 12
		details.TextXAlignment = Enum.TextXAlignment.Left
		details.TextTruncate = Enum.TextTruncate.AtEnd
		details.TextColor3 = if discovered then PALETTE.MeadowMint else PALETTE.OrbitalCyan
		details.Text = if discovered
			then string.format("+%d/s  |  Sell %d  |  %ds  |  %s", def.CoinsPerSecond, def.SellPrice, def.HatchSeconds, traitBadge)
			else ("Clue: " .. def.FieldClue)
		details.Parent = card

		local subInfo = Instance.new("TextLabel")
		subInfo.Size = UDim2.new(1, if isNarrowGuide then -76 else -164, 0, 18)
		subInfo.Position = UDim2.fromOffset(68, 54)
		subInfo.BackgroundTransparency = 1
		subInfo.Font = Enum.Font.GothamMedium
		subInfo.TextSize = 11
		subInfo.TextXAlignment = Enum.TextXAlignment.Left
		subInfo.TextTruncate = Enum.TextTruncate.AtEnd
		subInfo.TextColor3 = PALETTE.TextMuted
		subInfo.Text = if discovered then def.Description else ("Source: " .. traitBadge .. " Meteors")
		subInfo.Parent = card

		local badge = Instance.new("TextLabel")
		badge.Size = if isNarrowGuide then UDim2.fromOffset(60, 22) else UDim2.fromOffset(82, 34)
		badge.Position = if isNarrowGuide then UDim2.new(1, -68, 0, 8) else UDim2.new(1, -92, 0.5, -17)
		badge.BackgroundColor3 = PALETTE.PanelDark
		badge.TextColor3 = if discovered then PALETTE.MeadowMint else PALETTE.TextMuted
		badge.Font = Enum.Font.GothamBold
		badge.TextSize = if isNarrowGuide then 11 else 12
		badge.Text = if discovered then "Found" else "Locked"
		addCorner(badge, 8)
		badge.Parent = card

		card.Activated:Connect(function()
			SoundController.Play("Click")
			if discovered then
				UIController.ShowToast(
					string.format("%s: %s%s", def.DisplayName, def.Description, if hasRadiant then " (Radiant seen!)" else ""),
					"Info"
				)
			else
				UIController.ShowToast(string.format("Clue (%s): %s %s", def.Rarity, def.FieldClue, traitBadge), "Info")
			end
		end)
	end

	createEmptyNote(scroll, "Radiant Variant (10% hatch): Purely cosmetic gold halo & sparkles — zero Coin/Sell multiplier.", order)

	guideRebuildCount += 1
	lastGuideStructureSignature = UIController.ComputeGuideStructureSignature(dto)

	if bagDrawer ~= nil then
		bagDrawer.Visible = bagOpen
	end
	if guideDrawer ~= nil then
		guideDrawer.Visible = guideOpen
	end
	if settingsDrawer ~= nil then
		settingsDrawer.Visible = settingsOpen
	end

	task.spawn(function()
		RunService.RenderStepped:Wait()
		if myToken ~= guideRestoreToken then
			return
		end
		syncGuideCanvasSize(nil)
		if guideScrollLayout ~= nil and guideScrollLayout.AbsoluteContentSize.Y == 0 and #scroll:GetChildren() > 1 then
			RunService.RenderStepped:Wait()
			if myToken ~= guideRestoreToken then
				return
			end
			syncGuideCanvasSize(nil)
		end

		if not guideOpen then
			guideRestoreInFlight = false
			return
		end

		local maxScrollY = getMaxGuideScrollY()
		if preserve then
			scroll.CanvasPosition = Vector2.new(savedCanvasPos.X, math.clamp(savedCanvasPos.Y, 0, maxScrollY))
		else
			scroll.CanvasPosition = Vector2.zero
		end

		if currentInputMode == "Gamepad" then
			local target = resolveGuideSelectionTarget(if preserve then preferredKey else lastFocusedGuideKey)
			safeSetSelectedObject(target)
			if preserve and target ~= nil then
				local winTop = scroll.AbsolutePosition.Y
				local winBottom = winTop + scroll.AbsoluteWindowSize.Y
				local targetTop = target.AbsolutePosition.Y
				local targetBottom = targetTop + target.AbsoluteSize.Y
				if targetTop >= winTop - 2 and targetBottom <= winBottom + 2 then
					scroll.CanvasPosition = Vector2.new(savedCanvasPos.X, math.clamp(savedCanvasPos.Y, 0, maxScrollY))
				end
			end
		end

		if myToken == guideRestoreToken then
			guideRestoreInFlight = false
		end
	end)
end

local function refreshAllHUD(dto: Types.OwnerStateDTO): ()
	local bagCount, incubatingCount, _, totalRate = countBagAndIncome(dto)
	local committed = bagCount + incubatingCount
	local isNarrow = hudGui ~= nil and hudGui.AbsoluteSize.X > 0 and hudGui.AbsoluteSize.X < 440

	if coinsLabel ~= nil then
		coinsLabel.Text = if isNarrow then FormatUtil.FormatCoins(dto.Coins) else (FormatUtil.FormatCoins(dto.Coins) .. " Coins")
	end
	if rateLabel ~= nil then
		rateLabel.Text = if isNarrow then string.format("+%d/s", totalRate) else FormatUtil.FormatRate(totalRate)
	end
	if bagLabel ~= nil then
		if isNarrow then
			bagLabel.Text = string.format("%d/%d", committed, dto.BagCap)
		elseif incubatingCount > 0 then
			bagLabel.Text = string.format("Bag: %d/%d (+%d Inc)", committed, dto.BagCap, incubatingCount)
		else
			bagLabel.Text = string.format("Bag: %d/%d", committed, dto.BagCap)
		end
		bagLabel.TextColor3 = if committed >= dto.BagCap then PALETTE.StarlightGold else PALETTE.TextCream
	end

	updateActionButtonsText()
	updateContextualHint()

	if bagOpen then
		local nextSig = UIController.ComputeBagStructureSignature(dto, pendingSellConfirmUID)
		if nextSig == lastBagStructureSignature then
			-- Coin-only update: keep existing rows, scroll position, and Gamepad selection untouched.
			refreshUpgradeAffordabilityInPlace(dto)
		else
			rebuildBagContents(true)
		end
	end

	if guideOpen then
		local nextGuideSig = UIController.ComputeGuideStructureSignature(dto)
		if nextGuideSig ~= lastGuideStructureSignature then
			rebuildFieldGuideContents(true)
		end
	end
end

local function handleAuthoritativeStateDiff(prevDto: Types.OwnerStateDTO?, nextDto: Types.OwnerStateDTO): ()
	if prevDto == nil then
		return
	end

	for uid, prevItem in pairs(prevDto.Items) do
		local nextItem = nextDto.Items[uid]
		if prevItem.State == "Incubating" and nextItem ~= nil and nextItem.State == "HatchedInBag" then
			local def = CritterConfig.ById[nextItem.SpeciesId]
			SoundController.Play("Hatch")
			local prefix = if nextItem.Variant == "Radiant" then "RADIANT " else ""
			UIController.ShowToast(string.format("Hatched %s%s!", prefix, def.DisplayName), "Success")
		elseif nextItem ~= nil and (nextItem.FeedLevel or 0) > (prevItem.FeedLevel or 0) then
			local def = CritterConfig.ById[nextItem.SpeciesId]
			SoundController.Play("Upgrade")
			UIController.ShowToast(
				string.format("Star-Fed %s! (+%d Coins/s bonus!)", def.DisplayName, Constants.CRITTER_FEED_BONUS_COINS_PER_SEC),
				"Success"
			)
		elseif prevItem.State == "HatchedInBag" and nextItem == nil and nextDto.Coins > prevDto.Coins then
			local def = CritterConfig.ById[prevItem.SpeciesId]
			local soldAmount = EconomyMath.GetCritterSellPrice(prevItem.SpeciesId, prevItem.Variant, prevItem.FeedLevel)
			SoundController.Play("Sell")
			UIController.ShowToast(string.format("Sold %s for +%s Coins!", def.DisplayName, FormatUtil.FormatCoins(soldAmount)), "Success")
		end
	end

	for _, speciesId in ipairs(CritterConfig.OrderedIds) do
		if prevDto.DiscoveredSpecies[speciesId] ~= true and nextDto.DiscoveredSpecies[speciesId] == true then
			local def = CritterConfig.ById[speciesId]
			local discTotal = 0
			for _, sid in ipairs(CritterConfig.OrderedIds) do
				if nextDto.DiscoveredSpecies[sid] == true then
					discTotal += 1
				end
			end
			UIController.ShowToast(
				string.format("NEW DISCOVERY: %s! (%d/%d in Field Guide)", def.DisplayName, discTotal, #CritterConfig.OrderedIds),
				"Success"
			)
		end
	end

	for _, upgradeId in ipairs(UpgradeConfig.OrderedIds) do
		if prevDto.Upgrades[upgradeId] ~= true and nextDto.Upgrades[upgradeId] == true then
			local def = UpgradeConfig.ById[upgradeId]
			SoundController.Play("Upgrade")
			if upgradeId == "FrostCracker" then
				UIController.ShowToast("Unlocked Frost Cracker! Crack Ridge Frost Meteors & use Hub Frost Lures!", "Success")
			elseif upgradeId == "StarCracker" then
				UIController.ShowToast("Unlocked Astral Cracker! Break Astral Pulse Meteors in the Crater!", "Success")
			elseif upgradeId == "PenSlot_4" then
				UIController.ShowToast("Unlocked Habitat Slot #4 & earned your Gold Ranch Arch!", "Success")
			elseif upgradeId == "BagCap_20" then
				UIController.ShowToast("Expanded Ranch Bag capacity from 10 to 20!", "Success")
			elseif upgradeId == "PenSlot_5" then
				UIController.ShowToast("Unlocked Habitat Slot #5! Place a 5th Critter in your Pen!", "Success")
			else
				UIController.ShowToast("Unlocked " .. def.DisplayName .. "!", "Success")
			end
		end
	end
end

function UIController.Init(self: typeof(UIController)): ()
	local player = Players.LocalPlayer
	if player == nil then
		return
	end
	local playerGui = player:WaitForChild("PlayerGui")

	local existing = playerGui:FindFirstChild("StarfallRanchHUD")
	if existing ~= nil then
		existing:Destroy()
	end

	local screenGui = Instance.new("ScreenGui")
	screenGui.Name = "StarfallRanchHUD"
	screenGui.ResetOnSpawn = false
	screenGui.IgnoreGuiInset = false
	screenGui.ScreenInsets = Enum.ScreenInsets.CoreUISafeInsets
	screenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	screenGui.Parent = playerGui
	hudGui = screenGui

	-- Coin Ledger (pinned lower-left on desktop, upper strip on Touch/portrait)
	local resBar = Instance.new("Frame")
	resBar.Name = "TopResourceBar"
	resBar.AnchorPoint = Vector2.new(0, 0)
	resBar.Position = UDim2.fromOffset(12, 8)
	resBar.Size = UDim2.fromOffset(226, 54)
	resBar.BackgroundColor3 = PALETTE.EnamelNavy
	resBar.BackgroundTransparency = 0.06
	resBar.BorderSizePixel = 0
	addCorner(resBar, 14)
	addStroke(resBar, PALETTE.BrassTrim, 1.5)
	resBar.Parent = screenGui
	resourceBarFrame = resBar

	attachArtMedallion(resBar, ArtAssetConfig.GetNavArt("Shop"), {
		SizePx = 28,
		Position = UDim2.new(0, 8, 0.5, -14),
	})

	local resContent = Instance.new("Frame")
	resContent.Name = "LedgerContent"
	resContent.Position = UDim2.fromOffset(42, 4)
	resContent.Size = UDim2.new(1, -48, 1, -8)
	resContent.BackgroundTransparency = 1
	resContent.Parent = resBar

	local cLabel = Instance.new("TextLabel")
	cLabel.Name = "CoinsLabel"
	cLabel.Position = UDim2.fromScale(0, 0)
	cLabel.Size = UDim2.new(0.56, -2, 0.54, 0)
	cLabel.BackgroundTransparency = 1
	cLabel.Text = "0 Coins"
	cLabel.TextColor3 = PALETTE.StarlightGold
	cLabel.Font = Enum.Font.GothamBold
	cLabel.TextScaled = true
	cLabel.TextXAlignment = Enum.TextXAlignment.Left
	cLabel.Parent = resContent
	coinsLabel = cLabel

	local rLabel = Instance.new("TextLabel")
	rLabel.Name = "RateLabel"
	rLabel.Position = UDim2.fromScale(0.56, 0.04)
	rLabel.Size = UDim2.new(0.44, 0, 0.48, 0)
	rLabel.BackgroundColor3 = PALETTE.EnamelInner
	rLabel.Text = "+0 Coins/s"
	rLabel.TextColor3 = PALETTE.MeadowMint
	rLabel.Font = Enum.Font.GothamBold
	rLabel.TextScaled = true
	addCorner(rLabel, 6)
	rLabel.Parent = resContent
	rateLabel = rLabel

	local bLabel = Instance.new("TextLabel")
	bLabel.Name = "BagLabel"
	bLabel.Position = UDim2.fromScale(0, 0.56)
	bLabel.Size = UDim2.new(1, 0, 0.44, 0)
	bLabel.BackgroundTransparency = 1
	bLabel.Text = "Bag: 0/10"
	bLabel.TextColor3 = PALETTE.TextCream
	bLabel.Font = Enum.Font.GothamBold
	bLabel.TextScaled = true
	bLabel.TextXAlignment = Enum.TextXAlignment.Left
	bLabel.Parent = resContent
	bagLabel = bLabel

	local function makeIllustratedHudButton(
		parent: Instance,
		name: string,
		labelText: string,
		artEntry: ArtAssetConfig.ArtEntry?,
		accentColor: Color3,
		size: UDim2,
		showLabel: boolean
	): (TextButton, TextLabel?)
		local btn = Instance.new("TextButton")
		btn.Name = name
		btn.Size = size
		btn.BackgroundColor3 = PALETTE.EnamelNavy
		btn.Text = ""
		btn.AutoButtonColor = true
		btn.Selectable = true
		btn.BorderSizePixel = 0
		addCorner(btn, 12)
		addStroke(btn, accentColor, 1.6)
		btn.Parent = parent

		if showLabel then
			attachArtMedallion(btn, artEntry, {
				SizePx = 26,
				Position = UDim2.new(0, 7, 0.5, -13),
			})
			local lbl = Instance.new("TextLabel")
			lbl.Name = "ButtonLabel"
			lbl.Position = UDim2.fromOffset(37, 2)
			lbl.Size = UDim2.new(1, -42, 1, -4)
			lbl.BackgroundTransparency = 1
			lbl.Text = labelText
			lbl.TextColor3 = PALETTE.TextCream
			lbl.Font = Enum.Font.GothamBold
			lbl.TextScaled = true
			lbl.TextXAlignment = Enum.TextXAlignment.Left
			lbl.Parent = btn
			local tc = Instance.new("UITextSizeConstraint")
			tc.MinTextSize = 10
			tc.MaxTextSize = 14
			tc.Parent = lbl
			return btn, lbl
		else
			attachArtMedallion(btn, artEntry, {
				SizePx = 28,
				Position = UDim2.new(0.5, -14, 0.5, -14),
			})
			return btn, nil
		end
	end

	-- Upper-Edge Travel Bar (Hub + Ranch + Settings, >= 44px touch targets)
	local travelBar = Instance.new("Frame")
	travelBar.Name = "TravelBar"
	travelBar.AnchorPoint = Vector2.new(0, 0)
	travelBar.Position = UDim2.fromOffset(10, 8)
	travelBar.Size = UDim2.fromOffset(260, 46)
	travelBar.BackgroundTransparency = 1
	travelBar.Parent = screenGui
	travelBarFrame = travelBar
	actionRowFrame = travelBar

	local travelLayout = Instance.new("UIListLayout")
	travelLayout.FillDirection = Enum.FillDirection.Horizontal
	travelLayout.HorizontalAlignment = Enum.HorizontalAlignment.Right
	travelLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	travelLayout.SortOrder = Enum.SortOrder.LayoutOrder
	travelLayout.Padding = UDim.new(0, 6)
	travelLayout.Parent = travelBar

	-- Utility Bar (Bag + Guide, >= 44px touch targets)
	local utilBar = Instance.new("Frame")
	utilBar.Name = "UtilityBar"
	utilBar.AnchorPoint = Vector2.new(0, 0)
	utilBar.Position = UDim2.fromOffset(246, 500)
	utilBar.Size = UDim2.fromOffset(188, 54)
	utilBar.BackgroundTransparency = 1
	utilBar.Parent = screenGui
	utilityBarFrame = utilBar

	local utilLayout = Instance.new("UIListLayout")
	utilLayout.FillDirection = Enum.FillDirection.Horizontal
	utilLayout.HorizontalAlignment = Enum.HorizontalAlignment.Left
	utilLayout.VerticalAlignment = Enum.VerticalAlignment.Center
	utilLayout.SortOrder = Enum.SortOrder.LayoutOrder
	utilLayout.Padding = UDim.new(0, 6)
	utilLayout.Parent = utilBar

	local function triggerNavigation(target: Types.NavigationTarget, customInvoker: ((Types.NavigationTarget) -> any)?): boolean
		if latestOwnerState == nil then
			SoundController.Play("Error")
			UIController.ShowToast("Wait until your Ranch finishes loading!", "Warn")
			return false
		end
		if pendingNavigate then
			return false
		end
		local now = os.clock()
		if (now - lastNavRequestClock) < Constants.NAVIGATE_CLIENT_COOLDOWN_SECONDS then
			SoundController.Play("Error")
			UIController.ShowToast("Travel cooling down — wait a moment!", "Warn")
			return false
		end

		UIController.CloseDrawers()
		pendingNavigate = true

		local function handleNavResult(okCall: boolean, res: any): ()
			pendingNavigate = false
			if okCall and typeof(res) == "table" and res.Ok == true then
				lastNavRequestClock = os.clock()
				SoundController.Play("Click")
				UIController.ShowToast(
					if target == "Hub" then "Arrived at Observatory Hub!" else "Returned to your Ranch!",
					"Success"
				)
				return
			end

			SoundController.Play("Error")
			local reason = if typeof(res) == "table" and res.Reason then tostring(res.Reason) else "Failed"
			if reason == "RateLimited" then
				lastNavRequestClock = os.clock()
				UIController.ShowToast("Travel cooling down — wait a moment!", "Warn")
			else
				UIController.ShowToast("Could not travel: " .. reason, "Warn")
			end
		end

		if customInvoker ~= nil then
			local okCall, res = pcall(customInvoker, target)
			handleNavResult(okCall, res)
			return true
		end

		local fn = navigateRemote
		if fn == nil then
			pendingNavigate = false
			SoundController.Play("Error")
			UIController.ShowToast("Travel unavailable right now!", "Warn")
			return false
		end

		task.spawn(function()
			local okCall, res = pcall(function()
				return fn:InvokeServer(target)
			end)
			handleNavResult(okCall, res)
		end)
		return true
	end
	navigateDispatcher = triggerNavigation

	local hubBtn = makeIllustratedHudButton(travelBar, "HubButton", "Hub", ArtAssetConfig.GetNavArt("Hub"), PALETTE.AstralViolet, UDim2.fromOffset(96, 46), true)
	hubBtn.LayoutOrder = 1
	hubBtn.Activated:Connect(function()
		triggerNavigation("Hub")
	end)
	hubButton = hubBtn

	local ranchBtn = makeIllustratedHudButton(travelBar, "RanchButton", "Ranch", ArtAssetConfig.GetNavArt("Ranch"), PALETTE.MeadowMint, UDim2.fromOffset(106, 46), true)
	ranchBtn.LayoutOrder = 2
	ranchBtn.Activated:Connect(function()
		triggerNavigation("Ranch")
	end)
	ranchButton = ranchBtn

	local setBtn = makeIllustratedHudButton(travelBar, "SettingsButton", "", ArtAssetConfig.GetNavArt("Settings"), PALETTE.BrassTrim, UDim2.fromOffset(46, 46), false)
	setBtn.LayoutOrder = 3
	setBtn.Activated:Connect(function()
		SoundController.Play("Click")
		UIController.ToggleSettings()
	end)
	settingsButton = setBtn

	local bagBtn, bagLbl = makeIllustratedHudButton(utilBar, "BagButton", "Bag (0)", ArtAssetConfig.GetNavArt("Bag"), PALETTE.OrbitalCyan, UDim2.fromOffset(94, 54), true)
	bagBtn.LayoutOrder = 1
	bagBtn.Activated:Connect(function()
		SoundController.Play("Click")
		UIController.ToggleBag()
	end)
	bagButton = bagBtn
	bagButtonLabel = bagLbl

	local guideBtn = makeIllustratedHudButton(utilBar, "GuideButton", "Guide", ArtAssetConfig.GetNavArt("Guide"), PALETTE.StarlightGold, UDim2.fromOffset(88, 54), true)
	guideBtn.LayoutOrder = 2
	guideBtn.Activated:Connect(function()
		SoundController.Play("Click")
		UIController.ToggleFieldGuide()
	end)
	guideButton = guideBtn

	-- Upper-Center Toast Banner
	local toast = Instance.new("TextLabel")
	toast.Name = "ToastBanner"
	toast.AnchorPoint = Vector2.new(0.5, 0)
	toast.Position = UDim2.new(0.5, 0, 0, 62)
	toast.Size = UDim2.new(0.86, 0, 0, 36)
	toast.BackgroundColor3 = PALETTE.PanelDark
	toast.BackgroundTransparency = 0.08
	toast.TextColor3 = PALETTE.OrbitalCyan
	toast.Text = ""
	toast.Font = Enum.Font.GothamBold
	toast.TextSize = 14
	toast.Visible = false
	addCorner(toast, 10)
	addStroke(toast, PALETTE.BorderSoft, 1)
	local toastConstraint = Instance.new("UISizeConstraint")
	toastConstraint.MinSize = Vector2.new(220, 34)
	toastConstraint.MaxSize = Vector2.new(460, 44)
	toastConstraint.Parent = toast
	toast.Parent = screenGui
	toastLabel = toast

	-- Observatory Beacon Context Strip (actionable only in valid range, reuses server prompts & rules)
	local hintFrame = Instance.new("Frame")
	hintFrame.Name = "BottomHintBar"
	hintFrame.AnchorPoint = Vector2.new(0, 0)
	hintFrame.Position = UDim2.fromOffset(10, 500)
	hintFrame.Size = UDim2.fromOffset(360, 48)
	hintFrame.BackgroundColor3 = PALETTE.EnamelNavy
	hintFrame.BackgroundTransparency = 0.06
	hintFrame.BorderSizePixel = 0
	addCorner(hintFrame, 14)
	local bStroke = Instance.new("UIStroke")
	bStroke.Color = PALETTE.BrassTrim
	bStroke.Thickness = 1.5
	bStroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	bStroke.Parent = hintFrame
	beaconStroke = bStroke
	hintFrame.Parent = screenGui
	hintBarFrame = hintFrame

	local bIconHolder = Instance.new("Frame")
	bIconHolder.Name = "BeaconIcon"
	bIconHolder.Position = UDim2.new(0, 8, 0.5, -15)
	bIconHolder.Size = UDim2.fromOffset(30, 30)
	bIconHolder.BackgroundTransparency = 1
	bIconHolder.Parent = hintFrame
	beaconIconHolder = bIconHolder

	local hLabel = Instance.new("TextLabel")
	hLabel.Name = "HintText"
	hLabel.Size = UDim2.new(1, -54, 1, 0)
	hLabel.Position = UDim2.fromOffset(44, 0)
	hLabel.BackgroundTransparency = 1
	hLabel.TextColor3 = PALETTE.StarlightGold
	hLabel.Font = Enum.Font.GothamBold
	hLabel.TextScaled = true
	hLabel.TextXAlignment = Enum.TextXAlignment.Left
	hLabel.Text = "Connecting to your Starfall Ranch..."
	hLabel.Parent = hintFrame
	local hTextConstraint = Instance.new("UITextSizeConstraint")
	hTextConstraint.MinTextSize = 11
	hTextConstraint.MaxTextSize = 15
	hTextConstraint.Parent = hLabel
	hintLabel = hLabel

	local function dispatchBeaconCrack(expectedUID: string?, handler: ((Model, string?) -> boolean)?): boolean
		if typeof(expectedUID) ~= "string" or expectedUID == "" or handler == nil then
			updateContextualHint(false)
			SoundController.Play("Error")
			UIController.ShowToast("Meteor is no longer available — Beacon updated!", "Warn")
			return false
		end

		local player = Players.LocalPlayer
		local char = if player ~= nil then player.Character else nil
		local rootPart = if char ~= nil then char:FindFirstChild("HumanoidRootPart") else nil
		if player == nil or rootPart == nil or not rootPart:IsA("BasePart") then
			updateContextualHint(false)
			SoundController.Play("Error")
			UIController.ShowToast("Move closer to an active Meteor!", "Warn")
			return false
		end

		local matchedModel: Model? = nil
		local upgrades = if latestOwnerState ~= nil then latestOwnerState.Upgrades else {}
		for _, inst in ipairs(CollectionService:GetTagged(Constants.TAG_ACTIVE_METEOR)) do
			if inst:IsA("Model") and inst:GetAttribute("MeteorUID") == expectedUID then
				local prompt = inst:FindFirstChild("RescuePrompt", true)
				local promptEnabled = prompt ~= nil and prompt:IsA("ProximityPrompt") and prompt.Enabled
				local isStarter = inst:GetAttribute("IsStarter") == true
				local ownerId = inst:GetAttribute("OwnerUserId")
				local luredBy = inst:GetAttribute("LuredByUserId")
				local starterOk = not isStarter or ownerId == player.UserId
				local lureOk = typeof(luredBy) ~= "number" or luredBy == 0 or luredBy == player.UserId
				local rawTrait = inst:GetAttribute("Trait")
				local mDef = if typeof(rawTrait) == "string" then (MeteorConfig.ById :: { [string]: Types.MeteorTraitDefinition })[rawTrait] else nil
				local toolOk = mDef ~= nil and (mDef.RequiredUpgradeId == nil or upgrades[mDef.RequiredUpgradeId] == true)
				local dist = (rootPart.Position - inst:GetPivot().Position).Magnitude
				if promptEnabled and starterOk and lureOk and toolOk and dist <= Constants.MAX_CRACK_START_DISTANCE then
					matchedModel = inst
				end
				break
			end
		end

		if matchedModel == nil then
			updateContextualHint(false)
			SoundController.Play("Error")
			UIController.ShowToast("Meteor is no longer available — Beacon updated!", "Warn")
			return false
		end

		return handler(matchedModel, expectedUID)
	end
	beaconCrackDispatcher = dispatchBeaconCrack

	local bActionBtn = makeTextButton(hintFrame, "BeaconActionBtn", "Hatch Ready", PALETTE.StarlightGold, PALETTE.PanelDark, UDim2.fromOffset(106, 44), 12)
	bActionBtn.AnchorPoint = Vector2.new(1, 0.5)
	bActionBtn.Position = UDim2.new(1, -4, 0.5, 0)
	bActionBtn.Visible = false
	bActionBtn.Activated:Connect(function()
		local st = currentBeaconState
		if st == nil or st.ActionKind == nil then
			return
		end
		if st.ActionKind == "Hatch" and st.ActionTargetId ~= nil then
			if not isWithinStationRange("Incubator", st.ActionTargetId) then
				SoundController.Play("Error")
				UIController.ShowToast("Walk closer to " .. st.ActionTargetId .. " to hatch!", "Warn")
				return
			end
			SoundController.Play("Click")
			if plotActionRemote ~= nil then
				plotActionRemote:FireServer("Hatch", st.ActionTargetId)
			end
		elseif st.ActionKind == "Incubate" and st.ActionTargetId ~= nil and st.ActionItemUID ~= nil then
			if not isWithinStationRange("Incubator", st.ActionTargetId) then
				SoundController.Play("Error")
				UIController.ShowToast("Walk closer to " .. st.ActionTargetId .. " to incubate!", "Warn")
				return
			end
			SoundController.Play("Click")
			if plotActionRemote ~= nil then
				plotActionRemote:FireServer("StartIncubate", st.ActionTargetId, st.ActionItemUID)
			end
		elseif st.ActionKind == "PlaceInPen" and st.ActionTargetId ~= nil and st.ActionItemUID ~= nil then
			if not isWithinStationRange("Pen", st.ActionTargetId) then
				SoundController.Play("Error")
				UIController.ShowToast("Walk closer to " .. st.ActionTargetId .. " to place!", "Warn")
				return
			end
			SoundController.Play("Click")
			if plotActionRemote ~= nil then
				plotActionRemote:FireServer("PlaceInPen", st.ActionTargetId, st.ActionItemUID)
			end
		elseif st.ActionKind == "CrackMeteor" then
			dispatchBeaconCrack(st.ActionItemUID, meteorActionHandler)
		end
	end)
	beaconActionButton = bActionBtn

	-- Bag & Keep-vs-Sell Drawer
	local drawer = Instance.new("Frame")
	drawer.Name = "BagDrawer"
	drawer.AnchorPoint = Vector2.new(0, 0)
	drawer.Position = UDim2.fromOffset(10, 104)
	drawer.Size = UDim2.fromOffset(300, 400)
	drawer.BackgroundColor3 = PALETTE.PanelDark
	drawer.BackgroundTransparency = 0.04
	drawer.BorderSizePixel = 0
	drawer.Visible = false
	addCorner(drawer, 16)
	addStroke(drawer, PALETTE.OrbitalCyan, 1.5)
	trapGamepadFocus(drawer)
	drawer.Parent = screenGui
	bagDrawer = drawer

	local drawerTitle = Instance.new("TextLabel")
	drawerTitle.Size = UDim2.new(1, -76, 0, 28)
	drawerTitle.Position = UDim2.fromOffset(16, 10)
	drawerTitle.BackgroundTransparency = 1
	drawerTitle.Text = "Ranch Bag & Keep-vs-Sell"
	drawerTitle.TextColor3 = PALETTE.TextCream
	drawerTitle.Font = Enum.Font.GothamBold
	drawerTitle.TextSize = 18
	drawerTitle.TextXAlignment = Enum.TextXAlignment.Left
	drawerTitle.Parent = drawer

	local capSub = Instance.new("TextLabel")
	capSub.Size = UDim2.new(1, -76, 0, 20)
	capSub.Position = UDim2.fromOffset(16, 38)
	capSub.BackgroundTransparency = 1
	capSub.Text = "Bag: 0/10 committed"
	capSub.TextColor3 = PALETTE.OrbitalCyan
	capSub.Font = Enum.Font.GothamMedium
	capSub.TextSize = 13
	capSub.TextXAlignment = Enum.TextXAlignment.Left
	capSub.Parent = drawer
	bagCapacityLabel = capSub

	local closeBagBtn = makeTextButton(drawer, "CloseBagBtn", "X", PALETTE.CardDark, PALETTE.TextCream, UDim2.fromOffset(44, 44), 16)
	closeBagBtn.AnchorPoint = Vector2.new(1, 0)
	closeBagBtn.Position = UDim2.new(1, -12, 0, 10)
	closeBagBtn:SetAttribute("BagActionKey", "CloseBag")
	closeBagBtn.SelectionGained:Connect(function()
		lastFocusedBagKey = "CloseBag"
	end)
	addStroke(closeBagBtn, PALETTE.BorderSoft, 1)
	closeBagBtn.Activated:Connect(function()
		SoundController.Play("Click")
		UIController.CloseDrawers()
	end)
	bagCloseButton = closeBagBtn

	local scroll = Instance.new("ScrollingFrame")
	scroll.Name = "BagItemsScroll"
	scroll.Position = UDim2.fromOffset(12, 66)
	scroll.Size = UDim2.new(1, -24, 1, -78)
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.CanvasSize = UDim2.new(0, 0, 0, 0)
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.None
	scroll.ScrollBarThickness = 6
	scroll.ScrollBarImageColor3 = PALETTE.OrbitalCyan
	scroll.Parent = drawer
	bagScrollFrame = scroll

	local scrollLayout = Instance.new("UIListLayout")
	scrollLayout.Padding = UDim.new(0, 8)
	scrollLayout.SortOrder = Enum.SortOrder.LayoutOrder
	scrollLayout.Parent = scroll
	bagScrollLayout = scrollLayout

	if layoutChangedConn ~= nil then
		layoutChangedConn:Disconnect()
	end
	layoutChangedConn = scrollLayout:GetPropertyChangedSignal("AbsoluteContentSize"):Connect(function()
		if not bagRestoreInFlight then
			syncBagCanvasSize(nil)
		end
	end)

	-- Dedicated Discovered Species Checklist ("Cosmic Field Guide") Drawer
	local gDrawer = Instance.new("Frame")
	gDrawer.Name = "FieldGuideDrawer"
	gDrawer.AnchorPoint = Vector2.new(0, 0)
	gDrawer.Position = UDim2.fromOffset(10, 104)
	gDrawer.Size = UDim2.fromOffset(300, 400)
	gDrawer.BackgroundColor3 = PALETTE.PanelDark
	gDrawer.BackgroundTransparency = 0.04
	gDrawer.BorderSizePixel = 0
	gDrawer.Visible = false
	addCorner(gDrawer, 16)
	addStroke(gDrawer, PALETTE.StarlightGold, 1.5)
	trapGamepadFocus(gDrawer)
	gDrawer.Parent = screenGui
	guideDrawer = gDrawer

	local gTitle = Instance.new("TextLabel")
	gTitle.Size = UDim2.new(1, -76, 0, 26)
	gTitle.Position = UDim2.fromOffset(16, 10)
	gTitle.BackgroundTransparency = 1
	gTitle.Text = "Cosmic Field Guide"
	gTitle.TextColor3 = PALETTE.StarlightGold
	gTitle.Font = Enum.Font.GothamBold
	gTitle.TextSize = 18
	gTitle.TextXAlignment = Enum.TextXAlignment.Left
	gTitle.Parent = gDrawer

	local gProgSub = Instance.new("TextLabel")
	gProgSub.Size = UDim2.new(1, -76, 0, 18)
	gProgSub.Position = UDim2.fromOffset(16, 36)
	gProgSub.BackgroundTransparency = 1
	gProgSub.Text = "Discovered: 0 / 6  •  Cosmetic Checklist"
	gProgSub.TextColor3 = PALETTE.TextCream
	gProgSub.Font = Enum.Font.GothamMedium
	gProgSub.TextSize = 12
	gProgSub.TextXAlignment = Enum.TextXAlignment.Left
	gProgSub.TextTruncate = Enum.TextTruncate.AtEnd
	gProgSub.Parent = gDrawer
	guideProgressLabel = gProgSub

	local gProgTrack = Instance.new("Frame")
	gProgTrack.Name = "GuideProgressTrack"
	gProgTrack.Size = UDim2.new(1, -32, 0, 8)
	gProgTrack.Position = UDim2.fromOffset(16, 58)
	gProgTrack.BackgroundColor3 = PALETTE.CardDark
	gProgTrack.BorderSizePixel = 0
	addCorner(gProgTrack, 4)
	gProgTrack.Parent = gDrawer

	local gProgFill = Instance.new("Frame")
	gProgFill.Name = "GuideProgressFill"
	gProgFill.Size = UDim2.fromScale(0, 1)
	gProgFill.BackgroundColor3 = PALETTE.StarlightGold
	gProgFill.BorderSizePixel = 0
	addCorner(gProgFill, 4)
	gProgFill.Parent = gProgTrack
	guideProgressFill = gProgFill

	local closeGuideBtn = makeTextButton(gDrawer, "CloseGuideBtn", "X", PALETTE.CardDark, PALETTE.TextCream, UDim2.fromOffset(44, 44), 16)
	closeGuideBtn.AnchorPoint = Vector2.new(1, 0)
	closeGuideBtn.Position = UDim2.new(1, -12, 0, 10)
	closeGuideBtn:SetAttribute("GuideActionKey", "CloseGuide")
	closeGuideBtn.SelectionGained:Connect(function()
		lastFocusedGuideKey = "CloseGuide"
	end)
	addStroke(closeGuideBtn, PALETTE.BorderSoft, 1)
	closeGuideBtn.Activated:Connect(function()
		SoundController.Play("Click")
		UIController.CloseDrawers()
	end)
	guideCloseButton = closeGuideBtn

	local gScroll = Instance.new("ScrollingFrame")
	gScroll.Name = "FieldGuideScroll"
	gScroll.Position = UDim2.fromOffset(12, 74)
	gScroll.Size = UDim2.new(1, -24, 1, -86)
	gScroll.BackgroundTransparency = 1
	gScroll.BorderSizePixel = 0
	gScroll.CanvasSize = UDim2.new(0, 0, 0, 0)
	gScroll.AutomaticCanvasSize = Enum.AutomaticSize.None
	gScroll.ScrollBarThickness = 6
	gScroll.ScrollBarImageColor3 = PALETTE.StarlightGold
	gScroll.Parent = gDrawer
	guideScrollFrame = gScroll

	local gScrollLayout = Instance.new("UIListLayout")
	gScrollLayout.Padding = UDim.new(0, 8)
	gScrollLayout.SortOrder = Enum.SortOrder.LayoutOrder
	gScrollLayout.Parent = gScroll
	guideScrollLayout = gScrollLayout

	if guideLayoutChangedConn ~= nil then
		guideLayoutChangedConn:Disconnect()
	end
	guideLayoutChangedConn = gScrollLayout:GetPropertyChangedSignal("AbsoluteContentSize"):Connect(function()
		if not guideRestoreInFlight then
			syncGuideCanvasSize(nil)
		end
	end)

	-- Compact Opt-In Soak Perf Stats Overlay (zero RenderStepped overhead when OFF)
	local pOverlay = Instance.new("Frame")
	pOverlay.Name = "PerfOverlay"
	pOverlay.AnchorPoint = Vector2.new(0, 0)
	pOverlay.Position = UDim2.fromOffset(10, 58)
	pOverlay.Size = UDim2.fromOffset(296, 44)
	pOverlay.BackgroundColor3 = PALETTE.PanelDark
	pOverlay.BackgroundTransparency = 0.15
	pOverlay.BorderSizePixel = 0
	pOverlay.Active = false
	pOverlay.ZIndex = 1
	pOverlay.Visible = false
	addCorner(pOverlay, 10)
	addStroke(pOverlay, PALETTE.BorderSoft, 1)
	pOverlay.Parent = screenGui
	perfOverlayFrame = pOverlay

	local pLine1 = Instance.new("TextLabel")
	pLine1.Name = "Line1"
	pLine1.Position = UDim2.fromOffset(8, 3)
	pLine1.Size = UDim2.new(1, -16, 0, 18)
	pLine1.BackgroundTransparency = 1
	pLine1.TextColor3 = PALETTE.MeadowMint
	pLine1.Font = Enum.Font.GothamBold
	pLine1.TextSize = 11
	pLine1.TextXAlignment = Enum.TextXAlignment.Left
	pLine1.TextTruncate = Enum.TextTruncate.AtEnd
	pLine1.Active = false
	pLine1.Text = "FPS: sampling... | T+00:00"
	pLine1.Parent = pOverlay
	perfLine1Label = pLine1

	local pLine2 = Instance.new("TextLabel")
	pLine2.Name = "Line2"
	pLine2.Position = UDim2.fromOffset(8, 22)
	pLine2.Size = UDim2.new(1, -16, 0, 18)
	pLine2.BackgroundTransparency = 1
	pLine2.TextColor3 = PALETTE.TextCream
	pLine2.Font = Enum.Font.GothamMedium
	pLine2.TextSize = 11
	pLine2.TextXAlignment = Enum.TextXAlignment.Left
	pLine2.TextTruncate = Enum.TextTruncate.AtEnd
	pLine2.Active = false
	pLine2.Text = "Mem: --MB (Lua --MB) | Vis: 0 | Met: 0"
	pLine2.Parent = pOverlay
	perfLine2Label = pLine2

	-- Settings Popover
	local sDrawer = Instance.new("Frame")
	sDrawer.Name = "SettingsDrawer"
	sDrawer.AnchorPoint = Vector2.new(0, 0)
	sDrawer.Position = UDim2.fromOffset(34, 108)
	sDrawer.Size = UDim2.fromOffset(278, SETTINGS_DRAWER_HEIGHT)
	sDrawer.BackgroundColor3 = PALETTE.PanelDark
	sDrawer.BackgroundTransparency = 0.04
	sDrawer.BorderSizePixel = 0
	sDrawer.Visible = false
	addCorner(sDrawer, 14)
	addStroke(sDrawer, PALETTE.BorderSoft, 1.5)
	trapGamepadFocus(sDrawer)
	sDrawer.Parent = screenGui
	settingsDrawer = sDrawer

	local sTitle = Instance.new("TextLabel")
	sTitle.Size = UDim2.new(1, -64, 0, 28)
	sTitle.Position = UDim2.fromOffset(14, 12)
	sTitle.BackgroundTransparency = 1
	sTitle.Text = "Settings & Access"
	sTitle.TextColor3 = PALETTE.TextCream
	sTitle.Font = Enum.Font.GothamBold
	sTitle.TextSize = 16
	sTitle.TextXAlignment = Enum.TextXAlignment.Left
	sTitle.Parent = sDrawer

	local closeSettingsBtn = makeTextButton(sDrawer, "CloseSettingsBtn", "X", PALETTE.CardDark, PALETTE.TextCream, UDim2.fromOffset(44, 44), 15)
	closeSettingsBtn.AnchorPoint = Vector2.new(1, 0)
	closeSettingsBtn.Position = UDim2.new(1, -10, 0, 8)
	closeSettingsBtn.Activated:Connect(function()
		SoundController.Play("Click")
		UIController.CloseDrawers()
	end)

	local muteBtn = makeTextButton(sDrawer, "MuteToggleBtn", "Mute Sound: OFF", PALETTE.CardDark, PALETTE.TextCream, UDim2.new(1, -24, 0, 44), 14)
	muteBtn.Position = UDim2.fromOffset(12, 58)
	addStroke(muteBtn, PALETTE.BorderSoft, 1)
	muteBtn.Activated:Connect(function()
		local nowMuted = SoundController.ToggleMuted()
		if not nowMuted then
			SoundController.Play("Click")
		end
	end)
	muteToggleButton = muteBtn

	local motionBtn = makeTextButton(sDrawer, "MotionToggleBtn", "Reduced Motion: OFF", PALETTE.CardDark, PALETTE.TextCream, UDim2.new(1, -24, 0, 44), 14)
	motionBtn.Position = UDim2.fromOffset(12, 110)
	addStroke(motionBtn, PALETTE.BorderSoft, 1)
	motionBtn.Activated:Connect(function()
		SoundController.ToggleReducedMotion()
		SoundController.Play("Click")
	end)
	motionToggleButton = motionBtn

	local perfBtn = makeTextButton(sDrawer, "PerfToggleBtn", "Soak Perf Stats: OFF", PALETTE.CardDark, PALETTE.TextCream, UDim2.new(1, -24, 0, 44), 14)
	perfBtn.Position = UDim2.fromOffset(12, 162)
	addStroke(perfBtn, PALETTE.BorderSoft, 1)
	perfBtn.Activated:Connect(function()
		UIController.TogglePerfOverlay()
		SoundController.Play("Click")
	end)
	perfToggleButton = perfBtn

	local cHint = Instance.new("TextLabel")
	cHint.Name = "ControlsHint"
	cHint.Size = UDim2.new(1, -24, 0, 50)
	cHint.Position = UDim2.fromOffset(12, 212)
	cHint.BackgroundTransparency = 1
	cHint.TextColor3 = PALETTE.TextMuted
	cHint.Font = Enum.Font.GothamMedium
	cHint.TextSize = 12
	cHint.TextWrapped = true
	cHint.TextXAlignment = Enum.TextXAlignment.Left
	cHint.Parent = sDrawer
	controlsHintLabel = cHint

	SoundController.OnSettingsChanged(updateSettingsTogglesUI)
	updateActionButtonsText()
	applyResponsiveTopLayout()

	if sizeChangedConn ~= nil then
		sizeChangedConn:Disconnect()
	end
	sizeChangedConn = screenGui:GetPropertyChangedSignal("AbsoluteSize"):Connect(applyResponsiveTopLayout)
end

function UIController.Start(self: typeof(UIController)): ()
	local remotes = ReplicatedStorage:WaitForChild(Constants.REMOTES_FOLDER_NAME)
	local syncEvent = remotes:WaitForChild(Constants.REMOTE_NAMES.SyncOwnerState) :: RemoteEvent
	plotActionRemote = remotes:WaitForChild(Constants.REMOTE_NAMES.RequestPlotAction) :: RemoteEvent
	buyUpgradeRemote = remotes:WaitForChild(Constants.REMOTE_NAMES.RequestBuyUpgrade) :: RemoteFunction
	navigateRemote = remotes:WaitForChild(Constants.REMOTE_NAMES.RequestNavigate) :: RemoteFunction

	if syncConn == nil then
		syncConn = syncEvent.OnClientEvent:Connect(function(dto: Types.OwnerStateDTO)
			if typeof(dto) ~= "table" or typeof(dto.Revision) ~= "number" then
				return
			end
			if latestOwnerState ~= nil and dto.Revision < latestOwnerState.Revision then
				return
			end

			local prevDto = latestOwnerState
			latestOwnerState = dto
			print(string.format(
				"[UIController] Synced OwnerStateDTO (Revision %d, Coins %d, BagCap %d, Reserved %d).",
				dto.Revision,
				dto.Coins,
				dto.BagCap,
				dto.ReservedBagSlots or 0
			))

			handleAuthoritativeStateDiff(prevDto, dto)
			refreshAllHUD(dto)

			for _, cb in ipairs(stateChangedCallbacks) do
				local ok, err = pcall(cb, dto)
				if not ok then
					warn("[UIController] State listener error: " .. tostring(err))
				end
			end
		end)
	end

	if not timerLoopStarted then
		timerLoopStarted = true
		task.spawn(function()
			local halfStep = false
			while timerLoopStarted do
				task.wait(0.5)
				halfStep = not halfStep
				if latestOwnerState ~= nil then
					updateContextualHint(true)
					if not halfStep and bagOpen and #activeTimerBindings > 0 then
						local nowClock = workspace:GetServerTimeNow()
						local flippedMature = false
						for _, binding in ipairs(activeTimerBindings) do
							local rem = binding.MaturesAt - nowClock
							if rem <= 0 then
								if not binding.WasMature then
									flippedMature = true
									break
								end
								binding.Label.Text = "READY TO HATCH!"
							else
								binding.Label.Text = string.format("Hatching in %s", FormatUtil.FormatTimer(rem))
							end
						end
						if flippedMature then
							rebuildBagContents(true)
						end
					end
				end
			end
		end)
	end
end

function UIController.GetLatestOwnerState(): Types.OwnerStateDTO?
	return latestOwnerState
end

function UIController.OnOwnerStateChanged(callback: (dto: Types.OwnerStateDTO) -> ()): ()
	table.insert(stateChangedCallbacks, callback)
	if latestOwnerState ~= nil then
		callback(latestOwnerState)
	end
end

function UIController.GetHudScreenGui(): ScreenGui?
	return hudGui
end

function UIController.IsDrawerOpen(): boolean
	return bagOpen or guideOpen or settingsOpen
end

function UIController.IsFieldGuideOpen(): boolean
	return guideOpen
end

function UIController.IsPerfOverlayOpen(): boolean
	return perfOverlayEnabled
end

function UIController.TogglePerfOverlay(): boolean
	setPerfOverlayEnabled(not perfOverlayEnabled)
	return perfOverlayEnabled
end

function UIController.GetSelectedGamepadTarget(): GuiObject?
	if bagOpen then
		return resolveBagSelectionTarget(lastFocusedBagKey)
	elseif guideOpen then
		return resolveGuideSelectionTarget(lastFocusedGuideKey)
	elseif settingsOpen then
		return muteToggleButton
	end
	return nil
end

function UIController.ToggleBag(): boolean
	bagOpen = not bagOpen
	if bagOpen then
		guideOpen = false
		settingsOpen = false
		guideRestoreToken += 1
		guideRestoreInFlight = false
		lastFocusedGuideKey = nil
		rebuildBagContents(false)
	else
		bagRestoreToken += 1
		bagRestoreInFlight = false
		pendingSellConfirmUID = nil
		lastFocusedBagKey = nil
		applyDrawerVisibility(nil, nil)
	end
	return bagOpen
end

function UIController.ToggleFieldGuide(): boolean
	guideOpen = not guideOpen
	if guideOpen then
		bagOpen = false
		settingsOpen = false
		bagRestoreToken += 1
		bagRestoreInFlight = false
		pendingSellConfirmUID = nil
		lastFocusedBagKey = nil
		rebuildFieldGuideContents(false)
	else
		guideRestoreToken += 1
		guideRestoreInFlight = false
		lastFocusedGuideKey = nil
		applyDrawerVisibility(nil, nil)
	end
	return guideOpen
end

function UIController.ToggleSettings(): boolean
	settingsOpen = not settingsOpen
	if settingsOpen then
		bagOpen = false
		guideOpen = false
		bagRestoreToken += 1
		bagRestoreInFlight = false
		guideRestoreToken += 1
		guideRestoreInFlight = false
		pendingSellConfirmUID = nil
		lastFocusedBagKey = nil
		lastFocusedGuideKey = nil
	end
	applyDrawerVisibility(nil, nil)
	return settingsOpen
end

function UIController.CloseDrawers(): boolean
	local hadOpen = bagOpen or guideOpen or settingsOpen
	bagOpen = false
	guideOpen = false
	settingsOpen = false
	bagRestoreToken += 1
	bagRestoreInFlight = false
	guideRestoreToken += 1
	guideRestoreInFlight = false
	pendingSellConfirmUID = nil
	lastFocusedBagKey = nil
	lastFocusedGuideKey = nil
	applyDrawerVisibility(nil, nil)
	return hadOpen
end

function UIController.InvokeNavigationForTest(
	target: Types.NavigationTarget,
	customInvoker: (Types.NavigationTarget) -> any
): boolean
	if navigateDispatcher == nil then
		return false
	end
	return navigateDispatcher(target, customInvoker)
end

function UIController.SetInputMode(mode: InputMode): ()
	if currentInputMode == mode then
		return
	end
	currentInputMode = mode
	updateActionButtonsText()
	applyResponsiveTopLayout()
	applyDrawerVisibility(nil)
end

function UIController.RunSelfTest(): number
	local passed = 0
	local scroll = bagScrollFrame :: ScrollingFrame
	local layoutRef = bagScrollLayout :: UIListLayout
	local gScroll = guideScrollFrame :: ScrollingFrame
	local savedMode = currentInputMode

	local function waitForBagSettled(): ()
		local frames = 0
		while bagRestoreInFlight and frames < 15 do
			RunService.RenderStepped:Wait()
			frames += 1
		end
		RunService.RenderStepped:Wait()
	end

	local function waitForGuideSettled(): ()
		local frames = 0
		while guideRestoreInFlight and frames < 15 do
			RunService.RenderStepped:Wait()
			frames += 1
		end
		RunService.RenderStepped:Wait()
	end

	local testOk, testErr = pcall(function()
		RunService.RenderStepped:Wait()

		-- 1. Narrow (320px portrait), landscape mobile (667x375) & desktop safe-width top HUD & drawer geometry invariants
		for _, w in ipairs({ 320, 360, 375, 440, 559, 560, 667, 1280 }) do
			local layout = UIController.ComputeTopHudLayout(w)
			assert(layout.Stacked == (w < WIDE_TOP_HUD_MIN_WIDTH), "Expected stacked layout only below 560px")
			assert(layout.ResourceX >= 0 and (layout.ResourceX + layout.ResourceWidth) <= w, "ResourceBar stays in bounds")
			assert(layout.ActionsX >= 0 and (layout.ActionsX + layout.ActionsWidth) <= w, "ActionTray stays in bounds")
			assert(layout.ActionsWidth >= ACTION_TRAY_WIDTH, "ActionTray fits Hub + Ranch + Bag + Guide + Settings")
			assert(layout.SettingsX >= 0 and (layout.SettingsX + layout.SettingsWidth) <= w, "SettingsDrawer stays in bounds")

			local xOverlap = layout.ResourceX < (layout.ActionsX + layout.ActionsWidth)
				and (layout.ResourceX + layout.ResourceWidth) > layout.ActionsX
			local yOverlap = layout.ResourceY < (layout.ActionsY + layout.ActionsHeight)
				and (layout.ResourceY + layout.ResourceHeight) > layout.ActionsY
			assert(not (xOverlap and yOverlap), "ResourceBar and ActionTray must never overlap at width " .. tostring(w))
			assert(layout.ToastY >= math.max(layout.ResourceY + layout.ResourceHeight, layout.ActionsY + layout.ActionsHeight), "Toast sits cleanly below top HUD")
		end
		for _, dims in ipairs({ { 320, 568 }, { 375, 667 }, { 667, 375 }, { 1280, 720 } }) do
			local topL = UIController.ComputeTopHudLayout(dims[1])
			local dL = UIController.ComputeDrawerLayout(dims[1], dims[2])
			local topBottom = math.max(topL.ResourceY + topL.ResourceHeight, topL.ActionsY + topL.ActionsHeight)
			assert(dL.X >= 0 and (dL.X + dL.Width) <= dims[1], "Drawer width stays inside Safe Area")
			assert(dL.Y >= topBottom and (dL.Y + dL.Height) <= dims[2], "Drawer clears Top HUD & stays inside Safe Area height")
			assert(dL.Height >= 180, "Drawer preserves usable scroll height on compact landscape screens")
			assert((topL.SettingsY + SETTINGS_DRAWER_HEIGHT) <= dims[2], "SettingsDrawer fits inside Safe Area height")
		end
		for _, navBtn in ipairs({ hubButton, ranchButton, bagButton, guideButton, settingsButton }) do
			assert(navBtn ~= nil and navBtn.AbsoluteSize.X >= 44 and navBtn.AbsoluteSize.Y >= 44, "All illustrated HUD buttons maintain >= 44px touch target")
			assert(navBtn:FindFirstChild("ArtMedallion") ~= nil, "Illustrated HUD button contains ArtMedallion")
		end

		-- S6-ART-03: verify ComputeGameplayHudLayout across 320x568 Touch, 667x375 Touch, and 1280x720 Desktop/Gamepad
		local function rectsOverlap(a: HudRect, b: HudRect): boolean
			return a.X < (b.X + b.Width)
				and (a.X + a.Width) > b.X
				and a.Y < (b.Y + b.Height)
				and (a.Y + a.Height) > b.Y
		end
		for _, spec in ipairs({
			{ W = 320, H = 568, Mode = "Touch" :: InputMode },
			{ W = 560, H = 375, Mode = "Touch" :: InputMode },
			{ W = 560, H = 375, Mode = "Keyboard" :: InputMode },
			{ W = 560, H = 375, Mode = "Gamepad" :: InputMode },
			{ W = 600, H = 375, Mode = "Touch" :: InputMode },
			{ W = 600, H = 375, Mode = "Keyboard" :: InputMode },
			{ W = 600, H = 375, Mode = "Gamepad" :: InputMode },
			{ W = 667, H = 375, Mode = "Touch" :: InputMode },
			{ W = 720, H = 480, Mode = "Keyboard" :: InputMode },
			{ W = 1280, H = 720, Mode = "Keyboard" :: InputMode },
			{ W = 1280, H = 720, Mode = "Gamepad" :: InputMode },
		}) do
			local gL = UIController.ComputeGameplayHudLayout(spec.W, spec.H, spec.Mode)
			local regions = { gL.TravelBar, gL.Ledger, gL.UtilityBar, gL.Beacon }
			for idxA = 1, #regions do
				local rA = regions[idxA]
				assert(rA.X >= 0 and (rA.X + rA.Width) <= spec.W, "HUD region stays in Safe Area width at " .. tostring(spec.W))
				assert(rA.Y >= 0 and (rA.Y + rA.Height) <= spec.H, "HUD region stays in Safe Area height at " .. tostring(spec.H))
				for idxB = idxA + 1, #regions do
					assert(not rectsOverlap(rA, regions[idxB]), "HUD regions must never overlap at " .. tostring(spec.W) .. "x" .. tostring(spec.H))
				end
				if spec.Mode == "Touch" then
					local thumbZone: HudRect = { X = 0, Y = spec.H - 150, Width = 150, Height = 150 }
					local jumpZone: HudRect = { X = spec.W - 130, Y = spec.H - 130, Width = 130, Height = 130 }
					assert(not rectsOverlap(rA, thumbZone), "Touch HUD clears bottom-left thumbstick zone")
					assert(not rectsOverlap(rA, jumpZone), "Touch HUD clears bottom-right jump zone")
				end
			end
			-- Verify right-aligned 106px BeaconActionBtn fits completely inside Beacon and viewport bounds
			local actionBtnLeft = gL.Beacon.X + gL.Beacon.Width - 110
			local actionBtnRight = gL.Beacon.X + gL.Beacon.Width - 4
			assert(actionBtnLeft >= gL.Beacon.X + 44 and actionBtnRight <= spec.W, "BeaconActionBtn must not clip at " .. tostring(spec.W))
			if spec.Mode ~= "Touch" and spec.W >= 1280 then
				assert(gL.Ledger.Y >= spec.H - 80 and gL.UtilityBar.Y >= spec.H - 80, "Desktop pins Coin Ledger & UtilityBar in lower-left corner")
			end
		end

		-- Review #045: verify SetInputMode switching keeps all illustrated HUD buttons >= 44x44
		for _, modeSwitch in ipairs({ "Touch" :: InputMode, "Keyboard" :: InputMode, "Gamepad" :: InputMode }) do
			UIController.SetInputMode(modeSwitch)
			for _, navBtn in ipairs({ hubButton, ranchButton, bagButton, guideButton, settingsButton }) do
				assert(navBtn ~= nil and navBtn.AbsoluteSize.X >= 44 and navBtn.AbsoluteSize.Y >= 44, "HUD button >= 44x44 in " .. modeSwitch)
			end
		end
		UIController.SetInputMode(savedMode)

		-- S6-ART-03 / Review #045: verify claimed/blocked meteor filtering, priority order, and target revalidation
		do
			local selClaimedSkipped, locked1 = UIController.SelectBeaconMeteorCandidate({
				{
					UID = "m-claimed",
					Trait = "Ember",
					Position = Vector3.new(2, 0, 0),
					IsStarter = false,
					OwnerUserId = 0,
					LuredByUserId = 0,
					PromptEnabled = false,
				},
				{
					UID = "m-open",
					Trait = "Ember",
					Position = Vector3.new(10, 0, 0),
					IsStarter = false,
					OwnerUserId = 0,
					LuredByUserId = 0,
					PromptEnabled = true,
				},
			}, 123, Vector3.zero, {})
			assert(selClaimedSkipped ~= nil and selClaimedSkipped.UID == "m-open" and locked1 == nil, "Claimed meteor with disabled RescuePrompt is skipped in favor of open meteor")

			local selOnlyClaimed = UIController.SelectBeaconMeteorCandidate({
				{
					UID = "m-claimed-only",
					Trait = "Ember",
					Position = Vector3.new(2, 0, 0),
					IsStarter = false,
					OwnerUserId = 0,
					LuredByUserId = 0,
					PromptEnabled = false,
				},
			}, 123, Vector3.zero, {})
			assert(selOnlyClaimed == nil, "Disabled RescuePrompt alone never offers Crack Meteor")

			local selPreferEligible, locked2 = UIController.SelectBeaconMeteorCandidate({
				{
					UID = "m-astral-locked",
					Trait = "Astral",
					Position = Vector3.new(3, 0, 0),
					IsStarter = false,
					OwnerUserId = 0,
					LuredByUserId = 0,
					PromptEnabled = true,
				},
				{
					UID = "m-ember-open",
					Trait = "Ember",
					Position = Vector3.new(12, 0, 0),
					IsStarter = false,
					OwnerUserId = 0,
					LuredByUserId = 0,
					PromptEnabled = true,
				},
			}, 123, Vector3.zero, {})
			assert(selPreferEligible ~= nil and selPreferEligible.UID == "m-ember-open" and locked2 == nil, "Eligible enabled meteor takes priority over closer tool-locked meteor")

			local baseDto: Types.OwnerStateDTO = {
				Revision = 10,
				Coins = 100,
				BagCap = Constants.MAX_BAG_CAPACITY,
				ReservedBagSlots = 0,
				StarterMeteorCompleted = true,
				Items = {
					["p-1"] = { UID = "p-1", SpeciesId = "StarSlime", Variant = "Normal", State = "PodInBag", CreatedAt = 1 },
					["pen-1"] = { UID = "pen-1", SpeciesId = "StarSlime", Variant = "Normal", State = "InPen", AssignedSlot = "Pen_1", CreatedAt = 1 },
				},
				Slots = { Pen_1 = "pen-1" },
				Upgrades = {},
				DiscoveredSpecies = { StarSlime = true },
			}
			local bMeteor = UIController.ComputeBeaconState(baseDto, {
				NowClock = 100,
				ReadyIncubatorInRange = false,
				NearbyMeteorUID = "m-1",
				NearbyMeteorTrait = "Ember",
				FreeIncubatorSlot = "Incubator_1",
				FreeIncubatorInRange = false,
				FreePenInRange = false,
			})
			assert(bMeteor.Visible and bMeteor.ActionKind == "CrackMeteor" and bMeteor.ActionLabel == "Crack Meteor" and bMeteor.ActionItemUID == "m-1", "Beacon shows Crack Meteor with matching MeteorUID")

			local bLocked = UIController.ComputeBeaconState(baseDto, {
				NowClock = 100,
				ReadyIncubatorInRange = false,
				NearbyMeteorUID = "m-locked",
				NearbyMeteorTrait = "Astral",
				NearbyMeteorLockedUpgradeId = "StarCracker",
				FreeIncubatorInRange = false,
				FreePenInRange = false,
			})
			assert(bLocked.Visible and bLocked.ActionKind == nil and string.find(bLocked.Text, "Astral Cracker", 1, true) ~= nil, "Beacon shows upgrade hint near locked Astral Meteor")

			local bInc = UIController.ComputeBeaconState(baseDto, {
				NowClock = 100,
				ReadyIncubatorInRange = false,
				FreeIncubatorSlot = "Incubator_1",
				FreeIncubatorInRange = true,
				FreePenInRange = false,
			})
			assert(bInc.Visible and bInc.ActionKind == "Incubate" and bInc.ActionLabel == "Incubate Pod", "Beacon shows Incubate Pod near empty Incubator")

			local readyDto = table.clone(baseDto)
			readyDto.Items = table.clone(baseDto.Items)
			readyDto.Items["inc-1"] = {
				UID = "inc-1",
				SpeciesId = "StarSlime",
				Variant = "Normal",
				State = "Incubating",
				AssignedSlot = "Incubator_1",
				MaturesAt = 95,
				CreatedAt = 1,
			}
			local bHatchNear = UIController.ComputeBeaconState(readyDto, {
				NowClock = 100,
				ReadyIncubatorSlot = "Incubator_1",
				ReadyIncubatorInRange = true,
				NearbyMeteorUID = "m-1",
				NearbyMeteorTrait = "Ember",
				FreeIncubatorInRange = false,
				FreePenInRange = false,
			})
			assert(bHatchNear.Visible and bHatchNear.ActionKind == "Hatch" and bHatchNear.ActionLabel == "Hatch Ready" and bHatchNear.PulseAmber, "In-range Hatch Ready stays priority #1 over nearby meteor")

			local bReadyRemotePlusMeteor = UIController.ComputeBeaconState(readyDto, {
				NowClock = 100,
				ReadyIncubatorSlot = "Incubator_1",
				ReadyIncubatorInRange = false,
				NearbyMeteorUID = "m-1",
				NearbyMeteorTrait = "Ember",
				FreeIncubatorInRange = false,
				FreePenInRange = false,
			})
			assert(bReadyRemotePlusMeteor.Visible and bReadyRemotePlusMeteor.ActionKind == "CrackMeteor" and bReadyRemotePlusMeteor.ActionItemUID == "m-1", "Out-of-range ready hatch does not hide nearby Crack Meteor")

			local bReadyRemotePlusIncubate = UIController.ComputeBeaconState(readyDto, {
				NowClock = 100,
				ReadyIncubatorSlot = "Incubator_1",
				ReadyIncubatorInRange = false,
				FreeIncubatorSlot = "Incubator_2",
				FreeIncubatorInRange = true,
				FreePenInRange = false,
			})
			assert(bReadyRemotePlusIncubate.Visible and bReadyRemotePlusIncubate.ActionKind == "Incubate", "Out-of-range ready hatch does not hide nearby Incubate Pod")

			local bHatchFar = UIController.ComputeBeaconState(readyDto, {
				NowClock = 100,
				ReadyIncubatorSlot = "Incubator_1",
				ReadyIncubatorInRange = false,
				FreeIncubatorInRange = false,
				FreePenInRange = false,
			})
			assert(bHatchFar.Visible and bHatchFar.ActionKind == nil and string.find(bHatchFar.Text, "Head to your Incubator", 1, true) ~= nil and bHatchFar.PulseAmber, "Beacon falls back to out-of-range Head to your Incubator hint when no local action exists")

			-- Live dispatchBeaconCrack target revalidation test (if character spawned)
			local lpChar = Players.LocalPlayer and Players.LocalPlayer.Character
			local lpRoot = if lpChar ~= nil then lpChar:FindFirstChild("HumanoidRootPart") else nil
			if lpRoot ~= nil and lpRoot:IsA("BasePart") and beaconCrackDispatcher ~= nil then
				local function makeTempMeteor(uid: string, offset: Vector3): (Model, ProximityPrompt)
					local m = Instance.new("Model")
					m.Name = "TestBeaconMeteor_" .. uid
					local p = Instance.new("Part")
					p.Anchored = true
					p.CanCollide = false
					p.Size = Vector3.new(1, 1, 1)
					p.CFrame = CFrame.new((lpRoot :: BasePart).Position + offset)
					p.Parent = m
					m.PrimaryPart = p
					local pr = Instance.new("ProximityPrompt")
					pr.Name = "RescuePrompt"
					pr.Enabled = true
					pr.Parent = p
					m:SetAttribute("MeteorUID", uid)
					m:SetAttribute("Trait", "Ember")
					m:SetAttribute("IsStarter", false)
					m:SetAttribute("OwnerUserId", 0)
					m:SetAttribute("LuredByUserId", 0)
					CollectionService:AddTag(m, Constants.TAG_ACTIVE_METEOR)
					m.Parent = workspace
					return m, pr
				end

				local tm1, tp1 = makeTempMeteor("test-m1", Vector3.new(2, 0, 0))
				local tm2, _ = makeTempMeteor("test-m2", Vector3.new(6, 0, 0))
				local prevDto = latestOwnerState
				latestOwnerState = baseDto
				updateContextualHint(false)
				assert(hintBarFrame ~= nil and hintBarFrame:GetAttribute("ActiveMeteorUID") == "test-m1", "Beacon targets nearest enabled test meteor")

				-- Simulate another player claiming test-m1 before tap
				tp1.Enabled = false
				local spyCalled = false
				local dispatched = beaconCrackDispatcher("test-m1", function()
					spyCalled = true
					return true
				end)
				assert(dispatched == false and spyCalled == false, "Tapped claimed meteor must not fire on a different meteor")
				assert(hintBarFrame ~= nil and hintBarFrame:GetAttribute("ActiveMeteorUID") == "test-m2", "Failed tap refreshes Beacon to remaining open meteor")

				tm1:Destroy()
				tm2:Destroy()
				latestOwnerState = prevDto
			end
		end
		-- S6-ART-03: verify pure ComputeBagRowLayout invariants for portrait (320px -> 300px drawer) and wide drawers
		for _, actionCount in ipairs({ 1, 2 }) do
			local narrowRow = UIController.ComputeBagRowLayout(300, actionCount)
			assert(narrowRow.Stacked == true, "300px drawer stacks Bag row actions below text")
			assert(narrowRow.RowHeight >= 110, "Stacked Bag row provides room for text + 44px buttons")
			assert(narrowRow.ButtonHeight >= 44, "Stacked Bag buttons preserve >= 44px touch target")
			assert(narrowRow.MedallionY + 42 <= narrowRow.ActionY, "Stacked Bag medallion clears bottom action row")
			assert((276 - narrowRow.TextWidthMargin) >= 200, "Stacked 320px portrait Bag card preserves >= 200px text width")

			local wideRow = UIController.ComputeBagRowLayout(560, actionCount)
			assert(wideRow.Stacked == false, "560px drawer keeps single-row Bag layout")
			assert(wideRow.RowHeight == 62 and wideRow.ButtonHeight >= 44, "Wide Bag row keeps 62px height and >= 44px buttons")
		end
		assert(
			bagDrawer ~= nil and bagDrawer.SelectionGroup == true
				and guideDrawer ~= nil and guideDrawer.SelectionGroup == true
				and settingsDrawer ~= nil and settingsDrawer.SelectionGroup == true,
			"Modal drawers enforce Gamepad SelectionGroup trapping"
		)
		passed += 1

		-- 2. Final rendered Bag scroll, Coin-only in-place update & post-layout structural rebuild
		local mockItems: { [string]: Types.CritterItemRecord } = {
			["h-1"] = {
				UID = "h-1",
				SpeciesId = "StarSlime",
				Variant = "Normal",
				State = "HatchedInBag",
				CreatedAt = 100,
			},
			["h-2"] = {
				UID = "h-2",
				SpeciesId = "NebulaFox",
				Variant = "Normal",
				State = "HatchedInBag",
				CreatedAt = 101,
			},
			["h-3"] = {
				UID = "h-3",
				SpeciesId = "SolarGolem",
				Variant = "Normal",
				State = "HatchedInBag",
				CreatedAt = 102,
			},
			["h-4"] = {
				UID = "h-4",
				SpeciesId = "StarSlime",
				Variant = "Radiant",
				State = "HatchedInBag",
				CreatedAt = 103,
			},
			["p-1"] = {
				UID = "p-1",
				SpeciesId = "StarSlime",
				Variant = "Normal",
				State = "PodInBag",
				CreatedAt = 104,
			},
			["p-2"] = {
				UID = "p-2",
				SpeciesId = "NebulaFox",
				Variant = "Normal",
				State = "PodInBag",
				CreatedAt = 105,
			},
			["p-3"] = {
				UID = "p-3",
				SpeciesId = "SolarGolem",
				Variant = "Normal",
				State = "PodInBag",
				CreatedAt = 106,
			},
			["pen-1"] = {
				UID = "pen-1",
				SpeciesId = "StarSlime",
				Variant = "Normal",
				State = "InPen",
				AssignedSlot = "Pen_1",
				CreatedAt = 99,
				FeedLevel = 0,
			},
		}
		local dto1: Types.OwnerStateDTO = {
			Revision = 1,
			Coins = 44,
			BagCap = Constants.MAX_BAG_CAPACITY,
			ReservedBagSlots = 0,
			StarterMeteorCompleted = true,
			Items = mockItems,
			Slots = { Pen_1 = "pen-1" },
			Upgrades = { FrostCracker = true },
			DiscoveredSpecies = { StarSlime = true, NebulaFox = true, SolarGolem = true },
		}
		local dto2: Types.OwnerStateDTO = {
			Revision = 2,
			Coins = 75,
			BagCap = Constants.MAX_BAG_CAPACITY,
			ReservedBagSlots = 0,
			StarterMeteorCompleted = true,
			Items = mockItems,
			Slots = { Pen_1 = "pen-1" },
			Upgrades = { FrostCracker = true },
			DiscoveredSpecies = { StarSlime = true, NebulaFox = true, SolarGolem = true },
		}

		currentInputMode = "Gamepad"
		bagOpen = true
		settingsOpen = false
		latestOwnerState = dto1

		rebuildBagContents(false)
		waitForBagSettled()
		assert(not bagRestoreInFlight, "Initial Bag restore must settle within bounded frames")
		assert(layoutRef.AbsoluteContentSize.Y > scroll.AbsoluteWindowSize.Y, "Rendered Bag list must overflow window height for scroll test")
		local maxScrollY = getMaxBagScrollY()
		assert(maxScrollY >= 40, "Rendered Bag must have >= 40px scrollable range")

		local rebuildsBefore = bagRebuildCount
		local feedBtnRef = feedButtonsBySlot["Pen_1"]
		local pen2BtnRef = upgradeBuyButtons["PenSlot_2"]
		local lureBtnRef = frostLureButton
		assert(feedBtnRef ~= nil, "Pen_1 Feed button rendered")
		assert(feedBtnRef.BackgroundColor3 == PALETTE.CardDark, "Pen_1 Feed starts unaffordable at 44 Coins")
		assert(pen2BtnRef ~= nil, "PenSlot_2 buy button rendered")
		assert(pen2BtnRef.BackgroundColor3 == PALETTE.CardDark, "PenSlot_2 starts unaffordable at 44 Coins")
		assert(lureBtnRef ~= nil, "Frost Lure summon button rendered")
		assert(lureBtnRef.BackgroundColor3 == PALETTE.CardDark, "Frost Lure starts unaffordable at 44 Coins")
		assert(scroll:FindFirstChild("Section_Field Guide (Discovered: 3 / 6)") ~= nil, "Field Guide header renders 3 / 6 discovered")

		local btnRelY = pen2BtnRef.AbsolutePosition.Y - scroll.AbsolutePosition.Y + scroll.CanvasPosition.Y
		local desiredScrollY = math.clamp(math.floor(btnRelY - scroll.AbsoluteWindowSize.Y * 0.5), 40, maxScrollY)
		scroll.CanvasPosition = Vector2.new(0, desiredScrollY)
		lastFocusedBagKey = "Buy:PenSlot_2"
		safeSetSelectedObject(pen2BtnRef)
		RunService.RenderStepped:Wait()

		local settledScrollY = scroll.CanvasPosition.Y
		assert(settledScrollY >= 35, "Bag scrolled to real non-zero rendered position")

		-- Coin-only update preserves rows, button instances, affordability colors, focus & scroll
		refreshAllHUD(dto2)
		RunService.RenderStepped:Wait()
		assert(bagRebuildCount == rebuildsBefore, "Coin-only update must not rebuild Bag rows")
		assert(feedButtonsBySlot["Pen_1"] == feedBtnRef, "Coin-only update preserves exact Feed button instance")
		assert(feedBtnRef.BackgroundColor3 == PALETTE.MeadowMint, "Coin-only update refreshes Feed affordability color in place")
		assert(upgradeBuyButtons["PenSlot_2"] == pen2BtnRef, "Coin-only update preserves exact Buy button instance")
		assert(pen2BtnRef.BackgroundColor3 == PALETTE.MeadowMint, "Coin-only update refreshes Buy affordability color in place")
		assert(frostLureButton == lureBtnRef, "Coin-only update preserves exact Frost Lure button instance")
		assert(lureBtnRef.BackgroundColor3 == PALETTE.MeadowMint, "Coin-only update refreshes Frost Lure affordability color in place")
		assert(math.abs(scroll.CanvasPosition.Y - settledScrollY) <= 1, "Coin-only update preserves rendered scroll position")
		assert(lastFocusedBagKey == "Buy:PenSlot_2", "Coin-only update preserves focused Bag action key")
		assert(hintBarFrame ~= nil and hintBarFrame.Visible == false, "BottomHintBar auto-hides after Pen #1 placed")

		-- Structural rebuild preserves lower-row focus & rendered scroll position after layout settles
		pendingSellConfirmUID = "h-2"
		pendingSellConfirmExpiresAt = os.clock() + 3
		lastFocusedBagKey = "Buy:PenSlot_2"
		rebuildBagContents(true)
		waitForBagSettled()

		assert(not bagRestoreInFlight, "Post-rebuild restore must finish settling")
		assert(bagRebuildCount == rebuildsBefore + 1, "Structural change rebuilds Bag rows")
		assert(math.abs(scroll.CanvasPosition.Y - settledScrollY) <= 1, "Structural rebuild restores final rendered scroll position")

		local rebuiltBuyBtn = upgradeBuyButtons["PenSlot_2"]
		assert(rebuiltBuyBtn ~= nil and resolveBagSelectionTarget("Buy:PenSlot_2") == rebuiltBuyBtn, "Structural rebuild preserves lower-row Buy target")
		if GuiService.GuiNavigationEnabled and canSelectGuiObject(rebuiltBuyBtn) then
			assert(GuiService.SelectedObject == rebuiltBuyBtn, "Gamepad selection stays on lower-row Buy button after structural rebuild")
		end

		local resolvedSell = resolveBagSelectionTarget("Sell:h-2")
		assert(resolvedSell ~= nil and resolvedSell ~= firstBagSelectable, "Confirm Sell button remains resolvable outside row 1")
		assert((resolvedSell :: TextButton).Text == "Confirm Sell?", "Focused button updated cleanly to Confirm Sell?")

		-- Verify BagCap_20 expands HUD & Bag header capacity label cleanly
		local dtoBag20: Types.OwnerStateDTO = {
			Revision = 3,
			Coins = 1500,
			BagCap = Constants.MAX_BAG_CAPACITY_UPGRADED,
			ReservedBagSlots = 0,
			StarterMeteorCompleted = true,
			Items = mockItems,
			Slots = { Pen_1 = "pen-1" },
			Upgrades = { FrostCracker = true, Incubator_2 = true, BagCap_20 = true },
			DiscoveredSpecies = { StarSlime = true, NebulaFox = true, SolarGolem = true },
		}
		latestOwnerState = dtoBag20
		refreshAllHUD(dtoBag20)
		waitForBagSettled()
		assert(bagCapacityLabel ~= nil and string.find(bagCapacityLabel.Text, "/20", 1, true) ~= nil, "Bag drawer shows /20 capacity after BagCap_20")
		assert(bagLabel ~= nil and string.find(bagLabel.Text, "/20", 1, true) ~= nil, "Top HUD BagLabel shows /20 capacity")

		-- Review #042: verify Bag ArtMedallions separately (no tautological fallback) & live 300px portrait stacked cards
		do
			local bagSlimeMed = false
			local bagUpgradeMed = false
			for _, child in ipairs(scroll:GetChildren()) do
				local med = child:FindFirstChild("ArtMedallion")
				if med ~= nil then
					local artKey = med:GetAttribute("ArtKey")
					if artKey == "StarSlime" and med:GetAttribute("ArtUndiscovered") == false then
						bagSlimeMed = true
					elseif artKey == "FrostCracker" and med:GetAttribute("ArtUndiscovered") == false then
						bagUpgradeMed = true
					end
				end
			end
			assert(bagSlimeMed, "Bag renders discovered StarSlime ArtMedallion")
			assert(bagUpgradeMed, "Bag renders FrostCracker upgrade ArtMedallion")
		end

		if bagDrawer ~= nil then
			local origBagSize = bagDrawer.Size
			local origState = latestOwnerState
			local portraitItems = table.clone(mockItems)
			portraitItems["inc-1"] = {
				UID = "inc-1",
				SpeciesId = "NebulaFox",
				Variant = "Normal",
				State = "Incubating",
				AssignedSlot = "Incubator_1",
				MaturesAt = workspace:GetServerTimeNow() - 5,
				CreatedAt = 107,
			}
			local dtoPortrait: Types.OwnerStateDTO = {
				Revision = 99,
				Coins = 1500,
				BagCap = Constants.MAX_BAG_CAPACITY_UPGRADED,
				ReservedBagSlots = 0,
				StarterMeteorCompleted = true,
				Items = portraitItems,
				Slots = { Pen_1 = "pen-1", Incubator_1 = "inc-1" },
				Upgrades = { FrostCracker = true, Incubator_2 = true, BagCap_20 = true },
				DiscoveredSpecies = { StarSlime = true, NebulaFox = true, SolarGolem = true },
			}
			bagDrawer.Size = UDim2.fromOffset(300, 360)
			latestOwnerState = dtoPortrait
			rebuildBagContents(false)
			waitForBagSettled()

			local checkedHatched = false
			local checkedPod = false
			local checkedHatch = false
			for _, child in ipairs(scroll:GetChildren()) do
				if child:IsA("Frame") then
					local titleLbl = child:FindFirstChild("RowTitle") :: TextLabel?
					local subLbl = child:FindFirstChild("RowSubtitle") :: TextLabel?
					local placeBtn = child:FindFirstChild("PlaceBtn") :: TextButton?
					local sellBtn = child:FindFirstChild("SellBtn") :: TextButton?
					local incBtn = child:FindFirstChild("IncubateBtn") :: TextButton?
					local hatchBtn = child:FindFirstChild("HatchBtn") :: TextButton?
					if placeBtn ~= nil and sellBtn ~= nil and titleLbl ~= nil and subLbl ~= nil then
						assert(child.AbsoluteSize.Y >= 110, "Portrait Hatched row expands to stacked height")
						assert(titleLbl.AbsoluteSize.X >= 180 and subLbl.AbsoluteSize.X >= 180, "Portrait Hatched text keeps >= 180px width")
						assert(placeBtn.AbsoluteSize.Y >= 44 and sellBtn.AbsoluteSize.Y >= 44, "Portrait Place/Sell buttons keep >= 44px touch height")
						local subBottom = subLbl.AbsolutePosition.Y + subLbl.AbsoluteSize.Y
						assert(placeBtn.AbsolutePosition.Y >= subBottom and sellBtn.AbsolutePosition.Y >= subBottom, "Portrait Place/Sell sit below subtitle")
						assert((placeBtn.AbsolutePosition.X + placeBtn.AbsoluteSize.X) <= sellBtn.AbsolutePosition.X, "Portrait Place/Sell do not overlap")
						checkedHatched = true
					elseif incBtn ~= nil and titleLbl ~= nil and subLbl ~= nil then
						assert(incBtn.AbsoluteSize.Y >= 44, "Portrait Incubate button keeps >= 44px touch height")
						assert(titleLbl.AbsoluteSize.X >= 180, "Portrait Pod title keeps >= 180px width")
						assert(incBtn.AbsolutePosition.Y >= (subLbl.AbsolutePosition.Y + subLbl.AbsoluteSize.Y), "Portrait Incubate sits below subtitle")
						checkedPod = true
					elseif hatchBtn ~= nil and titleLbl ~= nil and subLbl ~= nil then
						assert(hatchBtn.AbsoluteSize.Y >= 44, "Portrait Hatch button keeps >= 44px touch height")
						assert(hatchBtn.AbsolutePosition.Y >= (subLbl.AbsolutePosition.Y + subLbl.AbsoluteSize.Y), "Portrait Hatch sits below subtitle")
						checkedHatch = true
					end
				end
			end
			assert(checkedHatched and checkedPod and checkedHatch, "Portrait Bag test verified Hatched, Pod, and Hatch rows")

			bagDrawer.Size = origBagSize
			latestOwnerState = origState
			rebuildBagContents(false)
			waitForBagSettled()
		end

		-- Verify server-acknowledged navigation only confirms arrival on Ok=true and honors 2.0s client cooldown
		lastNavRequestClock = -Constants.NAVIGATE_CLIENT_COOLDOWN_SECONDS
		pendingNavigate = false
		assert(
			UIController.InvokeNavigationForTest("Hub", function()
				return { Ok = false, Reason = "RateLimited" }
			end),
			"Test navigation dispatches when cooldown expired"
		)
		assert(
			toastLabel ~= nil
				and toastLabel.Text == "Travel cooling down — wait a moment!"
				and string.find(toastLabel.Text, "Arrived", 1, true) == nil,
			"RateLimited RequestNavigate must not show arrival confirmation toast"
		)

		lastNavRequestClock = -Constants.NAVIGATE_CLIENT_COOLDOWN_SECONDS
		assert(
			UIController.InvokeNavigationForTest("Hub", function()
				return { Ok = true, Target = "Hub" }
			end),
			"Hub navigation dispatches when server acknowledges Ok"
		)
		assert(
			toastLabel ~= nil and toastLabel.Text == "Arrived at Observatory Hub!",
			"Successful RequestNavigate shows arrival confirmation"
		)
		assert(
			not UIController.InvokeNavigationForTest("Ranch", function()
				error("Client cooldown must prevent rapid re-invoke before 2s elapsed")
			end),
			"Client cooldown blocks rapid re-invoke within 2.0s"
		)
		passed += 1

		-- 3. S4-02 Dedicated Field Guide Checklist (cosmetic-only discovery tracking, Coin-tick stability, Gamepad/mutual exclusion)
		assert(UIController.ToggleFieldGuide() == true, "ToggleFieldGuide opens FieldGuideDrawer")
		waitForGuideSettled()
		assert(not bagOpen and not settingsOpen and guideDrawer ~= nil and guideDrawer.Visible, "FieldGuide opens mutually exclusively")
		assert(guideProgressLabel ~= nil and string.find(guideProgressLabel.Text, "3 / 6", 1, true) ~= nil, "FieldGuide displays 3 / 6 discovered")

		local guideRebuildsBefore = guideRebuildCount
		local slimeCard = gScroll:FindFirstChild("GuideCard_StarSlime")
		local owlCard = gScroll:FindFirstChild("GuideCard_CometOwl")
		assert(slimeCard ~= nil and owlCard ~= nil, "FieldGuide renders all species cards")
		local slimeMed = slimeCard:FindFirstChild("ArtMedallion")
		local owlMed = owlCard:FindFirstChild("ArtMedallion")
		assert(
			slimeMed ~= nil and slimeMed:GetAttribute("ArtKey") == "StarSlime" and slimeMed:GetAttribute("ArtUndiscovered") == false,
			"FieldGuide renders discovered StarSlime ArtMedallion"
		)
		assert(
			owlMed ~= nil and owlMed:GetAttribute("ArtKey") == "CometOwl" and owlMed:GetAttribute("ArtUndiscovered") == true,
			"FieldGuide renders undiscovered CometOwl '?' ArtMedallion"
		)
		local hasRadiantText = false
		for _, ch in ipairs(slimeCard:GetChildren()) do
			if ch:IsA("TextLabel") and string.find(ch.Text, "Radiant", 1, true) ~= nil then
				hasRadiantText = true
			end
		end
		assert(hasRadiantText, "FieldGuide highlights Radiant specimen seen for StarSlime")
		local owlUnknownText = false
		for _, ch in ipairs(owlCard:GetChildren()) do
			if ch:IsA("TextLabel") and string.find(ch.Text, "??? [Legendary]", 1, true) ~= nil then
				owlUnknownText = true
			end
		end
		assert(owlUnknownText, "Undiscovered CometOwl remains concealed behind clue card")

		-- Coin-only state change must not rebuild Field Guide cards
		local dtoCoinTick: Types.OwnerStateDTO = {
			Revision = 4,
			Coins = 2200,
			BagCap = Constants.MAX_BAG_CAPACITY_UPGRADED,
			ReservedBagSlots = 0,
			StarterMeteorCompleted = true,
			Items = mockItems,
			Slots = { Pen_1 = "pen-1" },
			Upgrades = { FrostCracker = true, Incubator_2 = true, BagCap_20 = true },
			DiscoveredSpecies = { StarSlime = true, NebulaFox = true, SolarGolem = true },
		}
		latestOwnerState = dtoCoinTick
		refreshAllHUD(dtoCoinTick)
		RunService.RenderStepped:Wait()
		assert(guideRebuildCount == guideRebuildsBefore, "Coin-only update must not rebuild Field Guide")

		-- New species discovery updates Field Guide cleanly to 4 / 6
		local dtoDiscoverOwl: Types.OwnerStateDTO = {
			Revision = 5,
			Coins = 2200,
			BagCap = Constants.MAX_BAG_CAPACITY_UPGRADED,
			ReservedBagSlots = 0,
			StarterMeteorCompleted = true,
			Items = mockItems,
			Slots = { Pen_1 = "pen-1" },
			Upgrades = { FrostCracker = true, Incubator_2 = true, BagCap_20 = true },
			DiscoveredSpecies = { StarSlime = true, NebulaFox = true, SolarGolem = true, CometOwl = true },
		}
		latestOwnerState = dtoDiscoverOwl
		refreshAllHUD(dtoDiscoverOwl)
		waitForGuideSettled()
		assert(guideRebuildCount == guideRebuildsBefore + 1, "New species discovery rebuilds Field Guide")
		assert(guideProgressLabel ~= nil and string.find(guideProgressLabel.Text, "4 / 6", 1, true) ~= nil, "FieldGuide updates cleanly to 4 / 6")
		local revealedOwlCard = gScroll:FindFirstChild("GuideCard_CometOwl")
		assert(revealedOwlCard ~= nil, "CometOwl card present after discovery")
		local revealedOwlMed = revealedOwlCard:FindFirstChild("ArtMedallion")
		assert(
			revealedOwlMed ~= nil and revealedOwlMed:GetAttribute("ArtKey") == "CometOwl" and revealedOwlMed:GetAttribute("ArtUndiscovered") == false,
			"CometOwl ArtMedallion flips to discovered glyph after discovery"
		)
		local owlRevealedTitle = false
		for _, ch in ipairs(revealedOwlCard:GetChildren()) do
			if ch:IsA("TextLabel") and string.find(ch.Text, "Comet Owl [Legendary]", 1, true) ~= nil then
				owlRevealedTitle = true
			end
		end
		assert(owlRevealedTitle, "Newly discovered CometOwl reveals title & stats in Field Guide")
		assert(UIController.CloseDrawers() == true and not UIController.IsDrawerOpen(), "CloseDrawers cleanly closes FieldGuideDrawer")

		-- S4-04: Empty-ranch HUD hint gates on StarterMeteorCompleted
		local dtoEmptyEligible: Types.OwnerStateDTO = {
			Revision = 6,
			Coins = 0,
			BagCap = Constants.MAX_BAG_CAPACITY,
			ReservedBagSlots = 0,
			StarterMeteorCompleted = false,
			Items = {},
			Slots = {},
			Upgrades = {},
			DiscoveredSpecies = {},
		}
		latestOwnerState = dtoEmptyEligible
		refreshAllHUD(dtoEmptyEligible)
		assert(
			hintBarFrame ~= nil and hintBarFrame.Visible and hintLabel ~= nil and hintLabel.Text == "Rescue your glowing Starter Meteor!",
			"Eligible empty ranch shows starter meteor hint"
		)

		local dtoEmptyCompleted: Types.OwnerStateDTO = {
			Revision = 7,
			Coins = 40,
			BagCap = Constants.MAX_BAG_CAPACITY,
			ReservedBagSlots = 0,
			StarterMeteorCompleted = true,
			Items = {},
			Slots = {},
			Upgrades = {},
			DiscoveredSpecies = { StarSlime = true },
		}
		latestOwnerState = dtoEmptyCompleted
		refreshAllHUD(dtoEmptyCompleted)
		assert(
			hintBarFrame ~= nil
				and hintBarFrame.Visible
				and hintLabel ~= nil
				and hintLabel.Text == "Explore Ember Basin to crack an Ember Meteor!"
				and string.find(hintLabel.Text, "Starter Meteor", 1, true) == nil,
			"Completed empty ranch skips starter hint and points to Ember Basin"
		)

		-- S4-03 Soak Perf Stats overlay toggles cleanly with zero leftover RenderStepped listener when OFF
		assert(UIController.TogglePerfOverlay() == true and UIController.IsPerfOverlayOpen() == true, "TogglePerfOverlay opens Soak Perf Stats")
		assert(perfOverlayFrame ~= nil and perfOverlayFrame.Visible == true and perfRenderConn ~= nil, "PerfOverlay visible and sampling when ON")
		assert(perfLine2Label ~= nil and string.find(perfLine2Label.Text, "Vis:", 1, true) ~= nil and string.find(perfLine2Label.Text, "Met:", 1, true) ~= nil, "PerfOverlay Line2 renders Vis and Met counters")
		assert(perfToggleButton ~= nil and perfToggleButton.Text == "Soak Perf Stats: ON", "PerfToggleButton text updates to ON")
		assert(UIController.TogglePerfOverlay() == false and UIController.IsPerfOverlayOpen() == false, "TogglePerfOverlay closes cleanly")
		assert(perfOverlayFrame ~= nil and perfOverlayFrame.Visible == false and perfRenderConn == nil, "PerfOverlay disconnects RenderStepped cleanly when OFF")
		assert(perfToggleButton ~= nil and perfToggleButton.Text == "Soak Perf Stats: OFF", "PerfToggleButton text resets to OFF")
		passed += 1
	end)

	-- Restore pristine empty UI state before ClientInit starts live snapshot listener
	setPerfOverlayEnabled(false)
	bagRestoreToken += 1
	bagRestoreInFlight = false
	guideRestoreToken += 1
	guideRestoreInFlight = false
	currentInputMode = savedMode
	bagOpen = false
	guideOpen = false
	settingsOpen = false
	latestOwnerState = nil
	pendingSellConfirmUID = nil
	pendingSellConfirmExpiresAt = 0
	pendingNavigate = false
	lastNavRequestClock = -Constants.NAVIGATE_CLIENT_COOLDOWN_SECONDS
	toastToken += 1
	if toastLabel ~= nil then
		toastLabel.Visible = false
		toastLabel.Text = ""
	end
	lastBagStructureSignature = nil
	lastFocusedBagKey = nil
	bagRebuildCount = 0
	bagButtonsByKey = {}
	upgradeBuyButtons = {}
	feedButtonsBySlot = {}
	frostLureButton = nil
	activeTimerBindings = {}
	firstBagSelectable = nil
	lastGuideStructureSignature = nil
	lastFocusedGuideKey = nil
	guideRebuildCount = 0
	guideButtonsByKey = {}
	firstGuideSelectable = nil
	if bagCapacityLabel ~= nil then
		bagCapacityLabel.Text = "Bag: 0/10 committed"
	end
	if guideProgressLabel ~= nil then
		guideProgressLabel.Text = "Discovered: 0 / 6  •  Cosmetic Checklist"
	end
	if guideProgressFill ~= nil then
		guideProgressFill.Size = UDim2.fromScale(0, 1)
	end
	GuiService.SelectedObject = nil
	for _, child in ipairs(scroll:GetChildren()) do
		if not child:IsA("UIListLayout") and not child:IsA("UIPadding") then
			child:Destroy()
		end
	end
	scroll.CanvasPosition = Vector2.zero
	scroll.CanvasSize = UDim2.new(0, 0, 0, 0)
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.None
	for _, child in ipairs(gScroll:GetChildren()) do
		if not child:IsA("UIListLayout") and not child:IsA("UIPadding") then
			child:Destroy()
		end
	end
	gScroll.CanvasPosition = Vector2.zero
	gScroll.CanvasSize = UDim2.new(0, 0, 0, 0)
	gScroll.AutomaticCanvasSize = Enum.AutomaticSize.None
	if coinsLabel ~= nil then
		coinsLabel.Text = "0 Coins"
	end
	if rateLabel ~= nil then
		rateLabel.Text = "+0 Coins/s"
	end
	if bagLabel ~= nil then
		bagLabel.Text = "Bag: 0/10"
		bagLabel.TextColor3 = PALETTE.TextCream
	end
	if hintBarFrame ~= nil then
		hintBarFrame.Visible = true
	end
	if hintLabel ~= nil then
		hintLabel.Text = "Connecting to your Starfall Ranch..."
		hintLabel.TextColor3 = PALETTE.StarlightGold
	end
	updateActionButtonsText()
	applyDrawerVisibility(nil, nil)
	applyResponsiveTopLayout()

	if not testOk then
		error(testErr)
	end

	return passed
end

return UIController
