import CoreHaptics
import GameController
import UIKit

/// Keep a connected player's index across hot-plug events, even when a lower slot is vacated.
struct ControllerSlots<ID: Hashable> {
  private(set) var players = [ID: Int]()
  var mask: Int16 { players.values.reduce(Int16(0)) { $0 | (1 << $1) } }
  mutating func reconcile(_ connected: [ID]) -> (removed: [Int], added: [Int]) {
    let alive = Set(connected)
    let removed = players.filter { !alive.contains($0.key) }
    for (id, _) in removed { players[id] = nil }
    var added = [Int]()
    for id in connected where players[id] == nil {
      guard let slot = (0..<4).first(where: { !players.values.contains($0) }) else { break }
      players[id] = slot
      added.append(slot)
    }
    return (removed.values.sorted(), added)
  }
}

@MainActor
final class PadFeedback {
  private var engines = [GCHapticsLocality: CHHapticEngine]()
  private var players = [GCHapticsLocality: CHHapticAdvancedPatternPlayer]()
  private let hardware: GCDeviceHaptics
  init(_ hardware: GCDeviceHaptics) { self.hardware = hardware }
  func set(_ low: UInt16, _ high: UInt16) {
    if hardware.supportedLocalities.isSuperset(of: [.leftHandle, .rightHandle]) {
      play(.leftHandle, low, 0.15)
      play(.rightHandle, high, 0.85)
    } else {
      play(.default, max(low, high), 0.5)
    }
  }
  private func play(_ side: GCHapticsLocality, _ amount: UInt16, _ sharpness: Float) {
    if amount == 0 {
      try? players.removeValue(forKey: side)?.stop(atTime: 0)
      return
    }
    do {
      let level = Float(amount) / 65535
      if let player = players[side] {
        try player.sendParameters(
          [
            CHHapticDynamicParameter(
              parameterID: .hapticIntensityControl, value: level, relativeTime: 0)
          ], atTime: 0)
        return
      }
      guard let engine = engines[side] ?? hardware.createEngine(withLocality: side) else { return }
      engines[side] = engine
      try engine.start()
      let event = CHHapticEvent(
        eventType: .hapticContinuous,
        parameters: [
          .init(parameterID: .hapticIntensity, value: 1),
          .init(parameterID: .hapticSharpness, value: sharpness),
        ], relativeTime: 0, duration: 1)
      let pattern = try CHHapticPattern(events: [event], parameters: [])
      let player = try engine.makeAdvancedPlayer(with: pattern)
      player.loopEnabled = true
      player.loopEnd = 1
      try player.sendParameters(
        [
          CHHapticDynamicParameter(
            parameterID: .hapticIntensityControl, value: level, relativeTime: 0)
        ], atTime: 0)
      try player.start(atTime: 0)
      players[side] = player
    } catch {
      try? players.removeValue(forKey: side)?.stop(atTime: 0)
      engines.removeValue(forKey: side)?.stop(completionHandler: nil)
    }
  }
  func stop() {
    for player in players.values { try? player.stop(atTime: 0) }
    for engine in engines.values { engine.stop(completionHandler: nil) }
    players.removeAll()
    engines.removeAll()
  }
}

extension Session {
  var needsGamepad: Bool { controllerConnected && acceptsInput && !mapping.enabled }

  func refreshControllers() {
    updateControllers(GCController.controllers().compactMap(\.extendedGamepad))
  }

  func updateControllers(_ devices: [GCExtendedGamepad]) {
    controllerConnected = !devices.isEmpty
    if mapping.enabled {
      guard UIApplication.shared.applicationState == .active else { return }
      mapping.attach(devices)
    } else if needsGamepad && !requestedGamepad && (streaming || streamStarting) {
      // The host selects its native input backends when Sunshine starts.
      // Do not restart on disconnect or if the host declined a previous request.
      requestStream()
    } else {
      moon?.attachController()
    }
  }

  var controllerStatus: String {
    if mapping.enabled { return "手柄输入将按当前映射发送为键盘按键" }
    if moon?.canForward == true { return "原生手柄透传已就绪 · 最多 4 位玩家" }
    if streaming && !controllerConnected { return "连接手柄后自动申请原生透传" }
    if streamStarting && requestedGamepad { return "正在连接支持手柄透传的 Sunshine" }
    return "当前主机或串流内核未提供原生手柄透传"
  }
}

extension Moonlight {
  var canForward: Bool {
    owner?.acceptsInput == true && owner?.streaming == true && owner?.mapping.enabled == false
      && offer.gamepad && !stopped
  }
  func detachControllers() {
    for (slot, pad) in pads {
      pad.valueChangedHandler = nil
      feedback[slot]?.stop()
      mdPad(Int16(slot), 0, 0, 0, 0, 0, 0, 0, 0)
    }
    pads.removeAll()
    feedback.removeAll()
    slots = ControllerSlots()
  }
  func attachController() {
    guard canForward, UIApplication.shared.applicationState == .active else { return }
    let devices = GCController.controllers().compactMap(\.extendedGamepad)
    let oldMask = slots.mask
    let changes = slots.reconcile(devices.map(ObjectIdentifier.init))
    var remaining = oldMask
    for slot in changes.removed {
      pads.removeValue(forKey: slot)?.valueChangedHandler = nil
      feedback.removeValue(forKey: slot)?.stop()
      remaining &= ~(1 << slot)
      mdPad(Int16(slot), remaining, 0, 0, 0, 0, 0, 0, 0)
    }
    for pad in devices {
      guard let slot = slots.players[ObjectIdentifier(pad)], changes.added.contains(slot) else {
        continue
      }
      pads[slot] = pad
      if let haptics = pad.controller?.haptics { feedback[slot] = PadFeedback(haptics) }
      pad.valueChangedHandler = { [weak self] p, _ in
        let state = PadState(p)
        Task { @MainActor in
          guard let self, self.canForward, self.pads[slot] === p else { return }
          state.send(slot, self.slots.mask)
        }
      }
      PadState(pad).send(slot, slots.mask)
    }
  }
  func rumble(_ slot: Int, _ low: UInt16, _ high: UInt16) {
    guard canForward else { return }
    feedback[slot]?.set(low, high)
  }
}

struct PadState {
  let buttons: Int32
  let lt, rt: UInt8
  let lx, ly, rx, ry: Int16
  // Android uses Math.round(float), including ties toward positive infinity.
  static func axis(_ v: Float) -> Int16 {
    guard v.isFinite else { return 0 }
    return Int16(floor(Double(max(-1, min(1, v)) * 32767) + 0.5))
  }
  static func trigger(_ v: Float) -> UInt8 {
    v.isFinite ? UInt8((max(0, min(1, v)) * 255).rounded()) : 0
  }
  init(_ p: GCExtendedGamepad) {
    let keys: [GCControllerButtonInput?] = [
      p.dpad.up, p.dpad.down, p.dpad.left, p.dpad.right, p.buttonMenu, p.buttonOptions,
      p.leftThumbstickButton, p.rightThumbstickButton, p.leftShoulder, p.rightShoulder,
      p.buttonHome, nil, p.buttonA, p.buttonB, p.buttonX, p.buttonY,
    ]
    buttons = keys.enumerated().reduce(Int32(0)) { mask, entry in
      entry.element?.isPressed == true ? mask | (1 << entry.offset) : mask
    }
    lt = Self.trigger(p.leftTrigger.value)
    rt = Self.trigger(p.rightTrigger.value)
    lx = Self.axis(p.leftThumbstick.xAxis.value)
    ly = Self.axis(p.leftThumbstick.yAxis.value)
    rx = Self.axis(p.rightThumbstick.xAxis.value)
    ry = Self.axis(p.rightThumbstick.yAxis.value)
  }
  func send(_ player: Int, _ active: Int16) {
    mdPad(Int16(player), active, buttons, lt, rt, lx, ly, rx, ry)
  }
}
