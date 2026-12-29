import AppIntents
import Foundation
import MapKit

struct SwapStationEntity: AppEntity, Sendable {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "换电站")
    static var defaultQuery = SwapStationEntityQuery()

    let id: String

    @Property(title: "名称")
    var name: String

    @Property(title: "地址")
    var address: String?

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: address.map { "\($0)" }
        )
    }

    init(id: String, name: String, address: String? = nil) {
        self.id = id
        self.name = name
        self.address = address
    }
}

struct SwapStationEntityQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [SwapStationEntity] {
        let client = try Self.client()
        return await withTaskGroup(of: SwapStationEntity?.self) { group in
            for identifier in identifiers {
                group.addTask {
                    guard let station = try? await client.fetchSwapStation(id: identifier) else {
                        return nil
                    }
                    return SwapStationEntity(
                        id: station.stationID,
                        name: station.stationName,
                        address: station.stationAddress
                    )
                }
            }
            var values: [SwapStationEntity] = []
            for await value in group {
                if let value { values.append(value) }
            }
            return identifiers.compactMap { id in values.first(where: { $0.id == id }) }
        }
    }

    func entities(matching string: String) async throws -> [SwapStationEntity] {
        let stations = try await Self.client().searchSwapStations(name: string)
        return stations.map {
            SwapStationEntity(id: $0.stationID, name: $0.name, address: $0.address)
        }
    }

    func suggestedEntities() async throws -> [SwapStationEntity] {
        let page = try await Self.client().fetchSwapStations(limit: 20)
        return page.items.map {
            SwapStationEntity(id: $0.stationID, name: $0.stationName, address: $0.stationAddress)
        }
    }

    func defaultResult() async -> SwapStationEntity? {
        let selection = BackendSettingsStore.shared.watchConfiguration()
        guard let id = selection.stationID, let name = selection.stationName else { return nil }
        return SwapStationEntity(id: id, name: name)
    }

    private static func client() throws -> BackendClient {
        BackendClient(configuration: try BackendSettingsStore.shared.configuration())
    }
}

struct QueryStationBatteryIntent: AppIntent {
    static var title: LocalizedStringResource = "查询换电站电池"
    static var description = IntentDescription(
        "查询指定换电站可用的 75 kWh 电池数量和生产日期。可用标准为未占用且电量不低于 92%。"
    )
    static var openAppWhenRun = false

    @Parameter(title: "换电站", requestValueDialog: "要查询哪个换电站？")
    var station: SwapStationEntity

    static var parameterSummary: some ParameterSummary {
        Summary("查询 \(\.$station) 的 75 kWh 电池")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let configuration = try BackendSettingsStore.shared.configuration()
        let status = try await BackendClient(configuration: configuration)
            .fetchSwapStationLive(id: station.id)
        let spoken = Self.spokenResult(for: status, requestedName: station.name)
        return .result(value: spoken, dialog: IntentDialog(stringLiteral: spoken))
    }

    static func spokenResult(
        for status: NIOStationLiveStatus,
        requestedName: String
    ) -> String {
        let name = status.stationName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? requestedName
            : status.stationName
        if status.available75CountComplete == false {
            return "\(name)已确认可用75千瓦时电池\(status.available75Count)块；另有\(status.unclassifiedStandardRangeReadyCount ?? 0)块标续电池就绪，上游未区分70和75千瓦时，实际75千瓦时数量未知。"
        }
        guard status.available75Count > 0 else {
            return "\(name)目前没有可用的75千瓦时电池。可用标准是未占用，并且电量不低于百分之92。"
        }

        let knownDates = status.available75Batteries.compactMap(\.productionDate).map(spokenDate)
        let unknownDateCount = max(status.available75Count - knownDates.count, 0)
        var result = "\(name)目前有\(status.available75Count)块可用的75千瓦时电池。"
        if !knownDates.isEmpty {
            result += "生产日期分别是\(knownDates.joined(separator: "、"))。"
        }
        if unknownDateCount > 0 {
            result += "另有\(unknownDateCount)块电池暂时没有生产日期。"
        }
        return result
    }

    private static func spokenDate(_ rawValue: String) -> String {
        let parts = rawValue.split(separator: "-")
        guard parts.count == 3,
              let month = Int(parts[1]),
              let day = Int(parts[2]) else { return rawValue }
        return "\(parts[0])年\(month)月\(day)日"
    }
}

enum GuardModeToggleOption: String, AppEnum, Sendable {
    case enable
    case disable

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "守卫模式操作")
    static var caseDisplayRepresentations: [GuardModeToggleOption: DisplayRepresentation] = [
        .enable: DisplayRepresentation(title: "开启"),
        .disable: DisplayRepresentation(title: "关闭")
    ]

    var vehicleAction: VehicleAction {
        switch self {
        case .enable: return .guardOn
        case .disable: return .guardOff
        }
    }
}

enum FindVehicleActionOption: String, AppEnum, Sendable {
    case start
    case stop

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "寻车操作")
    static var caseDisplayRepresentations: [FindVehicleActionOption: DisplayRepresentation] = [
        .start: DisplayRepresentation(title: "开始寻车"),
        .stop: DisplayRepresentation(title: "停止寻车")
    ]

    var vehicleAction: VehicleAction {
        switch self {
        case .start: return .find
        case .stop: return .findStop
        }
    }
}

enum VehicleControlShortcutExecutor {
    static func execute(
        action: VehicleAction,
        temperature: Double? = nil,
        expandMirrors: Bool = false,
        settingsStore: BackendSettingsStore = .shared,
        session: URLSession? = nil
    ) async throws -> String {
        let configuration = try settingsStore.configuration()
        let controlKey = settingsStore.controlKey()
        guard !controlKey.isEmpty else {
            throw BackendClientError.invalidControlKey
        }
        let clampedTemperature = action == .acOn
            ? temperature.map { min(max($0, 16), 30) }
            : nil
        let input = VehicleActionInput(
            action: action,
            temperature: clampedTemperature,
            expandMirrors: action == .guardOn && expandMirrors
        )
        let outcome = try await BackendClient(configuration: configuration, session: session)
            .performVehicleAction(input, controlKey: controlKey)
        return spokenResult(for: outcome, requestedTemperature: clampedTemperature)
    }

    static func spokenResult(
        for outcome: VehicleActionOutcome,
        requestedTemperature: Double? = nil
    ) -> String {
        let actionLabel: String
        if outcome.action == .acOn, let requestedTemperature {
            let formatted = requestedTemperature.rounded() == requestedTemperature
                ? "\(Int(requestedTemperature))℃"
                : String(format: "%.1f℃", requestedTemperature)
            actionLabel = "开启空调（\(formatted)）"
        } else {
            actionLabel = outcome.action.title
        }

        let base: String
        switch outcome.status {
        case "verified":
            base = "\(actionLabel)已完成。"
        case "already_desired":
            base = "车辆原本已处于\(actionLabel)状态，未重复发送指令。"
        case "accepted_unverified":
            base = "\(actionLabel)指令已发送，上游已接受，请结合车辆现场确认。"
        default:
            base = "\(actionLabel)已返回状态：\(outcome.status)。"
        }

        guard let mirrors = outcome.mirrors else { return base }
        switch mirrors {
        case "already_expanded":
            return "\(base)后视镜原本已展开。"
        case "accepted_unverified":
            return "\(base)后视镜展开指令已接受，请现场核对。"
        default:
            return "\(base)后视镜状态：\(mirrors)。"
        }
    }
}

struct SetGuardModeIntent: AppIntent {
    static var title: LocalizedStringResource = "开关守卫模式"
    static var description = IntentDescription("远程开启或关闭车辆守卫模式，无需确认。")
    static var openAppWhenRun = false

    @Parameter(title: "操作", default: .enable)
    var mode: GuardModeToggleOption

    @Parameter(title: "同时展开后视镜", default: false)
    var expandMirrors: Bool

    static var parameterSummary: some ParameterSummary {
        Switch(\.$mode) {
            Case(.enable) {
                Summary("\(\.$mode)守卫模式") {
                    \.$expandMirrors
                }
            }
            DefaultCase {
                Summary("\(\.$mode)守卫模式")
            }
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let spoken = try await VehicleControlShortcutExecutor.execute(
            action: mode.vehicleAction,
            expandMirrors: mode == .enable && expandMirrors
        )
        return .result(value: spoken, dialog: IntentDialog(stringLiteral: spoken))
    }
}

struct LockVehicleIntent: AppIntent {
    static var title: LocalizedStringResource = "远程锁车"
    static var description = IntentDescription("立即发送远程锁车指令，无需确认。")
    static var openAppWhenRun = false

    static var parameterSummary: some ParameterSummary {
        Summary("远程锁车")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let spoken = try await VehicleControlShortcutExecutor.execute(action: .lock)
        return .result(value: spoken, dialog: IntentDialog(stringLiteral: spoken))
    }
}

struct FindVehicleIntent: AppIntent {
    static var title: LocalizedStringResource = "寻车"
    static var description = IntentDescription("远程开始或停止寻车（鸣笛闪灯），无需确认。")
    static var openAppWhenRun = false

    @Parameter(title: "操作", default: .start)
    var mode: FindVehicleActionOption

    static var parameterSummary: some ParameterSummary {
        Summary("\(\.$mode)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let spoken = try await VehicleControlShortcutExecutor.execute(action: mode.vehicleAction)
        return .result(value: spoken, dialog: IntentDialog(stringLiteral: spoken))
    }
}

struct StartVehicleACIntent: AppIntent {
    static var title: LocalizedStringResource = "开启车辆空调"
    static var description = IntentDescription("远程开启车辆空调并设置目标温度（16–30℃），无需确认。")
    static var openAppWhenRun = false

    @Parameter(
        title: "目标温度",
        default: 22,
        controlStyle: .stepper,
        inclusiveRange: (16, 30)
    )
    var temperature: Double

    static var parameterSummary: some ParameterSummary {
        Summary("开启车辆空调至 \(\.$temperature)℃")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let spoken = try await VehicleControlShortcutExecutor.execute(
            action: .acOn,
            temperature: temperature
        )
        return .result(value: spoken, dialog: IntentDialog(stringLiteral: spoken))
    }
}

struct StopVehicleACIntent: AppIntent {
    static var title: LocalizedStringResource = "关闭车辆空调"
    static var description = IntentDescription("远程关闭车辆空调，无需确认。")
    static var openAppWhenRun = false

    static var parameterSummary: some ParameterSummary {
        Summary("关闭车辆空调")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let spoken = try await VehicleControlShortcutExecutor.execute(action: .acOff)
        return .result(value: spoken, dialog: IntentDialog(stringLiteral: spoken))
    }
}

struct UnlockVehicleDoorsIntent: AppIntent {
    static var title: LocalizedStringResource = "远程解锁车门"
    static var description = IntentDescription("立即发送仅解锁车门指令（不授予启动权限），无需确认。")
    static var openAppWhenRun = false

    static var parameterSummary: some ParameterSummary {
        Summary("远程解锁车门")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let spoken = try await VehicleControlShortcutExecutor.execute(action: .unlockDoors)
        return .result(value: spoken, dialog: IntentDialog(stringLiteral: spoken))
    }
}

/// A resolved destination or a named favorite route. Siri can read the address
/// and disambiguate candidates before any vehicle command is issued.
struct NavigationDestinationEntity: AppEntity, Sendable {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "导航目的地")
    static var defaultQuery = NavigationDestinationQuery()

    let id: String

    @Property(title: "名称")
    var name: String

    @Property(title: "地址")
    var address: String?

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: address.map { "\($0)" })
    }

    init(id: String, name: String, address: String?) {
        self.id = id
        self.name = name
        self.address = address
    }

    static func favorite(_ preset: SavedRoutePreset) -> Self {
        let detail = [preset.customOrigin.map { "从" + $0.name + "出发" }, preset.summarySubtitle, preset.destination.address]
            .compactMap { $0 }.joined(separator: " · ")
        return Self(id: "favorite:" + preset.id.uuidString, name: preset.name, address: detail)
    }

    static func poi(_ poi: SendRoutePoiInput) -> Self? {
        guard NavigationShortcutRoute.valid(poi), let data = try? JSONEncoder().encode(poi) else { return nil }
        return Self(id: "poi:" + data.base64EncodedString(), name: poi.name, address: poi.address)
    }
}

struct NavigationDestinationQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [NavigationDestinationEntity] {
        let presets = SavedRouteStore().loadPresets()
        return identifiers.compactMap { identifier in
            if let preset = presets.first(where: { "favorite:" + $0.id.uuidString == identifier }) {
                return .favorite(preset)
            }
            return NavigationShortcutRoute.decodePOI(identifier).flatMap(NavigationDestinationEntity.poi)
        }
    }

    func suggestedEntities() async throws -> [NavigationDestinationEntity] {
        SavedRouteStore().loadPresets().map(NavigationDestinationEntity.favorite)
    }

    @MainActor
    func entities(matching string: String) async throws -> [NavigationDestinationEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let favorites = SavedRouteStore().loadPresets().filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.destination.name.localizedCaseInsensitiveContains(query)
        }
        // Exact named favorites remain first-class destinations, including all
        // stored waypoints. Do not mix an exact favorite with unrelated map POIs.
        let exact = favorites.filter { $0.name.compare(query, options: .caseInsensitive) == .orderedSame }
        if !exact.isEmpty { return exact.map(NavigationDestinationEntity.favorite) }

        let configuration = try BackendSettingsStore.shared.configuration()
        let client = BackendClient(configuration: configuration)
        async let stations = try? client.searchSwapStations(name: query)
        async let vehicle = try? client.fetchVehicleStatus()
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        // Same map search provider and local bias as the interactive route sheet.
        if let position = await vehicle?.data.positionStatus,
           let lat = position.latitude, let lon = position.longitude {
            let coordinate = VehicleCoordinate(latitude: lat, longitude: lon)
            if coordinate.isValid {
                request.region = MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                    span: MKCoordinateSpan(latitudeDelta: 0.6, longitudeDelta: 0.6)
                )
            }
        }
        let mapResult = try? await MKLocalSearch(request: request).start()
        let stationResult = await stations ?? []
        try Task.checkCancellation()
        let stationPOIs = stationResult.compactMap { station -> SendRoutePoiInput? in
            guard station.hasValidCoordinates, let lat = station.latitude, let lon = station.longitude else { return nil }
            return SendRoutePoiInput(name: station.name, address: station.address,
                                     latitude: lat, longitude: lon, resourceID: station.stationID)
        }
        let mapPOIs = (mapResult?.mapItems ?? []).compactMap { item -> SendRoutePoiInput? in
            let coordinate = item.placemark.coordinate
            guard let name = item.name ?? item.placemark.title else { return nil }
            return SendRoutePoiInput(name: name, address: item.placemark.title,
                                     latitude: coordinate.latitude, longitude: coordinate.longitude)
        }
        var seen = Set<String>()
        let entities = favorites.map(NavigationDestinationEntity.favorite)
            + (stationPOIs + mapPOIs).compactMap(NavigationDestinationEntity.poi)
        return Array(entities.filter { seen.insert($0.id).inserted }.prefix(30))
    }
}

/// Resolved route payload; never infer a POI from text or discard stored waypoints.
struct NavigationShortcutRoute: Equatable, Sendable {
    let destination: SendRoutePoiInput
    let poiList: [SendRoutePoiInput]
    let includeChargeStops: Bool
    let preferredPlanTag: String?
    let favoriteID: UUID?

    static func valid(_ poi: SendRoutePoiInput) -> Bool {
        !poi.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && VehicleCoordinate(latitude: poi.latitude, longitude: poi.longitude).isValid
    }

    static func decodePOI(_ id: String) -> SendRoutePoiInput? {
        guard id.hasPrefix("poi:"), id.count <= 8192,
              let data = Data(base64Encoded: String(id.dropFirst(4))),
              let poi = try? JSONDecoder().decode(SendRoutePoiInput.self, from: data),
              valid(poi) else { return nil }
        return poi
    }

    static func resolve(id: String, presets: [SavedRoutePreset], includeChargeStops: Bool) -> Self? {
        if id.hasPrefix("favorite:") {
            guard let preset = presets.first(where: { "favorite:" + $0.id.uuidString == id }) else { return nil }
            let points = preset.draft.buildRequestPOIs()
            guard !points.isEmpty, points.allSatisfy(valid) else { return nil }
            return Self(destination: preset.destination, poiList: points,
                        includeChargeStops: preset.enableEnergyPlanning,
                        preferredPlanTag: preset.preferredPlanTag, favoriteID: preset.id)
        }
        guard let poi = decodePOI(id) else { return nil }
        let points = RouteDraft(destination: poi).buildRequestPOIs()
        return Self(destination: poi, poiList: points, includeChargeStops: includeChargeStops,
                    preferredPlanTag: nil, favoriteID: nil)
    }

    var defaultPayload: SendRouteInput {
        SendRouteInput(poiList: poiList, autoPlan: true, includeChargeStops: includeChargeStops)
    }

    func selectedPayload(from plan: PlanRouteOutcome) -> SendRouteInput? {
        guard let preferredPlanTag, let option = plan.plans.first(where: { $0.tagDesc == preferredPlanTag }),
              let routeID = option.routeID, !routeID.isEmpty else { return nil }
        return SendRouteInput(poiList: option.poiList, driver: option.driver, routeID: routeID,
                              includeChargeStops: includeChargeStops)
    }
}

enum NavigationShortcutError: LocalizedError {
    case invalidDestination, unavailable, canceled, unresolvedConfirmation, preferredRouteUnavailable, configurationChanged

    var errorDescription: String? {
        switch self {
        case .invalidDestination: "该目的地已失效，请重新选择。"
        case .unavailable: "当前车辆暂不支持发送导航。"
        case .canceled: "已取消发送导航。"
        case .unresolvedConfirmation: "车机要求进一步确认，尚未完成发送，请在 App 路线规划页处理。"
        case .preferredRouteUnavailable: "已收藏的路线方案暂不可用，请在 App 中选择其他方案。"
        case .configurationChanged: "车辆配置已变化，请重新执行捷径。"
        }
    }
}

struct NavigationShortcutPopupChoice: Equatable, Sendable {
    let title: String
    let action: Int

    static func choices(_ popup: SendRoutePopup) -> [Self] {
        [(popup.leftBtnText, popup.leftBtnAction), (popup.rightBtnText, popup.rightBtnAction)]
            .compactMap { text, action in
                guard let text, let action else { return nil }
                let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty, !["取消", "暂不发送", "不发送", "cancel"].contains(title.lowercased()) else { return nil }
                return Self(title: title, action: action)
            }
    }
}

enum NavigationShortcutExecutor {
    /// Once Siri resolves the intended destination, execute one send directly.
    /// Replay a token only for a user-selected upstream action. No auto retries.
    static func execute(
        route: NavigationShortcutRoute,
        client: BackendClient,
        choose: (SendRoutePopup, [NavigationShortcutPopupChoice]) async throws -> Int?,
        verifyConfiguration: () throws -> Void
    ) async throws -> String {
        let feature = try await client.fetchSendRouteSwitch()
        guard feature.enabled, feature.exposeSendVehicleButton != false else {
            throw NavigationShortcutError.unavailable
        }
        let payload: SendRouteInput
        if route.preferredPlanTag != nil, route.includeChargeStops {
            let result = try await client.planRouteToVehicle(route.poiList, includeChargeStops: route.includeChargeStops)
            guard let selected = route.selectedPayload(from: result) else {
                throw NavigationShortcutError.preferredRouteUnavailable
            }
            payload = selected
        } else {
            payload = route.defaultPayload
        }
        try verifyConfiguration()
        try Task.checkCancellation()
        var outcome = try await client.sendRouteToVehicle(payload)
        // A second distinct upstream prompt may follow. Each token requires
        // a separate user choice; never retry a consumed token or auto-confirm.
        for _ in 0..<2 {
            guard let popup = outcome.popupMessage else { break }
            let choices = NavigationShortcutPopupChoice.choices(popup)
            guard let token = outcome.confirmationToken, !choices.isEmpty else {
                throw NavigationShortcutError.unresolvedConfirmation
            }
            guard let action = try await choose(popup, choices) else {
                throw NavigationShortcutError.canceled
            }
            guard choices.contains(where: { $0.action == action }) else {
                throw NavigationShortcutError.unresolvedConfirmation
            }
            try verifyConfiguration()
            try Task.checkCancellation()
            outcome = try await client.confirmSendRouteToVehicle(token: token, btnAction: action)
        }
        guard outcome.status == "completed", outcome.popupMessage == nil else {
            throw NavigationShortcutError.unresolvedConfirmation
        }
        // Backend confirms upstream accepted the send, not that car started navigation.
        return "已提交前往\(route.destination.name)的导航，蔚来已接受发送请求，请在车机确认。"
    }
}

struct SendNavigationDestinationIntent: AppIntent {
    static var title: LocalizedStringResource = "发送目的地到车机"
    static var description = IntentDescription("直接将已选目的地或收藏路线发送到蔚来车机，无需额外确认。多个同名地点由 Siri 先消歧，仅车机强制要求时再按提示选择。")
    static var openAppWhenRun = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "目的地", requestValueDialog: "你要导航去哪里？",
               requestDisambiguationDialog: "请选择准确的目的地。")
    var destination: NavigationDestinationEntity

    static var parameterSummary: some ParameterSummary {
        Summary("发送导航到 \(\.$destination)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let store = SavedRouteStore()
        guard let route = NavigationShortcutRoute.resolve(id: destination.id, presets: store.loadPresets(),
                                                           includeChargeStops: store.defaultEnableEnergyPlanning) else {
            throw NavigationShortcutError.invalidDestination
        }
        let settings = BackendSettingsStore.shared
        let config = try settings.configuration()
        let client = BackendClient(configuration: config)
        let spoken = try await NavigationShortcutExecutor.execute(
            route: route, client: client,
            choose: { popup, choices in
                let detail = popup.content ?? "车机要求进一步确认发送方式。"
                if #available(iOS 26.0, *) {
                    // Include original upstream button titles, not invented actions.
                    let options = choices.enumerated().map { index, choice in
                        IntentChoiceOption(title: LocalizedStringResource(stringLiteral: "\(index + 1). \(choice.title)"))
                    }
                    let selected = try await requestChoice(between: options + [.cancel],
                                                           dialog: IntentDialog(stringLiteral: detail))
                    guard let index = options.firstIndex(of: selected) else { return nil }
                    return choices[index].action
                } else if choices.count == 1, let choice = choices.first {
                    try await requestConfirmation(dialog: IntentDialog(stringLiteral: detail + "。确认选择" + choice.title + "吗？"))
                    return choice.action
                }
                throw NavigationShortcutError.unresolvedConfirmation
            },
            verifyConfiguration: {
                guard try settings.configuration() == config else {
                    throw NavigationShortcutError.configurationChanged
                }
            }
        )
        if let id = route.favoriteID { store.markUsed(id: id) }
        return .result(value: spoken, dialog: IntentDialog(stringLiteral: spoken))
    }
}

struct NIOPowerSwapAssistShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SendNavigationDestinationIntent(),
            phrases: [
                "用 \(.applicationName) 导航去 \(\.$destination)",
                "用 \(.applicationName) 导航到 \(\.$destination)",
                "用 \(.applicationName) 发送导航"
            ],
            shortTitle: "发送导航",
            systemImageName: "location.fill"
        )
        AppShortcut(
            intent: QueryStationBatteryIntent(),
            phrases: [
                "用 \(.applicationName) 查询 \(\.$station) 的电池信息",
                "用 \(.applicationName) 查询 \(\.$station) 有几块75度电池",
                "在 \(.applicationName) 查询 \(\.$station) 换电站"
            ],
            shortTitle: "查询换电站电池",
            systemImageName: "battery.75percent"
        )
        AppShortcut(
            intent: SetGuardModeIntent(),
            phrases: [
                "\(.applicationName)\(\.$mode)守卫模式"
            ],
            shortTitle: "开关守卫模式",
            systemImageName: "shield.lefthalf.filled"
        )
        AppShortcut(
            intent: LockVehicleIntent(),
            phrases: [
                "\(.applicationName)锁车",
                "\(.applicationName)远程锁车",
                "\(.applicationName)锁定车辆"
            ],
            shortTitle: "远程锁车",
            systemImageName: "lock.fill"
        )
        AppShortcut(
            intent: FindVehicleIntent(),
            phrases: [
                "\(.applicationName)寻车",
                "\(.applicationName)\(\.$mode)"
            ],
            shortTitle: "寻车",
            systemImageName: "horn.blast.fill"
        )
        AppShortcut(
            intent: StartVehicleACIntent(),
            phrases: [
                "\(.applicationName)开空调",
                "\(.applicationName)开启空调",
                "\(.applicationName)开启车辆空调"
            ],
            shortTitle: "开启空调",
            systemImageName: "fan.fill"
        )
        AppShortcut(
            intent: StopVehicleACIntent(),
            phrases: [
                "\(.applicationName)关空调",
                "\(.applicationName)关闭空调",
                "\(.applicationName)关闭车辆空调"
            ],
            shortTitle: "关闭空调",
            systemImageName: "fan.slash"
        )
        AppShortcut(
            intent: UnlockVehicleDoorsIntent(),
            phrases: [
                "\(.applicationName)解锁",
                "\(.applicationName)解锁车门",
                "\(.applicationName)开锁"
            ],
            shortTitle: "解锁车门",
            systemImageName: "lock.open.fill"
        )
    }
}
