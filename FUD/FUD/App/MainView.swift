import SwiftUI

struct MainView: View {
  @StateObject private var controller = ServerController.shared
  // Which device's card is showing its inline disconnect confirmation, keyed
  // by DeviceGroup.id. Not a system `.alert` - see the comment on CCard's
  // confirmation row for why.
  @State private var confirmingGroupID: String?
  @State private var showManualAdd = false
  @State private var manualIP = ""
  @State private var pinEntry = ""

  var body: some View {
    VStack(spacing: 20) {
      HStack {
        Text("FUD").font(.largeTitle).bold()
        Circle().fill(Color.green).frame(width: 7, height: 7)
        Text("Активен").font(.callout).foregroundColor(.secondary)
        Spacer()
        // NSApp.terminate rather than exit(): it runs applicationWillTerminate,
        // which is what synchronously tears the virtual displays down. Killing
        // the process any other way leaves them on the Mac.
        Button("Выйти") { NSApp.terminate(nil) }
      }
      ScrollView { devicesSection }
    }.padding(20).frame(minWidth: 550, minHeight: 500, maxHeight: 640)
      .onChange(of: controller.showPINEntry) { shown in
        if !shown { pinEntry = "" }
      }
  }

  // Switching backends moves every screen that already exists, so this is a
  // real action rather than a stored setting - hence the explicit call instead
  // of a binding into `displayProvider`.
  //
  //  private var displayProviderRow: some View {
  //    VStack(alignment: .leading, spacing: 4) {
  //      HStack(spacing: 8) {
  //        Image(systemName: "display").foregroundColor(.secondary)
  //        Text("Экраны").font(.caption).foregroundColor(.secondary)
  //        Picker(
  //          "",
  //          selection: Binding(
  //            get: { controller.displayProvider },
  //            set: { controller.switchDisplayProvider(to: $0) })
  //        ) {
  //          ForEach(DisplayProvider.allCases) { p in
  //            Text(p.label).tag(p)
  //          }
  //        }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 260)
  //        Spacer()
  //      }
  //      Text(controller.displayProvider.detail).font(.caption2).foregroundColor(.secondary)
  //    }
  //  }

  // One card per device, driven by its link state: discovered -> connecting
  // -> PIN entry (inside the same card) -> streaming, plus the disconnect
  // confirmation. The order is the order devices first appeared and never
  // changes with state - a card that jumps on connect reads as a bug.
  private var devicesSection: some View {
    return VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 10) {
        Text("Устройства").font(.headline)
        Text("\(deviceRows.count)").font(.caption).foregroundColor(.secondary)
        Spacer()
        Button {
          withAnimation(.easeInOut(duration: 0.15)) { showManualAdd.toggle() }
        } label: {
          Label(
            "Добавить вручную",
            systemImage: showManualAdd ? "minus.circle" : "plus.circle"
          ).font(.callout)
        }.buttonStyle(.plain).foregroundColor(.blue)
      }
      if showManualAdd {
        manualAddRow.transition(.opacity.combined(with: .move(edge: .top)))
      }
      // Dial failures used to be invisible (lastError was set but never
      // shown) - "Подключить doesn't work first try" was exactly that.
      if let err = controller.lastError {
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle").foregroundColor(.orange)
          Text(err).font(.caption).foregroundColor(.secondary).lineLimit(2)
          Spacer()
          Button("Скрыть") { controller.lastError = nil }
            .buttonStyle(.plain).foregroundColor(.blue)
        }
        .padding(10).background(Color.orange.opacity(0.12)).cornerRadius(8)
      }
      if deviceRows.isEmpty {
        emptyState(
          "Устройства появятся здесь сами, как только окажутся в сети.",
          icon: "ipad.and.iphone")
      } else {
        ForEach(deviceRows) { row in
          if let group = row.group {
            cardFor(group: group, announced: row.announced)
          } else if let c = row.announced {
            discoveredCard(c)
          }
        }
      }
    }
  }

  // One card per *device*: the client keeps one TCP link per server IP
  // (USB + Wi-Fi), which used to show up as two devices.
  //
  // Iterate the groups themselves, never their indices. `deviceRows` is
  // computed, and SwiftUI evaluates the ForEach data and each row's closure
  // at different points in a transaction - so an index captured from one
  // evaluation could address a *shorter* array on the next one (a client
  // disconnecting between the two), which trapped with "Index out of range"
  // and took the whole app down.
  @ViewBuilder
  private func cardFor(group: DeviceGroup, announced: AnnouncedClient?) -> some View {
    let members = group.clients
    if let primary =
      members.first(where: { $0.state == .streaming })
      ?? members.first(where: { $0.state == .authenticated }) ?? members.first
    {
      CCard(
        client: primary, links: linkLabel(for: members), controller: controller,
        // Until the `device` message lands, the announced name is all we
        // have - the card must not read "Неизвестно" while connecting.
        nameOverride: primary.device == nil
          ? (announced?.name ?? controller.announcedName(for: group.id)) : nil,
        confirmingDisconnect: confirmingGroupID == group.id,
        pinPending: controller.showPINEntry && controller.pinEntryDeviceUUID == group.id,
        pinEntry: $pinEntry,
        onSettings: {
          if let s = controller.sessions[primary.id] {
            WindowManager.shared.openSettings(for: s, controller: controller)
          }
        },
        onDisconnect: {
          if members.contains(where: { $0.state == .streaming }) {
            confirmingGroupID = group.id
          } else {
            members.forEach { controller.disconnectClient($0) }
          }
        },
        onConfirmDisconnect: {
          members.forEach { controller.disconnectClient($0) }
          confirmingGroupID = nil
        },
        onCancelDisconnect: { confirmingGroupID = nil },
        onSubmitPIN: { submitPIN() },
        onCancelPIN: { controller.cancelV4PIN(); pinEntry = "" })
    }
  }

  // mDNS-only device: no link yet, so the one action is dialling out. While
  // a connect is in flight the card switches to a live "Подключение…" -
  // from the first tap on, not after the multi-second DNS resolve.
  private func discoveredCard(_ c: AnnouncedClient) -> some View {
    let pending = controller.pendingAnnounced[c.uuid] != nil
    return HStack(spacing: 12) {
      Image(systemName: (c.info?.model.lowercased().contains("ipad") ?? true) ? "ipad" : "iphone")
        .font(.title2).foregroundColor(.secondary).frame(width: 32)
      VStack(alignment: .leading, spacing: 2) {
        Text(c.name).font(.subheadline).bold()
        HStack(spacing: 6) {
          Circle().fill(pending ? Color.orange : Color.blue).frame(width: 7, height: 7)
          if pending {
            Text("Подключение…")
              .font(.caption).foregroundColor(.secondary)
          } else {
            Text("Готов к подключению (\(transportHint(for: c)))")
              .font(.caption).foregroundColor(.secondary)
          }
        }
      }
      Spacer()
      if pending {
        ProgressView().scaleEffect(0.7).frame(width: 20, height: 20)
        Button(action: { controller.cancelConnect(uuid: c.uuid) }) {
          Image(systemName: "xmark.circle.fill").foregroundColor(.red).font(.title3)
        }.buttonStyle(.plain)
      } else {
        Button("Подключить") { controller.connect(toAnnounced: c) }
          .buttonStyle(SBStyle(destructive: false))
      }
    }.padding(12).background(Color.gray.opacity(0.1)).cornerRadius(10)
  }

  // USB when the address itself is link-local (manual add by cable IP).
  // Otherwise Wi-Fi, with USB added when the client also reported a cable
  // interface - "reachable over", not "this exact announcement came over".
  private func transportHint(for c: AnnouncedClient) -> String {
    if c.name.hasPrefix("169.254.") { return "USB" }
    return c.hasUSB ? "Wi-Fi, USB" : "Wi-Fi"
  }

  private func submitPIN() {
    controller.submitV4PIN(pinEntry)
    pinEntry = ""
  }

  // Manual fallback for when mDNS does not reach the device (filtered
  // multicast, another subnet). Hidden until "Добавить вручную" toggles it;
  // right-aligned under that button, field and button pinned to one height
  // (a plain field style, so the focus ring can't grow it mid-row).
  private var manualAddRow: some View {
    HStack(spacing: 8) {
      Spacer()
      TextField("IP-адрес устройства", text: $manualIP)
        .textFieldStyle(.plain)
        .padding(.horizontal, 8)
        .frame(width: 200, height: 28)
        .background(Color.gray.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.35)))
        .onSubmit { addManual() }
      Button("Добавить") { addManual() }
        .buttonStyle(SBStyle(destructive: false, height: 28))
        .disabled(manualIP.trimmingCharacters(in: .whitespaces).isEmpty)
    }
  }

  private func addManual() {
    controller.connect(toIP: manualIP)
    manualIP = ""
  }

  // One look for the empty list - same padding, same background, icon
  // optional. LocalizedStringKey, not String: Text(String) never looks
  // anything up, so a String parameter would render Russian for everyone.
  private func emptyState(_ text: LocalizedStringKey, icon: String? = nil) -> some View {
    VStack(spacing: 10) {
      if let icon {
        Image(systemName: icon).font(.system(size: 40)).foregroundColor(.secondary)
      }
      Text(text).font(.callout).foregroundColor(.secondary).multilineTextAlignment(.center)
    }
    .frame(maxWidth: .infinity).padding(40)
    .background(Color.gray.opacity(0.05)).cornerRadius(10)
  }

  // Identified by the device UUID rather than by position, so SwiftUI keeps
  // matching a row to the same device as the list changes underneath it.
  struct DeviceGroup: Identifiable {
    let id: String
    let clients: [ConnectedClient]
  }

  private var deviceGroups: [DeviceGroup] {
    var order: [String] = []
    var map: [String: [ConnectedClient]] = [:]
    for c in controller.connectedClients {
      let key = c.deviceUUID ?? c.id.uuidString
      if map[key] == nil { order.append(key) }
      map[key, default: []].append(c)
    }
    return order.compactMap { key in
      map[key].map { DeviceGroup(id: key, clients: $0) }
    }
  }

  // One list entry per device, announced-only or with links. Ordered by
  // first appearance - the announcement's firstSeen, or the first link's
  // connectedAt when we dialled out without one - and never re-sorted, so
  // cards don't jump as states change.
  struct DeviceRow: Identifiable {
    let id: String
    let seenAt: Date
    let group: DeviceGroup?
    let announced: AnnouncedClient?
  }

  private var deviceRows: [DeviceRow] {
    var rows: [String: DeviceRow] = [:]
    for c in controller.availableClients {
      rows[c.uuid] = DeviceRow(id: c.uuid, seenAt: c.firstSeen, group: nil, announced: c)
    }
    // Mid-connect devices with no link yet: an announced card whose
    // announcement momentarily vanished, or a manual add-by-IP, which never
    // had an announcement. Either way the card must show "Подключение…"
    // instead of disappearing until the first link is up.
    for (uuid, ann) in controller.pendingAnnounced where rows[uuid] == nil {
      rows[uuid] = DeviceRow(id: uuid, seenAt: ann.firstSeen, group: nil, announced: ann)
    }
    for g in deviceGroups {
      let t = g.clients.map(\.connectedAt).min() ?? Date()
      if let r = rows[g.id] {
        rows[g.id] = DeviceRow(
          id: g.id, seenAt: min(r.seenAt, t), group: g, announced: r.announced)
      } else {
        rows[g.id] = DeviceRow(id: g.id, seenAt: t, group: g, announced: nil)
      }
    }
    return rows.values.sorted { $0.seenAt < $1.seenAt }
  }

  private func linkLabel(for group: [ConnectedClient]) -> String {
    var seen: [String] = []
    for c in group {
      // "Unknown" is no information; don't print it.
      let l = c.connectionType.contains("USB") ? "USB" : c.connectionType
      if l != "Unknown", !seen.contains(l) { seen.append(l) }
    }
    return seen.joined(separator: ", ")
  }
}

struct CCard: View {
  @ObservedObject var client: ConnectedClient
  let links: String
  let controller: ServerController
  var nameOverride: String? = nil
  let confirmingDisconnect: Bool
  var pinPending: Bool = false
  var pinEntry: Binding<String>?
  var onSettings: () -> Void
  var onDisconnect: () -> Void
  var onConfirmDisconnect: () -> Void
  var onCancelDisconnect: () -> Void
  var onSubmitPIN: () -> Void = {}
  var onCancelPIN: () -> Void = {}
  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        // Blue is reserved for actions (buttons); the device icon is a label.
        Image(systemName: icon).font(.title2).foregroundColor(.secondary).frame(width: 32)
        VStack(alignment: .leading, spacing: 2) {
          Text(nameOverride ?? client.name).font(.subheadline).bold()
          HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(summaryLine).font(.caption).foregroundColor(.secondary).lineLimit(1)
          }
        }
        Spacer()
        HStack(spacing: 8) {
          if client.state == .authenticated || client.state == .streaming {
            Button(action: onSettings) { Image(systemName: "gear").font(.title3) }.buttonStyle(
              .plain
            )
            .foregroundColor(.blue)
          }
          Button(action: onDisconnect) {
            Image(systemName: "xmark.circle.fill").foregroundColor(.red).font(.title3)
          }.buttonStyle(.plain)
        }
      }
      // v4 pairing, inline in the card that asked for it: the PIN is on the
      // CLIENT's screen. Inline rather than a sheet/alert: MenuBarExtra's
      // popover window doesn't reliably host modal presentations (the same
      // reason the disconnect confirmation below is not a system `.alert` -
      // a tap anywhere could dismiss it without its action ever firing).
      if pinPending, let pinEntry {
        Divider().padding(.vertical, 8)
        HStack(spacing: 14) {
          VStack(alignment: .leading, spacing: 2) {
            Text("PIN с экрана устройства:").font(.caption).foregroundColor(.secondary)
            TextField("0000", text: pinEntry)
              .textFieldStyle(.roundedBorder)
              .font(.system(.title2, design: .monospaced))
              .frame(width: 100)
              .onSubmit(onSubmitPIN)
          }
          Spacer()
          Button("Отмена", action: onCancelPIN).buttonStyle(.plain).foregroundColor(.blue)
          Button("OK", action: onSubmitPIN).buttonStyle(SBStyle(destructive: false))
        }
      }
      if confirmingDisconnect {
        Divider().padding(.vertical, 8)
        HStack(spacing: 14) {
          Text("Остановить активный стрим и отключить устройство?")
            .font(.caption).foregroundColor(.secondary)
          Spacer()
          Button("Отмена") { onCancelDisconnect() }.buttonStyle(.plain).foregroundColor(.blue)
          Button("Отключить") { onConfirmDisconnect() }.buttonStyle(SBStyle(destructive: true))
        }
      }
    }.padding(12).background(Color.gray.opacity(0.1)).cornerRadius(10)
  }
  // Model/resolution, status, links and live fps used to each get their own
  // line - three lines of chrome per card added up fast with several devices
  // connected. One joined caption line under the name instead.
  private var summaryLine: String {
    var parts: [String] = [client.state.displayName]
    if let d = client.device {
      parts.append("\(d.deviceModel) \(d.info.screen.pixelWidth)×\(d.info.screen.pixelHeight)")
    }
    if !links.isEmpty { parts.append(links) }
    if let s = client.lastStats, client.state == .streaming {
      parts.append(s.fps > 0 ? "\(s.fps)fps" : "— fps")
    }
    // Which pipe the video actually rides - the TCP link list above doesn't
    // say anything about UDP.
    if client.state == .streaming, let udp = client.udpConnectionType {
      parts.append(String(localized: "видео по \(udp)"))
    }
    return parts.joined(separator: " • ")
  }
  var icon: String {
    guard let m = client.device?.deviceModel.lowercased() else { return "display" }
    return m.contains("ipad") ? "ipad" : m.contains("iphone") ? "iphone" : "display"
  }
  var color: Color {
    switch client.state {
    case .streaming, .authenticated: return .green
    case .connecting, .authenticating: return .orange
    case .disconnected: return .red
    default: return .secondary
    }
  }
}

struct SBStyle: ButtonStyle {
  let destructive: Bool
  // Fixed-height variant so a button can be lined up with a TextField next
  // to it; nil keeps the original padding-driven sizing.
  var height: CGFloat? = nil
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .frame(height: height)
      .padding(.horizontal, 14)
      .padding(.vertical, height == nil ? 7 : 0)
      .background(destructive ? Color.red : Color.blue).foregroundColor(.white).cornerRadius(6)
      .opacity(configuration.isPressed ? 0.8 : 1)
  }
}

extension UUID: @retroactive Identifiable { public var id: UUID { self } }
