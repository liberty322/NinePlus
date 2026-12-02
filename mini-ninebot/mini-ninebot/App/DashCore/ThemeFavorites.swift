// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// User-starred dashboard themes.
///
/// Persisted as a comma-separated list of theme raw values (e.g. `"cyber,apex"`) so the
/// format is identical on iOS (`UserDefaults`) and Android (`SharedPreferences`).
/// Legacy aliases (`bmw`) resolve through `DashboardTheme.fromSaved`; unknown ids
/// (e.g. a theme removed in a later release) are silently dropped.
public enum ThemeFavorites {
    public static let storageKey = "nd_theme_favorites"

    /// Parses the persisted value into a set of themes.
    public static func decode(_ raw: String?) -> Set<DashboardTheme> {
        guard let raw, !raw.isEmpty else { return [] }
        var result = Set<DashboardTheme>()
        for part in raw.split(separator: ",") {
            if let theme = DashboardTheme.fromSaved(String(part)) {
                result.insert(theme)
            }
        }
        return result
    }

    /// Serialises favourites in catalogue order so the stored value is deterministic.
    public static func encode(_ favorites: Set<DashboardTheme>) -> String {
        ordered(favorites).map(\.rawValue).joined(separator: ",")
    }

    /// Returns a copy with `theme` added (if absent) or removed (if present).
    public static func toggling(_ theme: DashboardTheme, in favorites: Set<DashboardTheme>) -> Set<DashboardTheme> {
        var next = favorites
        if next.contains(theme) {
            next.remove(theme)
        } else {
            next.insert(theme)
        }
        return next
    }

    /// Favourites in catalogue order.
    public static func ordered(_ favorites: Set<DashboardTheme>) -> [DashboardTheme] {
        DashboardTheme.allCases.filter { favorites.contains($0) }
    }

    /// Full catalogue with favourites pinned to the front; both groups keep catalogue order.
    public static func pinnedFirst(_ favorites: Set<DashboardTheme>) -> [DashboardTheme] {
        let all = DashboardTheme.allCases
        return all.filter { favorites.contains($0) } + all.filter { !favorites.contains($0) }
    }
}
