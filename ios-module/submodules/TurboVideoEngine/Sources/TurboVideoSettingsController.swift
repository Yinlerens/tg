import Foundation
import UIKit
import Display
import SwiftSignalKit
import AccountContext
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils

private enum TurboSettingsSection: Int32 {
    case master
    case koreaVPS
    case cacheAndPrefetch
    case diagnostics
}

private enum TurboSettingsEntry: ItemListNodeEntry {
    case masterHeader(String)
    case masterEnabled(Bool)
    case masterInfo(String)

    case vpsHeader(String)
    case vpsEnabled(Bool)
    case vpsURL(String)
    case vpsToken(Bool)
    case vpsTest(String)
    case vpsInfo(String)

    case cacheHeader(String)
    case diskQuota(Int)
    case parallelConnections(Int)
    case channelPrefetch(Bool)
    case wifiFullPreload(Bool)
    case clearCache(String)

    case diagHeader(String)
    case showHUD(Bool)

    var section: ItemListSectionId {
        switch self {
        case .masterHeader, .masterEnabled, .masterInfo:
            return TurboSettingsSection.master.rawValue
        case .vpsHeader, .vpsEnabled, .vpsURL, .vpsToken, .vpsTest, .vpsInfo:
            return TurboSettingsSection.koreaVPS.rawValue
        case .cacheHeader, .diskQuota, .parallelConnections, .channelPrefetch, .wifiFullPreload, .clearCache:
            return TurboSettingsSection.cacheAndPrefetch.rawValue
        case .diagHeader, .showHUD:
            return TurboSettingsSection.diagnostics.rawValue
        }
    }

    var stableId: Int32 {
        switch self {
        case .masterHeader: return 0
        case .masterEnabled: return 1
        case .masterInfo: return 2
        case .vpsHeader: return 10
        case .vpsEnabled: return 11
        case .vpsURL: return 12
        case .vpsToken: return 13
        case .vpsTest: return 14
        case .vpsInfo: return 15
        case .cacheHeader: return 20
        case .diskQuota: return 21
        case .parallelConnections: return 22
        case .channelPrefetch: return 23
        case .wifiFullPreload: return 24
        case .clearCache: return 25
        case .diagHeader: return 30
        case .showHUD: return 31
        }
    }

    static func < (lhs: TurboSettingsEntry, rhs: TurboSettingsEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let args = arguments as! TurboSettingsArguments
        switch self {
        case let .masterHeader(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .masterEnabled(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "启用 Turbo 极速视频引擎", value: value, sectionId: self.section, style: .blocks, updated: { v in
                args.toggleMaster(v)
            })
        case let .masterInfo(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .vpsHeader(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .vpsEnabled(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "韩国 VPS 边缘缓存加速", value: value, sectionId: self.section, style: .blocks, updated: { v in
                args.toggleVPS(v)
            })
        case let .vpsURL(url):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: "边缘节点地址", label: url, sectionId: self.section, style: .blocks, action: {
                args.editVPSURL()
            })
        case let .vpsToken(configured):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: "Bearer Token (Keychain)", label: configured ? "已配置" : "未设置", sectionId: self.section, style: .blocks, action: {
                args.editVPSToken()
            })
        case let .vpsTest(status):
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: status, kind: .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                args.testVPS()
            })
        case let .vpsInfo(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .cacheHeader(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .diskQuota(gb):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: "手机 L2 稀疏缓存上限", label: "\(gb) GB", sectionId: self.section, style: .blocks, action: {
                args.cycleDiskQuota()
            })
        case let .parallelConnections(n):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: "并行分片拉流连接数", label: "\(n) 并发", sectionId: self.section, style: .blocks, action: {
                args.cycleParallelConnections()
            })
        case let .channelPrefetch(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "频道/聊天滑动预测预取", value: value, sectionId: self.section, style: .blocks, updated: { v in
                args.toggleChannelPrefetch(v)
            })
        case let .wifiFullPreload(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Wi-Fi 整片吃满缓存 (<64MB)", value: value, sectionId: self.section, style: .blocks, updated: { v in
                args.toggleWifiFullPreload(v)
            })
        case let .clearCache(usedLabel):
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: "清理 Turbo 本地视频缓存 (\(usedLabel))", kind: .destructive, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                args.clearCache()
            })
        case let .diagHeader(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .showHUD(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "播放时显示实时性能诊断 HUD", value: value, sectionId: self.section, style: .blocks, updated: { v in
                args.toggleHUD(v)
            })
        }
    }
}

private final class TurboSettingsArguments {
    let toggleMaster: (Bool) -> Void
    let toggleVPS: (Bool) -> Void
    let editVPSURL: () -> Void
    let editVPSToken: () -> Void
    let testVPS: () -> Void
    let cycleDiskQuota: () -> Void
    let cycleParallelConnections: () -> Void
    let toggleChannelPrefetch: (Bool) -> Void
    let toggleWifiFullPreload: (Bool) -> Void
    let clearCache: () -> Void
    let toggleHUD: (Bool) -> Void

    init(
        toggleMaster: @escaping (Bool) -> Void,
        toggleVPS: @escaping (Bool) -> Void,
        editVPSURL: @escaping () -> Void,
        editVPSToken: @escaping () -> Void,
        testVPS: @escaping () -> Void,
        cycleDiskQuota: @escaping () -> Void,
        cycleParallelConnections: @escaping () -> Void,
        toggleChannelPrefetch: @escaping (Bool) -> Void,
        toggleWifiFullPreload: @escaping (Bool) -> Void,
        clearCache: @escaping () -> Void,
        toggleHUD: @escaping (Bool) -> Void
    ) {
        self.toggleMaster = toggleMaster
        self.toggleVPS = toggleVPS
        self.editVPSURL = editVPSURL
        self.editVPSToken = editVPSToken
        self.testVPS = testVPS
        self.cycleDiskQuota = cycleDiskQuota
        self.cycleParallelConnections = cycleParallelConnections
        self.toggleChannelPrefetch = toggleChannelPrefetch
        self.toggleWifiFullPreload = toggleWifiFullPreload
        self.clearCache = clearCache
        self.toggleHUD = toggleHUD
    }
}

private struct TurboSettingsUIState: Equatable {
    var probeLabel: String = "测试韩国 VPS 连通性与延迟"
    var cacheUsedText: String = "计算中..."
    var tokenConfigured: Bool = !TurboVideoConfigStore.shared.edgeAuthToken.isEmpty
}

public func turboVideoSettingsController(context: AccountContext) -> ViewController {
    let uiState = ValuePromise<TurboSettingsUIState>(TurboSettingsUIState(), ignoreRepeated: true)
    let currentUIState = Atomic<TurboSettingsUIState>(value: TurboSettingsUIState())

    func updateUI(_ f: (inout TurboSettingsUIState) -> Void) {
        let next = currentUIState.modify { st in
            var copy = st
            f(&copy)
            return copy
        }
        uiState.set(next)
    }

    func refreshCacheSize() {
        DispatchQueue.global(qos: .utility).async {
            let bytes = TurboSparseCacheManager.shared.totalDiskUsageBytes()
            let formatted = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            DispatchQueue.main.async {
                updateUI { $0.cacheUsedText = formatted }
            }
        }
    }
    refreshCacheSize()

    var presentAlertImpl: ((UIAlertController) -> Void)?

    let arguments = TurboSettingsArguments(
        toggleMaster: { v in
            TurboVideoConfigStore.shared.update { $0.isEnabled = v }
        },
        toggleVPS: { v in
            TurboVideoConfigStore.shared.update { $0.enableKoreaVPS = v }
        },
        editVPSURL: {
            let alert = UIAlertController(title: "韩国 VPS 边缘地址", message: "例如 https://your-edge-domain.example.com", preferredStyle: .alert)
            alert.addTextField { tf in
                tf.text = TurboVideoConfigStore.shared.current.edgeServerBaseURL
                tf.keyboardType = .URL
                tf.autocorrectionType = .no
            }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel))
            alert.addAction(UIAlertAction(title: "保存", style: .default) { _ in
                let val = (alert.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty {
                    TurboVideoConfigStore.shared.update { $0.edgeServerBaseURL = val }
                }
            })
            presentAlertImpl?(alert)
        },
        editVPSToken: {
            let alert = UIAlertController(title: "设置 Bearer Token", message: "在韩国 VPS 上运行 tgmedia-edge print-token 获取，安全存入 iOS Keychain", preferredStyle: .alert)
            alert.addTextField { tf in
                tf.placeholder = "粘贴 64 位 Token"
                tf.isSecureTextEntry = true
                tf.autocorrectionType = .no
            }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel))
            alert.addAction(UIAlertAction(title: "保存", style: .default) { _ in
                let val = (alert.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                TurboVideoConfigStore.shared.edgeAuthToken = val
                updateUI { $0.tokenConfigured = !val.isEmpty }
            })
            presentAlertImpl?(alert)
        },
        testVPS: {
            let url = TurboVideoConfigStore.shared.current.edgeServerBaseURL
            let tok = TurboVideoConfigStore.shared.edgeAuthToken
            updateUI { $0.probeLabel = "正在测试 \(url)..." }
            TurboEdgeHTTPClient.shared.probeHealth(baseURL: url, token: tok) { result in
                DispatchQueue.main.async {
                    switch result {
                    case let .success((rtt, summary)):
                        updateUI { $0.probeLabel = "连接成功: \(rtt)ms · \(summary)" }
                    case let .failure(err):
                        updateUI { $0.probeLabel = "连接失败: \(err.localizedDescription)" }
                    }
                }
            }
        },
        cycleDiskQuota: {
            let options = [5, 10, 20, 50]
            let cur = TurboVideoConfigStore.shared.current.maxLocalDiskCacheGB
            let next = options.first(where: { $0 > cur }) ?? options[0]
            TurboVideoConfigStore.shared.update { $0.maxLocalDiskCacheGB = next }
        },
        cycleParallelConnections: {
            let options = [2, 4, 6, 8]
            let cur = TurboVideoConfigStore.shared.current.parallelRangeConnections
            let next = options.first(where: { $0 > cur }) ?? options[0]
            TurboVideoConfigStore.shared.update { $0.parallelRangeConnections = next }
        },
        toggleChannelPrefetch: { v in
            TurboVideoConfigStore.shared.update { $0.enableChannelPrefetch = v }
        },
        toggleWifiFullPreload: { v in
            TurboVideoConfigStore.shared.update { $0.enableWifiFullPreload = v }
        },
        clearCache: {
            DispatchQueue.global(qos: .userInitiated).async {
                TurboSparseCacheManager.shared.clearAllDiskAndRAMCache()
                refreshCacheSize()
            }
        },
        toggleHUD: { v in
            TurboVideoConfigStore.shared.update { $0.showDebugHUD = v }
        }
    )

    let signal = combineLatest(
        queue: .mainQueue(),
        context.sharedContext.presentationData,
        TurboVideoConfigStore.shared.settingsSignal,
        uiState.get()
    ) |> map { presentationData, settings, ui -> (ItemListControllerState, (ItemListNodeState, Any)) in
        var entries: [TurboSettingsEntry] = []
        entries.append(.masterHeader("TURBO VIDEO ENGINE"))
        entries.append(.masterEnabled(settings.isEnabled))
        entries.append(.masterInfo("使用 L1 内存热窗 + L2 稀疏大磁盘缓存 + 本地零拷贝代理 + 原生 AVPlayer 硬件管线替代原版保守分片播放。可随时关闭做 A/B 对比。"))

        entries.append(.vpsHeader("韩国 VPS 私人媒体边缘节点"))
        entries.append(.vpsEnabled(settings.enableKoreaVPS))
        entries.append(.vpsURL(settings.edgeServerBaseURL))
        entries.append(.vpsToken(ui.tokenConfigured))
        entries.append(.vpsTest(ui.probeLabel))
        entries.append(.vpsInfo("端到端加密的 Secret Chat 视频严格隔离，永不经过外部 VPS；VPS 不可达时 1.5 秒自动无感熔断回退到本地高优 MTProto。"))

        entries.append(.cacheHeader("以空间换时间 & 预热策略"))
        entries.append(.diskQuota(settings.maxLocalDiskCacheGB))
        entries.append(.parallelConnections(settings.parallelRangeConnections))
        entries.append(.channelPrefetch(settings.enableChannelPrefetch))
        entries.append(.wifiFullPreload(settings.enableWifiFullPreload))
        entries.append(.clearCache(ui.cacheUsedText))

        entries.append(.diagHeader("性能诊断"))
        entries.append(.showHUD(settings.showDebugHUD))

        let controllerState = ItemListControllerState(
            presentationData: ItemListPresentationData(presentationData),
            title: .text("Turbo 极速视频"),
            leftNavigationButton: nil,
            rightNavigationButton: nil,
            backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back),
            animateChanges: true
        )
        let listState = ItemListNodeState(
            presentationData: ItemListPresentationData(presentationData),
            entries: entries,
            style: .blocks,
            animateChanges: true
        )
        return (controllerState, (listState, arguments))
    }

    let controller = ItemListController(context: context, state: signal)
    presentAlertImpl = { [weak controller] alert in
        controller?.present(alert, animated: true)
    }
    return controller
}
