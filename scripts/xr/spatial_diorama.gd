class_name SpatialDiorama
extends Node3D
## Apple Vision Pro spatial diorama rig for Cloudline levels and arenas.
##
## Instance `res://scenes/xr/spatial_diorama.tscn` under a level or arena root. On Apple Vision Pro it:
## - initializes the `visionOS` XRInterface with alpha-blend passthrough so islands float in your room,
## - scales the world into a tabletop miniature via `XROrigin3D.world_scale` without changing physics units,
## - strips sky/clouds and pauses flat 2D overlays (and any hidden SubViewports inside them),
## - steers the robot relative to your gaze and glides the diorama smoothly as the robot travels,
## - tracks both hands (`XRHandTracker`) so you can pinch-grab and move the robot or grab and throw enemies,
## - applies headset-specific rendering and physics budgets to hold smooth stereo frame rates.
## On Mac, iPad, and iPhone it stays inactive so the flat game plays untouched.

const VISIONOS := "visionOS"
## Physics layers a pinch can grab: player (layer 2), enemy_body (layer 3), and enemy_hurt (layer 4).
const GRAB_MASK := 2 | 4 | 8
## Approximate real-world wrist-to-middle-fingertip span in meters, used for runtime unit calibration.
const HAND_SPAN := 0.18
const TIER_META := &"xr_idle_prev"

@export_group("Diorama")
## World units per real meter. 40 turns the 1.6 m robot into a 4 cm toy and a 12 m island into a 30 cm tabletop piece.
@export var world_scale: float = 40.0
## Distance ahead of your eyes (real meters) where the robot anchors on start and recenter.
@export var table_distance: float = 0.65
## Drop below eye level (real meters) where the robot anchors.
@export var table_drop: float = 0.4
## Smoothly glide the diorama when the robot walks outside `follow_radius`.
@export var follow_player: bool = true
## Real meters the robot may wander from center before the diorama begins gliding.
@export var follow_radius: float = 0.3
@export var follow_speed: float = 2.5

@export_group("Hands")
## Grab detection radius around the thumb-index pinch point, in real meters.
@export var grab_radius: float = 0.05
## Pinch engage threshold (real meters between thumb tip and index tip).
@export var pinch_on: float = 0.02
## Pinch release threshold (hysteresis prevents jittery drops).
@export var pinch_off: float = 0.045
## Throw speed multiplier. Below 1.0 so diorama throws match the slower-feeling scaled gravity.
@export var throw_gain: float = 0.45
@export var enemy_max_throw: float = 45.0
@export var player_max_throw: float = 12.0
## Impact speed (world units/s) at which a thrown enemy is knocked out.
@export var knockout_speed: float = 10.0

@export_group("Backdrop")
## Scene node names under the level/arena root hidden in passthrough mode.
@export var hidden_nodes: PackedStringArray = PackedStringArray(["Clouds", "SkyGlow"])
## Optional: preview the stripped diorama backdrop when testing on a flat Mac/iPad screen.
@export var preview_backdrop_on_flat: bool = false
## Fallback background color when `preview_backdrop_on_flat` is enabled on a flat screen.
@export var flat_background: Color = Color(0.015, 0.02, 0.05)
## Hide 2D overlays (HUD, dialogue, pause menu, debug panels) and pause their SubViewports in XR.
@export var headset_hide_2d: bool = true

@export_group("Rendering")
## Sun shadows in the headset. Turn off if distant surfaces shimmer during head movement.
@export var headset_shadows: bool = true
## Directional shadow reach in world units around the active diorama area.
@export var headset_shadow_distance: float = 90.0
## Near clip plane in world units (0.5 = ~1.25 cm at 1:40 scale). Preserves depth precision on distant islands.
@export var headset_near: float = 0.5
## Stereo MSAA cap on Vision Pro (1 = 2x MSAA, 0 = disabled, 2 = 4x MSAA).
@export_enum("Disabled:0", "2x:1", "4x:2") var headset_msaa_3d: int = 1
## Visibility range for enemies in diorama view (world units; 0 = unlimited).
@export var headset_enemy_draw_distance: float = 180.0

@export_group("Performance")
## Enemies within this world-unit radius of the robot run full AI and physics; farther ones sleep.
@export var headset_enemy_wake_radius: float = 16.0
## Sleeping enemies within this radius still play their idle clip so the diorama feels alive. 0 disables.
@export var headset_enemy_animate_radius: float = 26.0
## Maximum simultaneous horde enemies in Vision Pro arena battles.
@export var headset_arena_active_cap: int = 28
## Physics ticks per second in the headset. 30 halves physics cost while physics interpolation keeps motion smooth.
@export var headset_physics_tps: int = 30
## Cap physics catch-up steps per frame so a slow frame cannot snowball into a multi-frame stall.
@export var headset_max_physics_steps: int = 3

var active: bool = false

var _xr: XRInterface
var _origin: XROrigin3D
var _camera: XRCamera3D
var _env: Environment
var _level: Node
var _player: Player
## Measured world units per real meter (`world_scale` once calibrated).
var _upm: float = 40.0
var _scale_from_hands: bool = false
var _anchor_local: Vector3 = Vector3.ZERO
var _anchored: bool = false
var _gliding: bool = false
## tracker_name -> hand state Dictionary.
var _hands: Dictionary = {}
## Thrown enemies in flight: {"body": EnemyBase, "vel": Vector3, "t": float}.
var _thrown: Array[Dictionary] = []
var _gravity: float = 20.0
var _saved_max_steps: int = -1
var _saved_tps: int = -1
var _saved_msaa: int = -1
## Cached enemies for the round-robin idle-animation ring.
var _crowd: Array[EnemyBase] = []
var _crowd_i: int = 0
## Hidden 2D overlays -> {"visible": bool, "process_mode": int}.
var _hidden_overlays: Dictionary = {}
## Paused SubViewports -> previous render_target_update_mode.
var _paused_subviewports: Dictionary = {}
## Reusable shape query for pinch grabbing (zero per-pinch allocations).
var _grab_shape: SphereShape3D
var _grab_query: PhysicsShapeQueryParameters3D


## Returns true when the visionOS XR interface exists and is (or can be) initialized.
static func spatial_available() -> bool:
	return _start_interface(XRServer.find_interface(VISIONOS))


static func _start_interface(xr: XRInterface) -> bool:
	if xr == null:
		return false
	return xr.is_initialized() or xr.initialize()


## Creates a temporary XROrigin3D + XRCamera3D on non-level scenes (such as TitleScreen) while the root
## viewport is held in stereo XR mode by an active visionOS session.
static func enter_title_xr(parent: Node, ref_cam: Camera3D) -> XRCamera3D:
	var origin := XROrigin3D.new()
	origin.name = "TitleXROrigin"
	origin.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	parent.add_child(origin)
	if ref_cam:
		origin.global_transform = Transform3D(Basis(Vector3.UP, ref_cam.global_rotation.y), ref_cam.global_position)
	var cam := XRCamera3D.new()
	cam.name = "TitleXRCamera"
	cam.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	origin.add_child(cam)
	cam.current = true
	return cam


## Exits XR mode cleanly on a viewport. Turning `use_xr` off alone leaves the viewport's stereo view count at 2,
## causing view-count mismatch errors until the viewport size is reapplied to reset it to 1 view.
static func leave_xr(vp: Viewport) -> void:
	if vp == null or not vp.use_xr:
		return
	vp.use_xr = false
	var px := Vector2i(vp.get_texture().get_size())
	if px.x > 0 and px.y > 0:
		RenderingServer.viewport_set_size(vp.get_viewport_rid(), px.x, px.y)


func _ready() -> void:
	_level = get_parent()
	_gravity = float(ProjectSettings.get_setting("physics/3d/default_gravity", 20.0))
	# Head pose and diorama gliding update every render frame (~90 Hz on Vision Pro). Physics interpolation (30/60 Hz)
	# would make the stereo view lag and judder, so keep the XR rig un-interpolated.
	physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	_grab_shape = SphereShape3D.new()
	_grab_query = PhysicsShapeQueryParameters3D.new()
	_grab_query.shape = _grab_shape
	_grab_query.collision_mask = GRAB_MASK
	_grab_query.collide_with_areas = true
	_grab_query.collide_with_bodies = true
	# Wait until the parent level/arena and Player finish their own _ready().
	_setup.call_deferred()


func _exit_tree() -> void:
	_restore_flat_viewport()
	if XRServer.tracker_added.is_connected(_on_tracker_added):
		XRServer.tracker_added.disconnect(_on_tracker_added)
	if XRServer.tracker_removed.is_connected(_on_tracker_removed):
		XRServer.tracker_removed.disconnect(_on_tracker_removed)


func _restore_flat_viewport() -> void:
	if not active:
		return
	active = false
	if _saved_max_steps > 0:
		Engine.max_physics_steps_per_frame = _saved_max_steps
	if _saved_tps > 0:
		Engine.physics_ticks_per_second = _saved_tps
	_restore_overlays()
	var vp := get_viewport()
	if vp:
		if _saved_msaa >= 0:
			vp.msaa_3d = _saved_msaa as Viewport.MSAA
		# Keep the root viewport in XR mode while the visionOS interface remains initialized so scene transitions
		# never trigger a 1-view/2-view mismatch; only leave XR mode once the interface has shut down.
		if _xr == null or not _xr.is_initialized():
			leave_xr(vp)
		vp.transparent_bg = false
	RenderingServer.set_default_clear_color(
			ProjectSettings.get_setting("rendering/environment/defaults/default_clear_color", Color(0.3, 0.3, 0.3)))


func _setup() -> void:
	_player = get_tree().get_first_node_in_group(&"player") as Player
	_xr = XRServer.find_interface(VISIONOS)
	active = _start_interface(_xr)
	if not active:
		if preview_backdrop_on_flat:
			_strip_backdrop()
		leave_xr(get_viewport())
		set_process(false)
		set_physics_process(false)
		return
	_strip_backdrop()
	_ensure_xr_nodes()
	_upm = world_scale
	_origin.world_scale = world_scale
	_camera.near = headset_near
	# Keep the camera guard running even when the tree is paused, and after scripts that might swap cameras.
	process_mode = Node.PROCESS_MODE_ALWAYS
	process_priority = 1000
	_camera.current = true
	get_viewport().use_xr = true
	_enable_passthrough()
	_quiet_flat_controls()
	_configure_diorama_rendering()
	_tune_performance()
	if headset_hide_2d:
		_hide_overlays()
	if _player:
		_player.camera_rig().lock_look(true)
	XRServer.tracker_added.connect(_on_tracker_added)
	XRServer.tracker_removed.connect(_on_tracker_removed)
	for tracker_name in XRServer.get_trackers(XRServer.TRACKER_HAND):
		_on_tracker_added(tracker_name, XRServer.TRACKER_HAND)
	for s in _xr.get_signal_list():
		if String(s["name"]) == "pose_recentered":
			_xr.connect(&"pose_recentered", _place_anchor.unbind((s["args"] as Array).size()))
	_place_anchor()
	# The initial head pose is often unavailable on frame 0; re-anchor shortly after tracking settles.
	await get_tree().create_timer(0.5).timeout
	if is_inside_tree() and active:
		_place_anchor()


func _ensure_xr_nodes() -> void:
	_origin = get_node_or_null("XROrigin3D") as XROrigin3D
	if _origin == null:
		_origin = XROrigin3D.new()
		_origin.name = "XROrigin3D"
		add_child(_origin)
	_origin.top_level = true
	_origin.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	_camera = _origin.get_node_or_null("XRCamera3D") as XRCamera3D
	if _camera == null:
		_camera = XRCamera3D.new()
		_camera.name = "XRCamera3D"
		_origin.add_child(_camera)
	_camera.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF


# ---------------- Backdrop and rendering ----------------

func _strip_backdrop() -> void:
	for n in hidden_nodes:
		var node := _level.find_child(n, true, false)
		if node is Node3D:
			(node as Node3D).visible = false
			node.process_mode = Node.PROCESS_MODE_DISABLED
	var we: WorldEnvironment = null
	for c in _level.get_children():
		if c is WorldEnvironment:
			we = c
			break
	if we == null or we.environment == null:
		return
	# Duplicate so we never mutate the shared .tres used by flat screens and the title scene.
	_env = we.environment.duplicate() as Environment
	_env.background_mode = Environment.BG_COLOR
	_env.background_color = flat_background
	_env.fog_enabled = false
	_env.volumetric_fog_enabled = false
	_env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	if _env.ambient_light_source != Environment.AMBIENT_SOURCE_COLOR:
		_env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	we.environment = _env


func _enable_passthrough() -> void:
	var modes: Array = _xr.get_supported_environment_blend_modes()
	if not XRInterface.XR_ENV_BLEND_MODE_ALPHA_BLEND in modes:
		return
	if not _xr.set_environment_blend_mode(XRInterface.XR_ENV_BLEND_MODE_ALPHA_BLEND):
		return
	get_viewport().transparent_bg = true
	RenderingServer.set_default_clear_color(Color(0, 0, 0, 0))
	if _env:
		_env.background_mode = Environment.BG_CLEAR_COLOR
		_env.background_color = Color(0, 0, 0, 0)
		# Bloom spills over transparent pixels as a milky haze in passthrough.
		_env.glow_enabled = false


## Disables touch controls and strips mouse/touch events from gameplay actions so system pinches never trigger
## flat-screen clicks (such as bowling the robot's head whenever you pinch to grab).
func _quiet_flat_controls() -> void:
	TouchPad.touch_mode = false
	var tc := get_node_or_null("/root/TouchControls")
	if tc is CanvasLayer:
		(tc as CanvasLayer).visible = false
	if tc:
		tc.process_mode = Node.PROCESS_MODE_DISABLED
	for action in InputMap.get_actions():
		for ev in InputMap.action_get_events(action):
			if ev is InputEventMouseButton or ev is InputEventScreenTouch:
				InputMap.action_erase_event(action, ev)


## Adjusts draw limits and shadow reach for the miniature diorama viewpoint.
func _configure_diorama_rendering() -> void:
	for g in _level.find_children("*", "GeometryInstance3D", true, false):
		var gi := g as GeometryInstance3D
		if gi.visibility_range_end > 0.0:
			gi.visibility_range_end = headset_enemy_draw_distance
	var sun := _level.get_node_or_null("Sun") as DirectionalLight3D
	if sun:
		sun.shadow_enabled = headset_shadows
		sun.directional_shadow_max_distance = headset_shadow_distance


func _tune_performance() -> void:
	var vp := get_viewport()
	if vp:
		_saved_msaa = vp.msaa_3d
		vp.msaa_3d = mini(vp.msaa_3d, headset_msaa_3d) as Viewport.MSAA
	_saved_max_steps = Engine.max_physics_steps_per_frame
	Engine.max_physics_steps_per_frame = headset_max_physics_steps
	_saved_tps = Engine.physics_ticks_per_second
	Engine.physics_ticks_per_second = headset_physics_tps
	if "enemy_wake_radius" in _level:
		_level.set("enemy_wake_radius", headset_enemy_wake_radius)
	if "active_cap" in _level:
		_level.set("active_cap", mini(int(_level.get("active_cap")), headset_arena_active_cap))
	for e in get_tree().get_nodes_in_group(&"enemy"):
		if e is EnemyBase:
			_crowd.append(e as EnemyBase)


## Sleeping enemies within `headset_enemy_animate_radius` keep playing their idle clip so nearby islands look
## alive without waking their AI or physics. Checked round-robin, 30 enemies per frame.
func _update_idle_ring() -> void:
	if headset_enemy_animate_radius <= 0.0 or _crowd.is_empty() or _player == null:
		return
	var pp := _player.global_position
	var r2 := headset_enemy_animate_radius * headset_enemy_animate_radius
	for k in mini(30, _crowd.size()):
		var e := _crowd[_crowd_i]
		_crowd_i = (_crowd_i + 1) % _crowd.size()
		if not is_instance_valid(e):
			continue
		var ap := e.get("_anim") as AnimationPlayer
		if ap == null:
			continue
		var tiered := e.has_meta(TIER_META)
		var want := e.dormant and e.alive and e.visible and e.global_position.distance_squared_to(pp) <= r2
		if want and not tiered:
			e.set_meta(TIER_META, ap.current_animation)
			var idle: Variant = e.get("clip_idle")
			if idle is String and ap.has_animation(idle):
				ap.play(idle, 0.2)
			ap.active = true
		elif tiered and not want:
			var prev := String(e.get_meta(TIER_META))
			e.remove_meta(TIER_META)
			if prev != "" and ap.has_animation(prev):
				ap.play(prev, 0.2)
			ap.active = not e.dormant


# ---------------- Flat overlays and hidden SubViewports ----------------

## Hides flat 2D overlays (CanvasLayers, root CanvasItems, Label3Ds) and disables any SubViewports nested
## inside them (such as the 3D dialogue portrait or LightingLab preview) so they never burn GPU time while hidden.
func _hide_overlays() -> void:
	var stack: Array[Node] = [get_tree().root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n != get_tree().root and _is_overlay(n):
			_hide_overlay(n)
			if n is CanvasLayer:
				_pause_subviewports_under(n)
				continue
		for c in n.get_children():
			stack.append(c)
	if not get_tree().node_added.is_connected(_on_node_added):
		get_tree().node_added.connect(_on_node_added)


func _is_overlay(n: Node) -> bool:
	if n is CanvasLayer or n is Label3D:
		return true
	return n is CanvasItem and n.get_parent() == get_tree().root


func _hide_overlay(n: Node) -> void:
	if _hidden_overlays.has(n):
		return
	var keep_processing := n.name == &"ScreenTransition" or n.name == &"Audio"
	_hidden_overlays[n] = {
		"visible": bool(n.get("visible")),
		"process_mode": n.process_mode,
		"disabled_process": not keep_processing,
	}
	n.set("visible", false)
	if not keep_processing:
		n.process_mode = Node.PROCESS_MODE_DISABLED
	if n.has_signal(&"visibility_changed"):
		n.connect(&"visibility_changed", _keep_hidden.bind(n))


func _pause_subviewports_under(root_node: Node) -> void:
	for sv in root_node.find_children("*", "SubViewport", true, false):
		var sub := sv as SubViewport
		if not _paused_subviewports.has(sub):
			_paused_subviewports[sub] = sub.render_target_update_mode
			sub.render_target_update_mode = SubViewport.UPDATE_DISABLED


func _keep_hidden(n: Node) -> void:
	if not active:
		return
	if is_instance_valid(n) and bool(n.get("visible")):
		if _hidden_overlays.has(n):
			(_hidden_overlays[n] as Dictionary)["visible"] = true
		n.set_deferred("visible", false)


func _on_node_added(n: Node) -> void:
	if not active:
		return
	if _is_overlay(n):
		_hide_overlay(n)
		if n is CanvasLayer:
			_pause_subviewports_under(n)


func _restore_overlays() -> void:
	if get_tree() and get_tree().node_added.is_connected(_on_node_added):
		get_tree().node_added.disconnect(_on_node_added)
	for sv in _paused_subviewports:
		if is_instance_valid(sv):
			(sv as SubViewport).render_target_update_mode = int(_paused_subviewports[sv]) as SubViewport.UpdateMode
	_paused_subviewports.clear()
	for n in _hidden_overlays:
		if not is_instance_valid(n):
			continue
		var cb := Callable(self, "_keep_hidden").bind(n)
		if n.has_signal(&"visibility_changed") and n.is_connected(&"visibility_changed", cb):
			n.disconnect(&"visibility_changed", cb)
		var state: Dictionary = _hidden_overlays[n]
		if bool(state["disabled_process"]):
			n.process_mode = int(state["process_mode"]) as Node.ProcessMode
		n.set("visible", bool(state["visible"]))
	_hidden_overlays.clear()


# ---------------- Diorama placement and follow ----------------

## Anchors the robot `table_distance` ahead of your eyes and `table_drop` below them.
func _place_anchor() -> void:
	if _camera == null:
		return
	var head := _camera.transform
	if not _scale_from_hands:
		_guess_scale_from_head(head.origin)
	var fwd := -head.basis.z
	fwd.y = 0.0
	if fwd.length_squared() < 0.0001:
		fwd = Vector3.FORWARD
	fwd = fwd.normalized()
	_anchor_local = head.origin + fwd * table_distance * _upm + Vector3.DOWN * table_drop * _upm
	_anchored = true
	_gliding = false
	_origin.global_position = _focus() - _origin.global_basis * _anchor_local


## A head 0.6–2.4 units above the origin implies real meters (`world_scale` not applied to local pose).
func _guess_scale_from_head(head_local: Vector3) -> void:
	var h := absf(head_local.y)
	_upm = 1.0 if h > 0.6 and h < 2.4 else world_scale


func _focus() -> Vector3:
	if _player == null:
		return Vector3.ZERO
	return _player.get_global_transform_interpolated().origin


func _process(delta: float) -> void:
	if not active:
		return
	if not is_instance_valid(_camera) or not _camera.is_inside_tree():
		_restore_flat_viewport()
		return
	if not _camera.current:
		_camera.current = true
	if get_tree().paused:
		return
	_steer_player()
	_follow(delta)
	_update_idle_ring()


## Keeps game-controller forward aligned with where you are looking across the tabletop.
func _steer_player() -> void:
	if _player == null:
		return
	var f := -_camera.global_basis.z
	f.y = 0.0
	if f.length_squared() < 0.0001:
		return
	_player.camera_rig().yaw = atan2(-f.x, -f.z)


func _follow(delta: float) -> void:
	if not follow_player or not _anchored or _player == null or _holding_anything():
		_gliding = false
		return
	var target := _focus() - _origin.global_basis * _anchor_local
	var off := target - _origin.global_position
	var r := follow_radius * _upm
	if not _gliding and (Vector2(off.x, off.z).length() > r or absf(off.y) > r * 0.6):
		_gliding = true
	if _gliding:
		_origin.global_position = _origin.global_position.lerp(target, 1.0 - exp(-follow_speed * delta))
		if off.length() < 0.02 * _upm:
			_gliding = false


# ---------------- Hand tracking (pinch grab & throw) ----------------

func _on_tracker_added(tracker_name: StringName, type: int) -> void:
	if type != XRServer.TRACKER_HAND:
		return
	var ht := XRServer.get_tracker(tracker_name) as XRHandTracker
	if ht == null:
		return
	_hands[tracker_name] = {
		"tracker": ht, "pinching": false, "target": null, "offset": Vector3.ZERO, "hist": [],
		"lost": 0.0, "k": 1.0, "m": 1.0, "calibrated": false,
	}


func _on_tracker_removed(tracker_name: StringName, type: int) -> void:
	if type != XRServer.TRACKER_HAND or not _hands.has(tracker_name):
		return
	_release(_hands[tracker_name])
	_hands.erase(tracker_name)


func _physics_process(delta: float) -> void:
	if not active or not _anchored or get_tree().paused:
		return
	for key in _hands:
		_update_hand(_hands[key], delta)
	_update_thrown(delta)


func _update_hand(h: Dictionary, delta: float) -> void:
	var ht := h["tracker"] as XRHandTracker
	if ht == null:
		return
	if not ht.has_tracking_data:
		if h["target"] != null:
			h["lost"] = float(h["lost"]) + delta
			if float(h["lost"]) > 0.25:
				_release(h)
				h["pinching"] = false
		return
	h["lost"] = 0.0
	_calibrate(h, ht)
	if not bool(h["calibrated"]):
		return
	var k: float = h["k"]
	var m: float = h["m"]
	var thumb := ht.get_hand_joint_transform(XRHandTracker.HAND_JOINT_THUMB_TIP).origin
	var index := ht.get_hand_joint_transform(XRHandTracker.HAND_JOINT_INDEX_FINGER_TIP).origin
	var gap_real := thumb.distance_to(index) / m
	var point := _origin.global_transform * ((thumb + index) * 0.5 * k)
	var was: bool = h["pinching"]
	var now: bool = gap_real < pinch_off if was else gap_real < pinch_on
	h["pinching"] = now
	if now and not was:
		_try_grab(h, point)
	elif not now and h["target"] != null:
		_release(h)
	if h["target"] != null:
		_drag(h, point)


## Determines hand-joint coordinate units once per hand:
## `k` converts raw joints to origin-local units; `m` converts raw distances to real meters.
func _calibrate(h: Dictionary, ht: XRHandTracker) -> void:
	if bool(h["calibrated"]):
		return
	var wrist := ht.get_hand_joint_transform(XRHandTracker.HAND_JOINT_WRIST).origin
	var tip := ht.get_hand_joint_transform(XRHandTracker.HAND_JOINT_MIDDLE_FINGER_TIP).origin
	var span := wrist.distance_to(tip)
	if span < HAND_SPAN * 0.4:
		return
	var k := 1.0
	var m := 1.0
	if span > HAND_SPAN * 3.0:
		# Joint positions already include world_scale.
		m = span / HAND_SPAN
	else:
		# Joint positions are in real meters; scale them if the camera pose is scaled.
		var cam := _camera.transform.origin
		if (wrist * world_scale).distance_to(cam) < wrist.distance_to(cam):
			k = world_scale
	h["k"] = k
	h["m"] = m
	h["calibrated"] = true
	var upm := k * m
	if not _scale_from_hands or absf(upm - _upm) > 0.25 * _upm:
		_scale_from_hands = true
		var changed := absf(upm - _upm) > 0.25 * _upm
		_upm = upm
		if changed:
			_place_anchor()


func _try_grab(h: Dictionary, point: Vector3) -> void:
	var body := _find_grabbable(point, grab_radius * _upm)
	if body == null:
		return
	h["target"] = body
	h["offset"] = body.global_position - point
	h["hist"] = []
	for i in range(_thrown.size() - 1, -1, -1):
		if _thrown[i]["body"] == body:
			_thrown.remove_at(i)
	body.set_physics_process(false)
	if body is CharacterBody3D:
		(body as CharacterBody3D).velocity = Vector3.ZERO
	if body is EnemyBase:
		(body as EnemyBase).play_anim("HitRecieve", 1.0, 0.05)
		(body as EnemyBase).play_anim("MonsterArmature|HitRecieve", 1.0, 0.05)
	_sfx(&"ui_select", -4.0)


func _find_grabbable(point: Vector3, radius: float) -> Node3D:
	_grab_shape.radius = radius
	_grab_query.transform = Transform3D(Basis.IDENTITY, point)
	var best: Node3D = null
	var best_d := INF
	for hit in get_world_3d().direct_space_state.intersect_shape(_grab_query, 24):
		var n := _grabbable_owner(hit["collider"] as Node)
		if n == null or _is_held(n):
			continue
		var d := n.global_position.distance_to(point)
		if d < best_d:
			best_d = d
			best = n
	return best


func _grabbable_owner(n: Node) -> Node3D:
	while n != null:
		if n is Player:
			return n as Node3D
		if n is EnemyBase:
			return n as Node3D if (n as EnemyBase).alive else null
		n = n.get_parent()
	return null


func _drag(h: Dictionary, point: Vector3) -> void:
	var body := h["target"] as Node3D
	if not is_instance_valid(body) or (body is EnemyBase and not (body as EnemyBase).alive):
		h["target"] = null
		return
	# Keep a held enemy limp even if the level's crowd pass wakes it.
	body.set_physics_process(false)
	body.global_position = point + (h["offset"] as Vector3)
	body.reset_physics_interpolation()
	var hist: Array = h["hist"]
	var now := Time.get_ticks_usec() / 1000000.0
	hist.append([now, point])
	while hist.size() > 2 and now - float(hist[0][0]) > 0.1:
		hist.pop_front()


func _release(h: Dictionary) -> void:
	var body := h["target"] as Node3D
	h["target"] = null
	if not is_instance_valid(body):
		return
	var vel := _throw_velocity(h["hist"])
	if body == _player:
		_player.velocity = vel.limit_length(player_max_throw)
		_player.reset_physics_interpolation()
		_player.set_physics_process(true)
	elif body is EnemyBase:
		_thrown.append({"body": body, "vel": vel.limit_length(enemy_max_throw), "t": 0.0})


func _throw_velocity(hist: Array) -> Vector3:
	if hist.size() < 2:
		return Vector3.ZERO
	var dt := float(hist[-1][0]) - float(hist[0][0])
	if dt < 0.01:
		return Vector3.ZERO
	var d: Vector3 = (hist[-1][1] as Vector3) - (hist[0][1] as Vector3)
	return d / dt * 1.3 * throw_gain


func _is_held(n: Node) -> bool:
	for key in _hands:
		if _hands[key]["target"] == n:
			return true
	return false


func _holding_anything() -> bool:
	for key in _hands:
		if _hands[key]["target"] != null:
			return true
	return false


# ---------------- Thrown enemies ----------------

func _update_thrown(delta: float) -> void:
	for i in range(_thrown.size() - 1, -1, -1):
		var t: Dictionary = _thrown[i]
		var e := t["body"] as EnemyBase
		if not is_instance_valid(e) or not e.alive:
			_thrown.remove_at(i)
			continue
		e.set_physics_process(false)
		var v: Vector3 = t["vel"]
		v.y -= _gravity * delta
		t["t"] = float(t["t"]) + delta
		var col := e.move_and_collide(v * delta)
		if col != null:
			var speed := v.length()
			var other := col.get_collider()
			if other is EnemyBase and (other as EnemyBase).alive and speed > knockout_speed * 0.5:
				_knock_out(other as EnemyBase, v)
			if speed > knockout_speed:
				_knock_out(e, v)
				_thrown.remove_at(i)
				continue
			if col.get_normal().y > 0.6:
				e.velocity = Vector3.ZERO
				e.set_physics_process(not e.dormant)
				_thrown.remove_at(i)
				continue
			v = v.slide(col.get_normal()) * 0.6
		t["vel"] = v
		if e.global_position.y < _kill_y() or float(t["t"]) > 8.0:
			_knock_out(e, v)
			_thrown.remove_at(i)


## Triggers the same defeat sequence as a bowled robot head: flash, paint splash, coin reward, and knockback fall.
func _knock_out(e: EnemyBase, v: Vector3) -> void:
	if not e.alive:
		return
	var flat := Vector3(v.x, 0.0, v.z)
	if flat.length_squared() < 0.01:
		flat = Vector3.FORWARD
	var proxy := Node3D.new()
	add_child(proxy)
	proxy.global_position = e.global_position - flat.normalized()
	e.health = 1
	e.take_head_hit(proxy)
	proxy.queue_free()
	e.set_physics_process(not e.dormant)


func _kill_y() -> float:
	var y: Variant = _level.get("kill_plane_y")
	return float(y) if y != null else -45.0


func _sfx(id: StringName, db: float) -> void:
	var a := get_node_or_null("/root/Audio")
	if a and a.has_method(&"play_ui"):
		a.play_ui(id, db)
