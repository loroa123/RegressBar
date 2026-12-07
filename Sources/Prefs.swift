// Prefs —— 界面语言（中文 / English / 跟随系统）与外观（浅色 / 深色 / 跟随系统）。
//
// 所有面向用户的文字用 tr("中文", "English") 取值；语言设置变更后，面板随下一次刷新（≤1 秒）切换。
// 自测固定用中文（forceChineseForSelfTest），这样自测里对中文输出的断言不受系统语言影响。

import Foundation
import AppKit

enum AppLanguage: String, CaseIterable {
    case system, zh, en
    var label: String {
        switch self {
        case .system: return tr("跟随系统", "System")
        case .zh: return "中文"
        case .en: return "English"
        }
    }
}

enum AppAppearance: String, CaseIterable {
    case system, light, dark
    var label: String {
        switch self {
        case .system: return tr("跟随系统", "System")
        case .light: return tr("浅色", "Light")
        case .dark: return tr("深色", "Dark")
        }
    }
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

private let languageKey = "uiLanguage", appearanceKey = "uiAppearance"

/// 系统首选语言是否是中文（zh-Hans / zh-Hant / zh-HK…）
func systemPrefersChinese(_ preferred: [String] = Locale.preferredLanguages) -> Bool {
    (preferred.first ?? "").lowercased().hasPrefix("zh")
}

func resolveEnglish(_ lang: AppLanguage, systemChinese: Bool) -> Bool {
    switch lang {
    case .zh: return false
    case .en: return true
    case .system: return !systemChinese
    }
}

var uiLanguage: AppLanguage = AppLanguage(rawValue: UserDefaults.standard.string(forKey: languageKey) ?? "") ?? .system {
    didSet { UserDefaults.standard.set(uiLanguage.rawValue, forKey: languageKey); isEnglish = resolveEnglish(uiLanguage, systemChinese: systemPrefersChinese()) }
}
/// 缓存的解析结果：tr() 每帧会被调用很多次，不能每次都读系统语言列表。
var isEnglish: Bool = resolveEnglish(uiLanguage, systemChinese: systemPrefersChinese())

var uiAppearance: AppAppearance = AppAppearance(rawValue: UserDefaults.standard.string(forKey: appearanceKey) ?? "") ?? .system {
    didSet { UserDefaults.standard.set(uiAppearance.rawValue, forKey: appearanceKey); applyAppearance() }
}

/// 面板（NSPopover）的外观取自菜单栏按钮所在的窗口，不跟随 NSApp.appearance，所以要单独设；由 AppDelegate 注册。
var onAppearanceChange: (() -> Void)?

func applyAppearance() {
    NSApp?.appearance = uiAppearance.nsAppearance
    onAppearanceChange?()
}

/// 取当前语言的文案。两种写法都要自然，不要机翻：中文是源文案，英文要简洁。
@inline(__always) func tr(_ zh: String, _ en: String) -> String { isEnglish ? en : zh }

/// 自测只验证逻辑，固定中文，避免被系统语言或用户设置影响。
func forceChineseForSelfTest() { isEnglish = false }

func prefsSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ cond: Bool) { if !cond { print("FAIL  \(name)"); ok = false } else { print("ok    \(name)") } }
    check("语言：zh-Hans 识别为中文", systemPrefersChinese(["zh-Hans-CN", "en-US"]))
    check("语言：en-US 不是中文", !systemPrefersChinese(["en-US", "zh-Hans"]))
    check("语言：无首选语言按非中文", !systemPrefersChinese([]))
    check("语言：跟随系统（中文系统）→ 中文", !resolveEnglish(.system, systemChinese: true))
    check("语言：跟随系统（英文系统）→ English", resolveEnglish(.system, systemChinese: false))
    check("语言：显式选择优先于系统", resolveEnglish(.en, systemChinese: true) && !resolveEnglish(.zh, systemChinese: false))
    let saved = isEnglish
    isEnglish = true;  let en = tr("中", "en")
    isEnglish = false; let zh = tr("中", "en")
    isEnglish = saved
    check("tr：按当前语言取值", en == "en" && zh == "中")
    check("外观：跟随系统不强制", AppAppearance.system.nsAppearance == nil && AppAppearance.dark.nsAppearance != nil)
    return ok
}
