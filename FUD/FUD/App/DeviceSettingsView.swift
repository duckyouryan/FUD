
import SwiftUI

/// Follows the *device*, not the TCP link that happened to be open when the
/// window was opened. A reconnect builds a new `ConnectedClient` and a new
/// `ClientSession`, and this window used to hold the dead pair: the device sat
/// there as "Отключено" until you closed the window and opened a new one.
///
/// A device that isn't connected right now keeps its settings window too - the
/// settings belong to the device and are stored per device, so there is nothing
/// about editing them that requires a live link. Only the live numbers go away.
struct DeviceSettingsWindow: View {
    let deviceID: String
    @ObservedObject var controller: ServerController
    @ObservedObject private var devices = DeviceManager.shared

    var body: some View {
        Group {
            if let d = device {
                // The editing state inside is a copy of the settings, taken in
                // init - so rebinding to a different session (or to none) has
                // to build a fresh view rather than reuse the old one's @State.
                DeviceSettingsView(device: d, session: currentSession, controller: controller)
                    .id(currentSession?.client.id)
            } else {
                Text("Устройство не найдено")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(60)
            }
        }
        .frame(width: DeviceSettingsMetrics.windowWidth)
    }

    /// The device's live link. A device can hold several (USB + Wi-Fi); the one
    /// that owns the stream is the one worth showing.
    private var currentSession: ClientSession? {
        let live = controller.sessions.values.filter { $0.device?.id == deviceID }
        return live.first { $0.client.state == .streaming }
            ?? live.first { $0.client.state == .authenticated }
            ?? live.first
    }

    private var device: KnownDevice? {
        currentSession?.device ?? devices.device(byId: deviceID)
    }
}

enum DeviceSettingsMetrics {
    /// Wider than tall on purpose: everything fits without scrolling and the
    /// window never has to be resized to be usable.
    static let windowWidth: CGFloat = 704
    /// Label column, right-aligned against the controls (as in the mock).
    static let labelWidth: CGFloat = 130
    /// Captions and hints wrap here rather than running the window's full width.
    static let hintWidth: CGFloat = 440
}

// Layout follows the handoff mock: three grouped cards (device / streaming /
// stats) with a rule between rows, one right-aligned label column shared by
// every row, and hints under the control they explain. Numbers are
// monospaced-digit so they don't jitter as they update once a second.
struct DeviceSettingsView: View {
    /// nil when the device isn't connected: the form still works, it just
    /// writes straight to the stored settings and shows no live numbers.
    let session: ClientSession?
    let controller: ServerController

    /// Local copy of the device, kept in step with `s` on every apply so the
    /// derived text (stream size, desktop size, aspect source) stays right even
    /// with no session to read it back from.
    @State private var dev: KnownDevice
    @State private var s: DeviceStreamSettings
    @State private var scaleText: String
    @State private var fpsText: String
    @State private var bitrateText: String
    @State private var workAreaText: String
    @State private var nameText: String
    @State private var aspectWText: String
    @State private var aspectHText: String
    /// Only shown once "Вручную" is picked in the frame-rate row.
    @State private var customFps: Bool

    private let labelWidth = DeviceSettingsMetrics.labelWidth

    init(device: KnownDevice, session: ClientSession?, controller: ServerController) {
        self.session = session
        self.controller = controller
        _dev = State(initialValue: device)
        let st = device.settings
        _s = State(initialValue: st)
        _scaleText = State(initialValue: String(format: "%.0f", st.scaleFactor * 100))
        _fpsText = State(initialValue: "\(st.fps)")
        _customFps = State(initialValue: !FpsPreset.covers(st.fps))
        _bitrateText = State(initialValue: String(format: "%g", Double(st.bitrate) / 1_000_000))
        _workAreaText = State(initialValue: String(format: "%.0f", st.displayScale * 100))
        _nameText = State(initialValue: device.customName ?? "")
        // In Авто the fields show what the ratio resolved to, so they are never
        // empty - the user can start from the current shape instead of a blank.
        let shape = device.aspectRatio
        _aspectWText = State(initialValue: "\(st.aspectWidth ?? shape.width)")
        _aspectHText = State(initialValue: "\(st.aspectHeight ?? shape.height)")
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            VStack(alignment: .leading, spacing: 22) {
                if let session { SessionErrorBanner(session: session) }
                section("Устройство") { deviceRows }
                section("Стриминг") { streamRows }
                section("Статистика") { statsSection }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Chrome

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: dev.deviceModel.lowercased().contains("ipad") ? "ipad" : "iphone")
                .font(.title2).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(nameText.isEmpty ? dev.name : nameText).font(.headline)
                HStack(spacing: 12) {
                    if let session {
                        SessionStatus(client: session.client)
                    } else {
                        HStack(spacing: 5) {
                            Circle().fill(.tertiary).frame(width: 7, height: 7)
                            Text(ClientState.disconnected.displayName)
                        }
                    }
                    Text(deviceSubtitle(dev)).font(.caption.monospaced())
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let session {
                StopButton(client: session.client, controller: controller)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    // These helpers take LocalizedStringKey so the literals at call sites
    // resolve against the strings catalog. A String parameter would render
    // the Russian key verbatim for everyone - Text(t) with a String never
    // looks anything up.
    private func section<C: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .textCase(.uppercase)
                .font(.caption2).fontWeight(.semibold)
                .foregroundStyle(.secondary)
                .kerning(0.6)
                .padding(.leading, 2)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func label(_ t: LocalizedStringKey) -> some View {
        Text(t)
            .font(.callout).foregroundStyle(.secondary)
            .frame(width: labelWidth, alignment: .trailing)
    }

    private func hint(_ t: LocalizedStringKey) -> some View {
        Text(t)
            .font(.caption).foregroundStyle(.secondary)
            .frame(width: DeviceSettingsMetrics.hintWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Read-only fact, as a chip - "2048×1536 px" and friends in the mock.
    private func chip(_ t: String) -> some View {
        Text(verbatim: t)
            .font(.caption.monospaced())
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
    }

    // MARK: - Устройство

    @ViewBuilder
    private var deviceRows: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 0) {
            GridRow {
                label("Имя")
                // The OS-reported name is useless as an identity on iOS 16+
                // (it comes back as "iPhone" without a special entitlement),
                // so the display name lives here and defaults to the reported name.
                TextField(dev.name, text: $nameText, onCommit: { applyName() })
                    .font(.callout).frame(width: 260)
            }
            .padding(.vertical, 9)
            Divider()
            GridRow {
                label("Экран")
                HStack(spacing: 6) {
                    // verbatim: a literal Text interpolation would format the
                    // ints for the locale and render "2 048×1 536".
                    chip("\(dev.info.screen.pixelWidth)×\(dev.info.screen.pixelHeight) px")
                    chip("\(dev.info.screen.pointWidth)×\(dev.info.screen.pointHeight) pt")
                    chip("\(dev.info.screen.maxFps) Гц")
                    chip(safeAreaText(dev))
                }
            }
            .padding(.vertical, 9)
            Divider()
            GridRow {
                label("HiDPI")
                HStack(spacing: 11) {
                    Toggle("", isOn: $s.useHiDPI).labelsHidden()
                        .toggleStyle(.switch)
                        .onChange(of: s.useHiDPI) { _ in applyRecreate() }
                    Text("удвоенный буфер, чётче текст")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 9)
        }
        .padding(.horizontal, 16)
    }

    private func deviceSubtitle(_ d: KnownDevice) -> String {
        var parts = [d.info.model]
        if let m = d.info.manufacturer, !m.isEmpty, m.lowercased() != "apple" { parts.insert(m, at: 0) }
        if !d.info.os.isEmpty { parts.append("\(d.info.platform) \(d.info.os)") }
        return parts.joined(separator: " · ")
    }

    // A reported all-zero inset ("measured, nothing in the way") is a different
    // statement from no inset at all ("this OS can't tell us"), and which one
    // it is decides how the stream shape gets picked.
    private func safeAreaText(_ d: KnownDevice) -> String {
        guard let sa = d.info.screen.safeArea else { return String(localized: "отступы не сообщены") }
        if sa.isEmpty { return String(localized: "без отступов") }
        return String(format: "%.0f / %.0f / %.0f / %.0f pt", sa.left, sa.top, sa.right, sa.bottom)
    }

    // MARK: - Стриминг

    @ViewBuilder
    private var streamRows: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 0) {
            // Only worth a control when the device reported more than one
            // decoder. With a single one there is nothing to pick - the codec
            // in use is still visible down in the stats.
            if availableCodecs.count > 1 {
                GridRow(alignment: .top) {
                    label("Кодек").padding(.top, 3)
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("", selection: Binding(
                            get: { s.codec },
                            set: { applyCodec($0) })) {
                            Text(CodecPreference.auto.label).tag(CodecPreference.auto)
                            ForEach(availableCodecs, id: \.self) { c in
                                Text(c.label).tag(CodecPreference.forCodec(c))
                            }
                        }
                        .labelsHidden().pickerStyle(.segmented).fixedSize()
                        hint(codecHint)
                    }
                }
                .padding(.vertical, 10)
                Divider()
            }

            GridRow(alignment: .top) {
                label("Битрейт").padding(.top, 3)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        // Segmented rather than a dropdown: no hidden label
                        // inset, so it starts exactly where the fields below
                        // do. The presets simply write their value into the
                        // field, so a hand-typed number is just "no preset
                        // selected". `?? .custom` (never itself a selectable
                        // segment) instead of falling back to a real preset -
                        // otherwise a hand-typed number that isn't actually the
                        // medium preset still lit up "Средний".
                        Picker("", selection: Binding(
                            get: { s.preset ?? .custom },
                            set: { applyPreset($0) })) {
                            ForEach(BitratePreset.selectable) { p in Text(p.label).tag(p) }
                        }
                        .labelsHidden().pickerStyle(.segmented).fixedSize()
                        Text(s.autoBitrate ? String(localized: "не выше") : String(localized: "ровно"))
                            .font(.caption).foregroundStyle(.secondary)
                        TextField("", text: $bitrateText, onCommit: { applyBitrateManual() })
                            .font(.callout.monospacedDigit())
                            .frame(width: 52).multilineTextAlignment(.trailing)
                        Text("Мбит/с").font(.caption).foregroundStyle(.secondary)
                    }
                    hint(s.autoBitrate
                        ? "Сервер сам подбирает битрейт по потерям и задержке, не превышая это значение."
                        : "Если сеть не тянет — сервер временно снизит поток и вернёт заданное значение, как только сможет.")
                }
            }
            .padding(.vertical, 10)
            Divider()

            GridRow(alignment: .top) {
                label("Соотношение").padding(.top, 3)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        // Same shape as the bitrate row: the presets write into
                        // the fields, so a hand-typed ratio is simply "no preset
                        // selected" rather than a separate mode to toggle.
                        Picker("", selection: Binding(
                            get: { aspectTag },
                            set: { applyAspectTag($0) })) {
                            Text("Авто").tag("auto")
                            ForEach(AspectRatio.presets, id: \.w) { p in
                                Text(verbatim: "\(p.w):\(p.h)").tag("\(p.w):\(p.h)")
                            }
                        }
                        .labelsHidden().pickerStyle(.segmented).fixedSize()
                        // In Авто the numbers are an outcome, not an input -
                        // which the hint below spells out, so they simply go
                        // dim instead of carrying a label of their own.
                        HStack(spacing: 6) {
                            TextField("", text: $aspectWText, onCommit: { applyAspectManual() })
                                .font(.callout.monospacedDigit())
                                .frame(width: 42).multilineTextAlignment(.center)
                            Text(":").font(.callout).foregroundStyle(.secondary)
                            TextField("", text: $aspectHText, onCommit: { applyAspectManual() })
                                .font(.callout.monospacedDigit())
                                .frame(width: 42).multilineTextAlignment(.center)
                        }
                        .disabled(s.aspectWidth == nil)
                    }
                    hint(aspectHint)
                }
            }
            .padding(.vertical, 10)
            Divider()

            GridRow(alignment: .top) {
                label("Масштаб").padding(.top, 3)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        // Reads back the field rather than the stored setting:
                        // the setting only moves on commit, so a thumb driven
                        // by it would stand still under the cursor.
                        Slider(
                            value: Binding(
                                get: { Double(scaleText) ?? s.scaleFactor * 100 },
                                set: { scaleText = String(format: "%.0f", $0) }),
                            in: 25...100,
                            onEditingChanged: { editing in if !editing { applyScaleManual() } })
                            .frame(width: 220)
                        percentField($scaleText, commit: applyScaleManual)
                        Text(verbatim: "→ \(streamSizeText)")
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    hint("Доля от разрешения устройства. Меньше — мягче картинка, легче сети и декодеру. На размер рабочего стола не влияет.")
                }
            }
            .padding(.vertical, 10)
            Divider()

            GridRow(alignment: .top) {
                label("Рабочая область").padding(.top, 3)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Slider(
                            value: Binding(
                                get: { Double(workAreaText) ?? s.displayScale * 100 },
                                set: { workAreaText = String(format: "%.0f", $0) }),
                            in: 25...200,
                            onEditingChanged: { editing in if !editing { applyWorkAreaManual() } })
                            .frame(width: 220)
                        percentField($workAreaText, commit: applyWorkAreaManual)
                        Text(verbatim: "→ \(deskSizeText) pt")
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    hint("Больше — на экран помещается больше, элементы мельче. Поток остаётся прежним, нагрузка на устройство не растёт.")
                }
            }
            .padding(.vertical, 10)
            Divider()

            GridRow {
                label("Кадры")
                HStack(spacing: 10) {
                    Picker("", selection: Binding(
                        get: { customFps ? FpsPreset.custom : FpsPreset.matching(s.fps) },
                        set: { applyFpsPreset($0) })) {
                        ForEach(FpsPreset.allCases) { p in Text(p.label).tag(p) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    if customFps {
                        TextField("", text: $fpsText, onCommit: { applyFpsManual() })
                            .font(.callout.monospacedDigit())
                            .frame(width: 48).multilineTextAlignment(.trailing)
                    }
                    Text(fpsNote).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 10)
        }
        .padding(.horizontal, 16)
    }

    private func percentField(_ text: Binding<String>, commit: @escaping () -> Void) -> some View {
        HStack(spacing: 3) {
            TextField("", text: text, onCommit: commit)
                .font(.callout.monospacedDigit())
                .frame(width: 42).multilineTextAlignment(.trailing)
            Text("%").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var availableCodecs: [VideoCodec] { dev.info.decode.available }

    private var streamSizeText: String {
        let o = s.outputSize(for: dev)
        return "\(o.width)×\(o.height)"
    }

    private var deskSizeText: String {
        let r = dev.displayResolution
        return "\(r.width)×\(r.height)"
    }

    private var fpsNote: String {
        String(localized: "кадр/с · потолок устройства \(dev.info.screen.maxFps) Гц")
    }

    // Spells out what "Авто" resolved to and why HEVC is opt-in: a device can
    // report HEVC and still show a black screen on it, while AVC is decoded by
    // everything. The 10-15 % bitrate saving is not worth guessing for.
    // LocalizedStringKey, not String: hint() localizes its argument.
    private var codecHint: LocalizedStringKey {
        let decode = dev.info.decode
        let resolved = s.codec.resolve(for: decode).label
        switch s.codec {
        case .auto:
            return "\(resolved) — его декодируют все устройства. HEVC экономит 10–15 % битрейта, но включать его стоит вручную: устройство может заявлять поддержку и всё равно показать чёрный экран."
        case .hevc:
            return decode.hevc
                ? "Принудительно HEVC. Устройство заявляет поддержку, но если картинка чёрная или рассыпается — возвращайтесь на AVC."
                : "Принудительно HEVC, хотя устройство о поддержке не заявляло — картинки может не быть вовсе."
        case .avc:
            return "Принудительно AVC. Его декодируют все поддерживаемые устройства."
        }
    }

    // MARK: - Aspect ratio

    /// Which segment is lit. A ratio that matches no preset lights none, the
    /// same way a hand-typed bitrate does.
    private var aspectTag: String {
        guard let w = s.aspectWidth, let h = s.aspectHeight else { return "auto" }
        return AspectRatio.presets.contains(where: { $0.w == w && $0.h == h })
            ? "\(w):\(h)" : "custom"
    }

    private var aspectHint: LocalizedStringKey {
        let r = dev.streamResolution
        return "\(dev.aspectSource.label). Поток \(r.width)×\(r.height)."
    }

    // MARK: - Статистика

    @ViewBuilder
    private var statsSection: some View {
        if let session {
            LiveStatsGrid(client: session.client, session: session)
        } else {
            // No link, no numbers - but the block stays put so the window keeps
            // its size and the layout doesn't jump when a device comes back.
            StatsGrid(cells: StatsModel.cells(stats: nil, pipeline: nil), warning: nil)
        }
    }

    // MARK: - Apply

    /// Live device: through the session, which also pushes the change into the
    /// running pipeline. Offline: straight to the stored settings, which is
    /// where the session would have put them anyway.
    private func apply() {
        dev.settings = s
        if let session {
            session.updateSettings(s)
        } else {
            DeviceManager.shared.updateSettings(for: dev.id, settings: s)
        }
    }

    /// Changes that resize the virtual display itself. With no device connected
    /// there is no display to rebuild, so this is just a save.
    private func applyRecreate() {
        dev.settings = s
        if let session {
            session.updateSettingsAndRecreateDisplay(s)
        } else {
            DeviceManager.shared.updateSettings(for: dev.id, settings: s)
        }
    }

    private func applyScaleManual() {
        // 1..100%: upscaling past the device's native resolution only burns
        // bitrate and decode time for nothing.
        guard let val = Double(scaleText.replacingOccurrences(of: ",", with: ".")),
              val >= 1, val <= 100 else {
            scaleText = String(format: "%.0f", s.scaleFactor * 100)
            return
        }
        s.scaleFactor = val / 100.0
        scaleText = String(format: "%.0f", val)
        apply()
    }

    private func applyFpsPreset(_ p: FpsPreset) {
        if p == .custom {
            customFps = true
            fpsText = "\(s.fps)"
            return
        }
        customFps = false
        s.fps = p.value ?? s.fps
        fpsText = "\(s.fps)"
        apply()
    }

    private func applyFpsManual() {
        guard let val = Int(fpsText), val > 0, val <= 240 else {
            fpsText = "\(s.fps)"
            return
        }
        s.fps = val
        apply()
    }

    private func applyWorkAreaManual() {
        // Below ~25% nothing is readable; above 400% the HiDPI backing store
        // gets large enough to cost real GPU time on the Mac for no benefit.
        // The slider stops at 200 - past that is a typed number, deliberately.
        guard let val = Double(workAreaText.replacingOccurrences(of: ",", with: ".")),
              val >= 25, val <= 400 else {
            workAreaText = String(format: "%.0f", s.displayScale * 100)
            return
        }
        s.displayScale = val / 100.0
        workAreaText = String(format: "%.0f", val)
        // The virtual display itself changes size, so it has to be rebuilt -
        // same path as the HiDPI toggle.
        applyRecreate()
    }

    private func applyCodec(_ c: CodecPreference) {
        s.codec = c
        apply()
    }

    private func applyPreset(_ p: BitratePreset) {
        s.autoBitrate = (p == .auto)
        if let bps = p.bps {
            s.bitrate = bps
        } else if s.bitrate < 5_000_000 {
            // Coming into auto from a low fixed value: give the loop room.
            s.bitrate = 30_000_000
        }
        bitrateText = String(format: "%g", Double(s.bitrate) / 1_000_000)
        apply()
    }

    private func applyBitrateManual() {
        let bps = Int((Double(bitrateText.replacingOccurrences(of: ",", with: ".")) ?? 0) * 1_000_000)
        guard bps >= Bitrate.minBps, bps <= Bitrate.maxBps else {
            bitrateText = String(format: "%g", Double(s.bitrate) / 1_000_000)
            return
        }
        s.bitrate = bps
        apply()
    }

    private func applyName() {
        let trimmed = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        let newName: String? = trimmed.isEmpty ? nil : trimmed
        dev.customName = newName
        if let session {
            session.rename(newName)
        } else {
            DeviceManager.shared.addOrUpdate(dev)
        }
        // Empty means "back to the default", so show what that resolved to.
        nameText = dev.customName ?? ""
    }

    private func applyAspectTag(_ tag: String) {
        guard tag != "custom" else { return }
        if tag == "auto" {
            s.aspectWidth = nil
            s.aspectHeight = nil
        } else {
            let parts = tag.split(separator: ":").compactMap { Int($0) }
            guard parts.count == 2 else { return }
            s.aspectWidth = parts[0]
            s.aspectHeight = parts[1]
            aspectWText = "\(parts[0])"
            aspectHText = "\(parts[1])"
        }
        applyRecreate()
        syncAspectFields()
    }

    private func applyAspectManual() {
        guard let w = Int(aspectWText), let h = Int(aspectHText),
              w > 0, h > 0, w <= 100, h <= 100 else {
            syncAspectFields()
            return
        }
        s.aspectWidth = w
        s.aspectHeight = h
        applyRecreate()
    }

    /// In Авто the fields mirror whatever the ratio resolved to, so they stay
    /// meaningful instead of holding a stale number the user typed earlier.
    private func syncAspectFields() {
        guard s.aspectWidth == nil else { return }
        let shape = dev.aspectRatio
        aspectWText = "\(shape.width)"
        aspectHText = "\(shape.height)"
    }
}

// MARK: - Live pieces
//
// Everything that has to redraw when the link changes lives in its own small
// view: the form itself is driven by a settings copy and works with no session
// at all, so it must not be the thing observing one.

private struct SessionStatus: View {
    @ObservedObject var client: ConnectedClient
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(client.state == .streaming ? Color.green : Color.blue)
                .frame(width: 7, height: 7)
            Text(client.state.displayName)
        }
    }
}

private struct StopButton: View {
    @ObservedObject var client: ConnectedClient
    let controller: ServerController
    var body: some View {
        if client.state == .streaming {
            Button("Остановить") { controller.stopStreaming(for: client) }
        }
    }
}

private struct SessionErrorBanner: View {
    @ObservedObject var session: ClientSession
    var body: some View {
        if let e = session.lastError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(e).font(.caption)
                Spacer()
                Button("Скрыть") { session.lastError = nil }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(.tint)
            }
            .padding(10)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}

private struct LiveStatsGrid: View {
    // The stats live on ConnectedClient, a separate ObservableObject -
    // observing only the session left this window frozen on whatever values
    // happened to be there when it opened.
    @ObservedObject var client: ConnectedClient
    let session: ClientSession

    var body: some View {
        let p = session.pipeline
        StatsGrid(
            cells: StatsModel.cells(stats: client.lastStats, pipeline: p),
            // Which of the two it is matters: a congested link recovers on its
            // own, a device that cannot keep up will not, and the answer to it
            // is fps or resolution rather than waiting.
            warning: p?.limitReason.map {
                $0 == .link
                    ? String(localized: "Сеть не тянет заданный битрейт — поток ограничен потолком")
                    : String(localized: "Устройство не успевает декодировать — поток ограничен, помогут меньше FPS или масштаб")
            })
    }
}

private enum StatsModel {
    /// Five columns, filled row by row - the mock's chip grid, with room for
    /// whatever gets added next without reflowing the window.
    static let columns = 5

    static func cells(stats st: ClientStats?, pipeline p: StreamingPipeline?) -> [(String, String)] {
        [
            ("FPS", st.map { "\($0.fps)" } ?? "—"),
            (String(localized: "Потери"), st.map { String(format: "%.1f %%", $0.lossRate * 100) } ?? "—"),
            (String(localized: "Приём"), st.map { String(format: "%.1f Мбит/с", Double($0.throughputBps) * 8 / 1e6) } ?? "—"),
            // Target and ceiling side by side: the ceiling is what the network
            // loop moves, so seeing both makes it obvious when the requested
            // bitrate isn't what's actually going out.
            (String(localized: "Цель"), p.map { Bitrate.mbpsText($0.currentBitrate) } ?? "—"),
            (String(localized: "Потолок"), p.map { Bitrate.mbpsText($0.currentCapBps) } ?? "—"),
            (String(localized: "Режим"), p.map { $0.isAutoBitrate ? String(localized: "авто") : String(localized: "фикс.") } ?? "—"),
            (String(localized: "Сеть"), st.map { String(format: "%.1f мс", $0.netMs) } ?? "—"),
            (String(localized: "Декод"), st.map { String(format: "%.1f мс", $0.decodeMs) } ?? "—"),
            (String(localized: "Рендер"), st.map { String(format: "%.1f мс", $0.renderMs) } ?? "—"),
            (String(localized: "Итого"), st.map { String(format: "%.1f мс", $0.totalMs) } ?? "—"),
            // Backlog and busy are how the server decides the device itself is
            // the bottleneck rather than the link - the one pair of numbers
            // that answers "is it the network or the iPad".
            ("Backlog", st.map { "\($0.decoderBacklog)" } ?? "—"),
            ("Busy", st.map { "\($0.decoderBusyPercent) %" } ?? "—"),
            (String(localized: "Разрешение"), p.map { "\($0.currentOutputSize.width)×\($0.currentOutputSize.height)" } ?? "—"),
            (String(localized: "Масштаб"), p.map { String(format: "%.0f %%", $0.currentScale * 100) } ?? "—"),
            (String(localized: "Кодек"), p.map { $0.currentCodec.label } ?? "—"),
        ]
    }
}

/// The mock's stats block: cells ruled off from each other in both directions,
/// so a column reads as a column instead of as loose text.
private struct StatsGrid: View {
    let cells: [(String, String)]
    let warning: String?

    private var rows: [[(String, String)]] {
        stride(from: 0, to: cells.count, by: StatsModel.columns).map {
            Array(cells[$0..<min($0 + StatsModel.columns, cells.count)])
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                    if i > 0 { Divider() }
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.element.0) { j, c in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(c.0.uppercased())
                                    .font(.system(size: 9.5)).kerning(0.3)
                                    .foregroundStyle(.tertiary)
                                Text(verbatim: c.1).font(.callout.monospacedDigit())
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 7).padding(.horizontal, 12)
                            .overlay(alignment: .leading) {
                                if j > 0 { Rectangle().fill(.quaternary).frame(width: 1) }
                            }
                        }
                    }
                }
            }
            if let warning {
                Divider()
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 7).padding(.horizontal, 12)
                    .background(Color.orange.opacity(0.1))
            }
        }
    }
}

/// Frame-rate choices. Anything outside them is typed by hand - which is a
/// mode of its own here, not a number that quietly lights up no segment: a
/// hidden field the user has to know to look for would be worse.
nonisolated enum FpsPreset: String, CaseIterable, Identifiable {
    case fps30, fps60, fps120, custom
    var id: String { rawValue }

    var label: String {
        switch self {
        case .fps30: return "30"
        case .fps60: return "60"
        case .fps120: return "120"
        case .custom: return String(localized: "Вручную")
        }
    }

    var value: Int? {
        switch self {
        case .fps30: return 30
        case .fps60: return 60
        case .fps120: return 120
        case .custom: return nil
        }
    }

    static func covers(_ fps: Int) -> Bool { allCases.contains { $0.value == fps } }

    static func matching(_ fps: Int) -> FpsPreset {
        allCases.first { $0.value == fps } ?? .custom
    }
}
