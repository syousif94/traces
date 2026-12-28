import SwiftUI

/// "Manage account": Traces AI's account, drawn here from `GET /account` and `GET /account/charges`
/// (contract: "Native account screen"). Status, the card, the daily limit (set here), usage, the billing
/// history and the connected apps with their devices. Only the card lives on the web: "Manage card" opens
/// `ManageAccountSheet`. A server from before these endpoints (404) gets that web view for everything.
struct AIProxyAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable private var proxy = AIProxy.shared

    @State private var info: AIProxyAccountInfo?
    @State private var loadError: String?
    /// The server has no native account yet: the web dashboard instead.
    @State private var web = AIProxy.shared.nativeAccountUnavailable
    @State private var showCard = false

    @State private var limitText = ""
    @State private var savingLimit = false
    @State private var limitError: String?
    @FocusState private var limitFocused: Bool

    @State private var charges: [AIProxyCharge] = []
    @State private var chargesLoaded = false
    @State private var hasMore = false
    @State private var loadingCharges = false
    @State private var chargesError: String?

    var body: some View {
        if web {
            ManageAccountSheet()
        } else {
            native
        }
    }

    private var native: some View {
        NavigationStack {
            Group {
                if let info {
                    form(info)
                } else if let loadError {
                    ContentUnavailableView {
                        Label("Couldn't load the account", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(loadError)
                    } actions: {
                        Button("Try Again") { Task { await load() } }
                        Button("Open on the Web") { web = true }
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Traces AI account")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                if proxy.isTest { ToolbarItem(placement: .principal) { HStack { Text("Traces AI account").font(.headline); AIProxyTestBadge() } } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 620)
        #endif
        .task { await load() }
        // Signed out (the key was revoked, a 401 from any call): nothing to show.
        .onChange(of: proxy.account == nil) { _, out in if out { dismiss() } }
        // Back from the card's pages: the card, the status and maybe a new charge.
        .sheet(isPresented: $showCard, onDismiss: { Task { await load() } }) { ManageAccountSheet() }
        .onDisappear { Task { await AIProxy.shared.refreshStatus() } }
    }

    // MARK: Loading

    private func load() async {
        guard proxy.signedIn else { dismiss(); return }
        loadError = nil
        do {
            let a = try await proxy.loadAccount()
            show(a)
        } catch AIProxyAPIError.unsupported {
            web = true
            return
        } catch AIProxyAPIError.signedOut {
            return
        } catch {
            if info == nil { loadError = (error as? AIProxyAPIError)?.message ?? error.localizedDescription }
            return
        }
        await loadCharges(reset: true)
    }

    private func show(_ a: AIProxyAccountInfo) {
        info = a
        if !limitFocused, !savingLimit { limitText = a.limit.map(AIProxyMoney.field) ?? "" }
    }

    private func loadCharges(reset: Bool) async {
        guard !loadingCharges else { return }
        loadingCharges = true
        defer { loadingCharges = false }
        do {
            let page = try await proxy.loadCharges(before: reset ? nil : AIProxyChargePage.cursor(after: charges, hasMore: hasMore))
            let known = reset ? [] : Set(charges.map(\.id))
            charges = (reset ? [] : charges) + page.data.filter { !known.contains($0.id) }
            // A page with nothing new can't lead anywhere: stop offering more.
            hasMore = page.has_more == true && !page.data.isEmpty
            chargesError = nil
            chargesLoaded = true
        } catch AIProxyAPIError.signedOut {
        } catch {
            chargesError = (error as? AIProxyAPIError)?.message ?? error.localizedDescription
        }
    }

    private func saveLimit(_ a: AIProxyAccountInfo) async {
        guard let value = AIProxyMoney.parse(limitText), a.limitProblem(value) == nil else { return }
        savingLimit = true
        limitError = nil
        defer { savingLimit = false }
        do {
            let updated = try await proxy.setLimit(value)
            limitFocused = false
            info = updated
            limitText = updated.limit.map(AIProxyMoney.field) ?? ""
        } catch AIProxyAPIError.signedOut {
        } catch {
            // 400 invalid_limit: the server says why.
            limitError = (error as? AIProxyAPIError)?.message ?? error.localizedDescription
        }
    }

    // MARK: The page

    private func form(_ a: AIProxyAccountInfo) -> some View {
        Form {
            accountSection(a)
            limitSection(a)
            usageSection(a)
            chargesSection
            appsSection(a)
        }
        .formStyle(.grouped)
        .tint(Theme.accent)
        .refreshable { await load() }
    }

    private func accountSection(_ a: AIProxyAccountInfo) -> some View {
        Section {
            LabeledContent("Email") {
                Text(a.email ?? proxy.account?.email ?? "").lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            LabeledContent("Billing") {
                // (Not a Label: in a form row's value it takes a row's height of its own.)
                HStack(spacing: 5) {
                    Image(systemName: symbol(a.billing)).accessibilityHidden(true)
                    Text(a.billing.label)
                }
                .foregroundStyle(color(a.billing))
            }
            if let note = a.billing.note {
                Label(note, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(Theme.warning)
            }
            LabeledContent("Card") {
                Text(a.card ?? "None").foregroundStyle(a.card == nil ? .secondary : .primary).monospacedDigit()
            }
            Button { showCard = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "creditcard").accessibilityHidden(true)
                    Text(a.card == nil ? "Add a Card" : "Manage Card")
                }
                .foregroundStyle(Theme.onAccent)
            }
            .buttonStyle(.borderedProminent).tint(Theme.accent)
                .padding(.vertical, 2)
        } footer: {
            Text(a.is_free_tier == true ? "This account is never charged." : "The card and receipts are on Intelligram's pages, which open here.")
        }
    }

    private func symbol(_ b: AIProxyAccountInfo.Billing) -> String {
        switch b {
        case .active: "checkmark.seal.fill"
        case .free: "gift.fill"
        case .noCard: "creditcard.trianglebadge.exclamationmark"
        case .pastDue: "exclamationmark.triangle.fill"
        case .other: "info.circle"
        }
    }

    private func color(_ b: AIProxyAccountInfo.Billing) -> Color {
        switch b {
        case .active, .free: Theme.accent
        case .noCard: Theme.warning
        case .pastDue: Theme.danger
        case .other: .secondary
        }
    }

    private func limitSection(_ a: AIProxyAccountInfo) -> some View {
        let value = AIProxyMoney.parse(limitText)
        let problem = a.limitProblem(value)
        let changed = value != nil && value != a.limit
        return Section {
            AIProxySpendMeter(spent: a.usage_today ?? 0, limit: a.limit)
            LabeledContent("Daily limit") {
                HStack(spacing: 6) {
                    Text("$").foregroundStyle(.secondary)
                    TextField("Daily limit", text: $limitText)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 72)
                        .focused($limitFocused)
                        #if os(iOS)
                        .keyboardType(.decimalPad)
                        #else
                        .textFieldStyle(.roundedBorder)
                        #endif
                        .onSubmit { Task { await saveLimit(a) } }
                        .onChange(of: limitText) { _, _ in limitError = nil }
                    if savingLimit {
                        ProgressView().controlSize(.small)
                    } else if changed || limitError != nil {
                        Button("Save") { Task { await saveLimit(a) } }
                            .buttonStyle(.bordered).disabled(problem != nil)
                    }
                }
            }
            if let limitError {
                Text(limitError).font(.footnote).foregroundStyle(Theme.danger)
            } else if changed, let problem {
                Text(problem).font(.footnote).foregroundStyle(Theme.danger)
            }
        } header: { Text("Daily limit") } footer: {
            if let lo = a.limit_min, let hi = a.limit_max {
                Text("Requests stop for the day once today's spend reaches the limit. Between \(AIProxyMoney.whole(lo)) and \(AIProxyMoney.whole(hi)).")
            }
        }
    }

    private func usageSection(_ a: AIProxyAccountInfo) -> some View {
        Section("Usage") {
            LabeledContent("Not billed yet") { Text(AIProxyMoney.string(a.usage)).monospacedDigit() }
            LabeledContent("Last 30 days") { Text(AIProxyMoney.string(a.usage_30d)).monospacedDigit() }
            ForEach(Array((a.usage_by_app ?? []).enumerated()), id: \.offset) { _, u in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(u.title)
                        if let n = u.requests { Text(n == 1 ? "1 request" : "\(n) requests").font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Text(AIProxyMoney.string(u.usage)).monospacedDigit().foregroundStyle(.secondary)
                }
                .padding(.leading, 12)
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder private var chargesSection: some View {
        Section("Billing history") {
            ForEach(charges) { ChargeRow(charge: $0) }
            if let chargesError {
                HStack {
                    Text(chargesError).font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Button("Try Again") { Task { await loadCharges(reset: !chargesLoaded) } }.buttonStyle(.borderless)
                }
            } else if loadingCharges {
                HStack { Spacer(); ProgressView().controlSize(.small); Spacer() }
            } else if charges.isEmpty {
                Text("No charges yet.").foregroundStyle(.secondary)
            } else if hasMore {
                Button("Show Earlier Charges") { Task { await loadCharges(reset: false) } }.buttonStyle(.borderless)
            }
        }
    }

    private func appsSection(_ a: AIProxyAccountInfo) -> some View {
        Section {
            let keys = a.keys ?? []
            if keys.isEmpty { Text("No apps connected.").foregroundStyle(.secondary) }
            ForEach(keys) { k in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: deviceSymbol(k.device)).font(.title3).foregroundStyle(.secondary).frame(width: 28)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text([k.title, k.device?.normalized.name].compactMap { $0 }.joined(separator: " · ")).lineLimit(1)
                            if k.current == true {
                                Text("This device").font(.caption2.weight(.semibold)).foregroundStyle(Theme.accent)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Theme.accent.opacity(0.15), in: .capsule)
                            }
                        }
                        Text(k.device?.detail ?? "Device not reported yet").font(.caption).foregroundStyle(.secondary)
                        if let used = AIProxyMoney.date(k.last_used_at) {
                            Text("Last used \(used.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
                        } else if let made = AIProxyMoney.date(k.created_at) {
                            Text("Connected \(made.formatted(date: .abbreviated, time: .omitted))").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
            }
        } header: { Text("Connected apps") } footer: {
            // The billing rules, in the server's words.
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array((a.terms ?? []).enumerated()), id: \.offset) { _, t in Text(t) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
        }
    }

    private func deviceSymbol(_ d: AIProxyDevice?) -> String {
        switch d?.platform {
        case "ios": "iphone"
        case "ipados": "ipad"
        case "macos": "laptopcomputer"
        case "visionos": "visionpro"
        default: "app.badge"
        }
    }
}

/// One charge: the date, its status and the total; opens to what the total is made of.
private struct ChargeRow: View {
    let charge: AIProxyCharge
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            if let from = AIProxyMoney.date(charge.period_start), let to = AIProxyMoney.date(charge.period_end) {
                line("Period", "\(from.formatted(date: .abbreviated, time: .omitted)) – \(to.formatted(date: .abbreviated, time: .omitted))")
            }
            if let n = charge.requests { line("Requests", "\(n)") }
            line("Usage", AIProxyMoney.string(charge.usage))
            line("Service fee", AIProxyMoney.string(charge.service_fee))
            line("Processing fee", AIProxyMoney.string(charge.processing_fee))
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(charge.date?.formatted(date: .abbreviated, time: .omitted) ?? "Charge")
                if !charge.statusLabel.isEmpty {
                    Text(charge.statusLabel).font(.caption.weight(.semibold)).foregroundStyle(tint)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(tint.opacity(0.15), in: .capsule)
                }
                Spacer()
                Text(AIProxyMoney.string(charge.total)).monospacedDigit().fontWeight(.medium)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var tint: Color {
        switch charge.status {
        case "paid": Theme.accent
        case "failed": Theme.danger
        case "processing", "open": Theme.warning
        default: .secondary
        }
    }

    private func line(_ name: String, _ value: String) -> some View {
        LabeledContent(name) { Text(value).monospacedDigit() }.font(.footnote).foregroundStyle(.secondary)
    }
}
