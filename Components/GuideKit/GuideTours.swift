import Foundation

// MARK: - WaifuX GuideKit · 精简操作指引脚本
// 只保留「怎么用 / 不提示容易不知道的操作」，删掉开发术语与显而易见的按钮说明。
// 四语（es/en/zh/ja）文案在 Services/LocalizationService.swift 同步维护。
// 文案大改后 bump contentVersion，让存量用户定向看一次新版，之后不再周期性打扰。

enum GuideTours {

    /// tab → 该页操作指引（动漫页和图标工坊操作直观，不弹自动遮罩）。
    static func tour(for tab: MainTab) -> GuideTour? {
        switch tab {
        case .home:
            return home
        case .wallpaperExplore:
            return explore
        case .mediaExplore:
            return media
        case .myMedia:
            return library
        case .animeExplore, .iconStudio:
            return nil
        }
    }

    // MARK: 首页（4 步）

    static let home = GuideTour(
        id: "home",
        contentVersion: 3,
        steps: [
            GuideStep(
                anchor: .homeTabBar,
                titleKey: "guide.home.tabs.title",
                bodyKey: "guide.home.tabs.body"
            ),
            GuideStep(
                anchor: .homeHero,
                titleKey: "guide.home.hero.title",
                bodyKey: "guide.home.hero.body"
            ),
            GuideStep(
                anchor: .homeHeroActions,
                titleKey: "guide.home.heroActions.title",
                bodyKey: "guide.home.heroActions.body"
            ),
            GuideStep(
                anchor: .menubarStatusItem,
                titleKey: "guide.home.menubar.title",
                bodyKey: "guide.home.menubar.body"
            )
        ]
    )

    // MARK: 静态壁纸（2 步）

    static let explore = GuideTour(
        id: "wallpaperExplore",
        contentVersion: 3,
        steps: [
            GuideStep(
                anchor: .exploreSourceMenu,
                titleKey: "guide.explore.source.title",
                bodyKey: "guide.explore.source.body"
            ),
            GuideStep(
                anchor: .exploreActionCircles,
                titleKey: "guide.circles.title",
                bodyKey: "guide.circles.body"
            )
        ]
    )

    // MARK: 动态壁纸（2 步）

    static let media = GuideTour(
        id: "mediaExplore",
        contentVersion: 3,
        steps: [
            GuideStep(
                anchor: .mediaSourceMenu,
                titleKey: "guide.media.source.title",
                bodyKey: "guide.media.source.body"
            ),
            GuideStep(
                anchor: .mediaActionCircles,
                titleKey: "guide.media.circles.title",
                bodyKey: "guide.media.circles.body"
            )
        ]
    )

    // MARK: 我的库（4 步）

    static let library = GuideTour(
        id: "myMedia",
        contentVersion: 3,
        steps: [
            // 仅「下载」子页显示；在「收藏」页会自动跳过
            GuideStep(
                anchor: .libraryImportButton,
                titleKey: "guide.library.import.title",
                bodyKey: "guide.library.import.body"
            ),
            GuideStep(
                anchor: nil,
                titleKey: "guide.library.organize.title",
                bodyKey: "guide.library.organize.body"
            ),
            GuideStep(
                anchor: .libraryEditButton,
                titleKey: "guide.library.edit.title",
                bodyKey: "guide.library.edit.body"
            ),
            GuideStep(
                anchor: .libraryMoreMenuButton,
                titleKey: "guide.library.more.title",
                bodyKey: "guide.library.more.body"
            )
        ]
    )

    // MARK: 壁纸详情（3 步；仅壁纸/动态详情触发）

    static let detail = GuideTour(
        id: "detail",
        contentVersion: 3,
        steps: [
            GuideStep(
                anchor: .detailActionRow,
                titleKey: "guide.detail.action.title",
                bodyKey: "guide.detail.action.body"
            ),
            GuideStep(
                anchor: .detailAuthorLink,
                titleKey: "guide.detail.author.title",
                bodyKey: "guide.detail.author.body"
            ),
            GuideStep(
                anchor: nil,
                titleKey: "guide.detail.keyboard.title",
                bodyKey: "guide.detail.keyboard.body"
            )
        ]
    )

    // MARK: 设置页总览（3 步；不自动弹出，点左下角「操作指引」手动播放）

    static let settingsOverview = GuideTour(
        id: "settingsOverview",
        contentVersion: 3,
        steps: [
            GuideStep(
                anchor: .settingsTabGeneral,
                titleKey: "guide.settings.general.title",
                bodyKey: "guide.settings.general.body"
            ),
            GuideStep(
                anchor: .settingsTabWorkshop,
                titleKey: "guide.settings.accounts.title",
                bodyKey: "guide.settings.accounts.body"
            ),
            GuideStep(
                anchor: .settingsTabScheduler,
                titleKey: "guide.settings.scheduler.title",
                bodyKey: "guide.settings.scheduler.body"
            )
        ]
    )

    // MARK: 动态锁屏（1 步；仅用户手动把开关从关拨到开时触发）

    static let lockscreen = GuideTour(
        id: "lockscreen",
        contentVersion: 3,
        steps: [
            GuideStep(
                anchor: .lockscreenStatusRow,
                titleKey: "guide.lockscreen.status.title",
                bodyKey: "guide.lockscreen.status.body"
            )
        ]
    )
}
