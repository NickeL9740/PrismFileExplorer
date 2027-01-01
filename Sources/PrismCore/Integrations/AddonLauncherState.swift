import Foundation

/// 插件九宫格收集器分组结果（常用固定区 + 更多插件区）
public struct AddonLauncherPartition: Sendable {
    public let favorites: [PrismPluginManifest]
    public let more: [PrismPluginManifest]
    public let isUsingDefaultFavorites: Bool
    public let totalEnabledCount: Int

    public init(
        favorites: [PrismPluginManifest],
        more: [PrismPluginManifest],
        isUsingDefaultFavorites: Bool,
        totalEnabledCount: Int
    ) {
        self.favorites = favorites
        self.more = more
        self.isUsingDefaultFavorites = isUsingDefaultFavorites
        self.totalEnabledCount = totalEnabledCount
    }
}

/// 纯函数状态机：管理插件九宫格收集器的常用分组、置顶/取消置顶、左右排序、搜索过滤与工具栏平铺折叠边界
public enum AddonLauncherState {

    public static let defaultFavoriteLimit = 12

    /// 将已启用插件划分为「常用插件」与「更多插件」两部分
    /// - 仅当 `!hasCustomizedFavorites && favoriteIDs.isEmpty` 时，自动将前 `defaultFavoriteLimit`（默认 12）个已启用插件作为常用区，其余归入更多区
    /// - 当用户已手动自定义过（`hasCustomizedFavorites == true`）时，严格按照 `favoriteIDs` 展示（允许为空，不再复活默认 12 项），其余归入更多区
    public static func partition(
        enabledPlugins: [PrismPluginManifest],
        favoriteIDs: [String],
        hasCustomizedFavorites: Bool = false,
        defaultFavoriteLimit: Int = AddonLauncherState.defaultFavoriteLimit
    ) -> AddonLauncherPartition {
        let usingDefaults = !hasCustomizedFavorites && favoriteIDs.isEmpty
        guard !enabledPlugins.isEmpty else {
            return AddonLauncherPartition(favorites: [], more: [], isUsingDefaultFavorites: usingDefaults, totalEnabledCount: 0)
        }

        if usingDefaults {
            let limit = max(0, defaultFavoriteLimit)
            let favs = Array(enabledPlugins.prefix(limit))
            let more = Array(enabledPlugins.dropFirst(favs.count))
            return AddonLauncherPartition(
                favorites: favs,
                more: more,
                isUsingDefaultFavorites: true,
                totalEnabledCount: enabledPlugins.count
            )
        }

        let byID = Dictionary(uniqueKeysWithValues: enabledPlugins.map { ($0.id, $0) })
        var favs: [PrismPluginManifest] = []
        var seenFav = Set<String>()
        for id in favoriteIDs {
            if let plugin = byID[id], seenFav.insert(id).inserted {
                favs.append(plugin)
            }
        }
        let more = enabledPlugins.filter { !seenFav.contains($0.id) }
        return AddonLauncherPartition(
            favorites: favs,
            more: more,
            isUsingDefaultFavorites: false,
            totalEnabledCount: enabledPlugins.count
        )
    }

    /// 跨本地化名称、原始名称、描述与插件 ID 的大小写不敏感检索
    public static func filter(plugins: [PrismPluginManifest], query: String) -> [PrismPluginManifest] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return plugins }
        return plugins.filter { plugin in
            plugin.id.lowercased().contains(trimmed)
                || plugin.name.lowercased().contains(trimmed)
                || plugin.localizedName.lowercased().contains(trimmed)
                || plugin.description.lowercased().contains(trimmed)
                || plugin.localizedDescription.lowercased().contains(trimmed)
        }
    }

    /// 将指定插件固定到常用区末尾（若尚未自定义且 `favoriteIDs` 为空，先物化当前默认前 N 个再追加，避免其他默认项突然消失）
    public static func pin(
        pluginID: String,
        into favoriteIDs: [String],
        enabledPlugins: [PrismPluginManifest],
        hasCustomizedFavorites: Bool = false,
        defaultFavoriteLimit: Int = AddonLauncherState.defaultFavoriteLimit
    ) -> [String] {
        var current = materializeFavoriteIDs(
            favoriteIDs: favoriteIDs,
            enabledPlugins: enabledPlugins,
            hasCustomizedFavorites: hasCustomizedFavorites,
            defaultFavoriteLimit: defaultFavoriteLimit
        )
        if !current.contains(pluginID) {
            current.append(pluginID)
        }
        return current
    }

    /// 将指定插件从常用区移回「更多插件」
    public static func unpin(
        pluginID: String,
        from favoriteIDs: [String],
        enabledPlugins: [PrismPluginManifest],
        hasCustomizedFavorites: Bool = false,
        defaultFavoriteLimit: Int = AddonLauncherState.defaultFavoriteLimit
    ) -> [String] {
        var current = materializeFavoriteIDs(
            favoriteIDs: favoriteIDs,
            enabledPlugins: enabledPlugins,
            hasCustomizedFavorites: hasCustomizedFavorites,
            defaultFavoriteLimit: defaultFavoriteLimit
        )
        current.removeAll { $0 == pluginID }
        return current
    }

    /// 在常用区内左移（delta = -1）或右移（delta = +1）指定插件
    public static func moveFavorite(
        pluginID: String,
        delta: Int,
        in favoriteIDs: [String],
        enabledPlugins: [PrismPluginManifest],
        hasCustomizedFavorites: Bool = false,
        defaultFavoriteLimit: Int = AddonLauncherState.defaultFavoriteLimit
    ) -> [String] {
        var current = materializeFavoriteIDs(
            favoriteIDs: favoriteIDs,
            enabledPlugins: enabledPlugins,
            hasCustomizedFavorites: hasCustomizedFavorites,
            defaultFavoriteLimit: defaultFavoriteLimit
        )
        guard let idx = current.firstIndex(of: pluginID) else { return current }
        let targetIdx = idx + delta
        guard targetIdx >= 0, targetIdx < current.count else { return current }
        current.swapAt(idx, targetIdx)
        return current
    }

    /// 计算顶部工具栏直接平铺 Addon 图标在展开/收起边界下的可见项与折叠数量
    public static func visibleInlineToolbarAddonIDs(
        allPinnedIDs: [String],
        expanded: Bool,
        maxVisible: Int
    ) -> (visible: [String], hiddenCount: Int) {
        let clampedMax = max(1, maxVisible)
        if expanded || allPinnedIDs.count <= clampedMax {
            return (allPinnedIDs, 0)
        }
        let visible = Array(allPinnedIDs.prefix(clampedMax))
        return (visible, allPinnedIDs.count - visible.count)
    }

    private static func materializeFavoriteIDs(
        favoriteIDs: [String],
        enabledPlugins: [PrismPluginManifest],
        hasCustomizedFavorites: Bool,
        defaultFavoriteLimit: Int
    ) -> [String] {
        let enabledIDSet = Set(enabledPlugins.map(\.id))
        if !hasCustomizedFavorites && favoriteIDs.isEmpty {
            return Array(enabledPlugins.prefix(max(0, defaultFavoriteLimit))).map(\.id)
        }
        var cleaned: [String] = []
        var seen = Set<String>()
        for id in favoriteIDs where enabledIDSet.contains(id) {
            if seen.insert(id).inserted {
                cleaned.append(id)
            }
        }
        return cleaned
    }
}
