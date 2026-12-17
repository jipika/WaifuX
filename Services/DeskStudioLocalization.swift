import Foundation

/// 桌搭工坊四语文案表。查找无副作用；`LocalizationService.t(_:)` 优先查询此表。
enum DeskStudioLocalization {
    struct Entry: Sendable {
        let zh: String
        let en: String
        let ja: String
        let es: String

        init(_ zh: String, _ en: String, _ ja: String, _ es: String) {
            self.zh = zh
            self.en = en
            self.ja = ja
            self.es = es
        }

        func value(_ language: LocalizationService.Language) -> String {
            switch language {
            case .chinese: return zh
            case .english: return en
            case .japanese: return ja
            case .spanish: return es
            }
        }
    }

    static func value(_ key: String, language: LocalizationService.Language) -> String? {
        entries[key]?.value(language)
    }

    static let entries: [String: Entry] = [
        "desk.window.title": Entry("桌搭工坊", "Desk Studio", "デスクスタジオ", "Estudio de escritorio"),
        "desk.menu.open": Entry("桌搭工坊…", "Desk Studio…", "デスクスタジオ…", "Estudio de escritorio…"),
        "desk.statusbar.open": Entry("桌搭工坊", "Desk Studio", "デスクスタジオ", "Estudio de escritorio"),

        "desk.view.panorama": Entry("全景", "Panorama", "パノラマ", "Panorama"),
        "desk.view.overhead": Entry("俯视", "Overhead", "俯瞰", "Vista superior"),
        "desk.view.closeup": Entry("特写", "Close-up", "クローズアップ", "Primer plano"),

        "desk.product.mat": Entry("桌垫", "Desk mat", "デスクマット", "Alfombrilla"),
        "desk.product.keycap": Entry("键帽", "Keycaps", "キーキャップ", "Teclas"),
        "desk.product.figurine": Entry("3D 摆件", "3D figurine", "3Dフィギュア", "Figura 3D"),
        "desk.product.monitor": Entry("显示器", "Monitor", "ディスプレイ", "Monitor"),

        "desk.ambient.evening": Entry("暮色", "Dusk", "夕暮れ", "Atardecer"),
        "desk.ambient.night": Entry("夜间", "Night", "夜景", "Noche"),
        "desk.ambient.toggle": Entry("切换光照氛围", "Toggle ambient light", "照明の雰囲気を切り替え", "Cambiar iluminación"),
        "desk.action.ambientToggle": Entry("切换光照氛围", "Toggle ambient light", "照明の雰囲気を切り替え", "Cambiar iluminación"),

        "desk.room.title": Entry("3D 样板间", "3D Room", "3D ルーム", "Sala 3D"),
        "desk.room.help": Entry("切换 3D 桌面样板间风格", "Switch 3D desk room style", "3D デスクルームのスタイルを切り替え", "Cambiar el estilo de la sala 3D"),
        "desk.room.walnutDusk": Entry("暖光胡桃木", "Walnut Dusk", "ウォールナット夕景", "Nogal cálido"),
        "desk.room.walnutDusk.sub": Entry("北美胡桃木桌 · 暖色台灯与暮蓝窗光", "Walnut desk · warm lamp & dusk window", "ウォールナット天板・暖色ライト", "Mesa de nogal · lámpara cálida"),
        "desk.room.midnightCyber": Entry("暗夜赛博", "Midnight Cyber", "ミッドナイトサイバー", "Ciber nocturno"),
        "desk.room.midnightCyber.sub": Entry("磨砂碳黑桌面 · 冷暖氛围光效", "Matte slate desk · neon accent lighting", "マットブラック天板・サイバー照明", "Mesa pizarra · luz ambiental neón"),
        "desk.room.minimalistDaylight": Entry("极简浅木", "Minimalist Studio", "ミニマルスタジオ", "Estudio minimalista"),
        "desk.room.minimalistDaylight.sub": Entry("北欧浅白橡木 · 清爽自然棚光", "Pale oak desk · soft daylight studio", "ライトオーク天板・自然なスタジオ光", "Roble claro · luz natural suave"),
        "desk.camera.reset": Entry("复位视角", "Reset camera", "視点をリセット", "Restablecer cámara"),
        "desk.camera.hint": Entry("拖拽微环视 · 滚轮缩放 · 双击复位", "Drag to parallax · Scroll to zoom · Double-click to reset", "ドラッグで視差回転・スクロールで拡大・ダブルクリックで戻す", "Arrastra para paralaje · Rueda para zoom · Doble clic para restablecer"),
        "desk.tryon.analyzing": Entry("正在识别桌面平面与键鼠遮挡…", "Detecting desk plane & keyboard/mouse occlusion…", "デスク平面とキーボード・マウスの遮蔽を認識中…", "Detectando plano del escritorio y oclusión…"),
        "desk.tryon.autoAligned": Entry("已自动识别桌面并精抠 %d 个桌面物件", "Auto-aligned desk with %d foreground items", "デスク平面と %d 個の前面アイテムを自動認識しました", "Escritorio alineado automáticamente con %d objetos"),
        "desk.tryon.fallbackAligned": Entry("已自动铺垫，可点击顶部「校准」微调四角", "Auto-placed mat; click Calibrate to fine-tune corners", "自動配置済み。上部の「位置調整」で微調整できます", "Colocado automáticamente; pulsa Calibrar para ajustar"),
        "desk.export.scene3DDetail": Entry("1920 × 1080 · 当前照片级视角无控件高清图", "1920 × 1080 · current photoreal view without UI", "1920 × 1080・現在の写真ビュー（UIなし）", "1920 × 1080 · vista fotorrealista actual sin UI"),
        "desk.export.ar": Entry("导出 1:1 AR 模型 (.usdz)", "Export 1:1 AR Model (.usdz)", "1:1 AR モデルを書き出す (.usdz)", "Exportar modelo AR 1:1 (.usdz)"),
        "desk.export.arDetail": Entry("真实毫米比例 · 传到 iPhone 实景摆上真书桌", "True millimeter scale · place on your real desk via iPhone AR", "実寸ミリ比率・iPhone の AR で実デスクに配置", "Escala real en mm · colócalo en tu escritorio con iPhone AR"),
        "desk.export.saveARMessage": Entry("保存 1:1 真实物理尺寸定制桌垫 AR 模型（.usdz）", "Save 1:1 physical-scale desk mat AR model (.usdz)", "実寸デスクマット AR モデル（.usdz）を保存", "Guardar modelo AR a escala real (.usdz)"),

        "desk.action.importPhoto": Entry("导入桌面照片", "Import desk photo", "デスク写真を読み込む", "Importar foto del escritorio"),
        "desk.action.share": Entry("分享与导出", "Share & export", "共有と書き出し", "Compartir y exportar"),
        "desk.action.compose": Entry("调整构图", "Adjust composition", "構図を調整", "Ajustar composición"),
        "desk.action.composeTitle": Entry("调整构图", "Adjust composition", "構図を調整", "Ajustar composición"),
        "desk.action.fit": Entry("适配画布", "Fit to canvas", "キャンバスに合わせる", "Ajustar al lienzo"),
        "desk.action.reset": Entry("重置", "Reset", "リセット", "Restablecer"),
        "desk.action.done": Entry("完成", "Done", "完了", "Listo"),
        "desk.action.cancel": Entry("取消", "Cancel", "キャンセル", "Cancelar"),
        "desk.action.close": Entry("关闭", "Close", "閉じる", "Cerrar"),
        "desk.action.hideMat": Entry("隐藏桌垫", "Hide desk mat", "デスクマットを隠す", "Ocultar alfombrilla"),
        "desk.action.showMat": Entry("显示桌垫", "Show desk mat", "デスクマットを表示", "Mostrar alfombrilla"),

        "desk.capsule.paused": Entry("已暂停", "Paused", "一時停止中", "En pausa"),
        "desk.capsule.syncing": Entry("壁纸同步中", "Synced with wallpaper", "壁紙と同期中", "Sincronizado con el fondo"),
        "desk.capsule.sample": Entry("内置示例画作", "Built-in sample", "内蔵サンプル", "Muestra integrada"),
        "desk.capsule.pickSample": Entry("使用内置示例《海岸来信》", "Use built-in sample “Coast Letter”", "内蔵サンプル「海岸来信」を使う", "Usar muestra «Carta costera»"),
        "desk.capsule.follow": Entry("跟随当前壁纸", "Follow current wallpaper", "現在の壁紙に追従", "Seguir fondo actual"),
        "desk.capsule.custom": Entry("本地印花图片", "Local artwork", "ローカル画像", "Ilustración local"),
        "desk.capsule.pause": Entry("暂停同步", "Pause syncing", "同期を一時停止", "Pausar sincronización"),
        "desk.capsule.resume": Entry("恢复同步", "Resume syncing", "同期を再開", "Reanudar sincronización"),
        "desk.capsule.titleFallback": Entry("海岸来信", "Coast Letter", "海岸来信", "Carta costera"),
        "desk.detail.entry": Entry("桌搭工坊", "Desk Studio", "デスクスタジオ", "Estudio de escritorio"),
        "desk.detail.entryHelp": Entry("在桌搭工坊里预览这张壁纸的桌面效果", "Preview this wallpaper in Desk Studio", "この壁紙をデスクスタジオでプレビュー", "Vista previa de este fondo en Desk Studio"),
        "desk.detail.artworkFailed": Entry("无法读取这张壁纸的画作文件", "Couldn't read this wallpaper's artwork", "この壁紙の画像を読み込めません", "No se pudo leer la imagen de este fondo"),
        "desk.detail.loadFailed": Entry("打开桌搭工坊失败", "Couldn't open Desk Studio", "デスクスタジオを開けませんでした", "No se pudo abrir Desk Studio"),
        "desk.detail.unsupportedDynamic": Entry("动态壁纸暂不支持带入桌搭工坊，请选择静态壁纸", "Dynamic wallpapers can't be brought into Desk Studio yet; pick a still wallpaper", "動く壁紙はまだデスクスタジオに持ち込めません。静止画の壁紙を選んでください", "Los fondos dinámicos aún no se pueden usar en Desk Studio; elige un fondo estático"),
        "desk.capsule.detail": Entry("来自壁纸详情", "From wallpaper detail", "壁紙の詳細から", "Desde el detalle del fondo"),

        "desk.spec.subtitle": Entry("4 mm 厚 · 精密锁边", "4 mm thick · precision-stitched edge", "4 mm厚・精密ステッチ", "4 mm de grosor · borde cosido"),
        "desk.spec.matSubtitle": Entry("%d mm 厚 · 精密锁边", "%d mm thick · precision-stitched edge", "%d mm厚・精密ステッチ", "%d mm de grosor · borde cosido"),
        "desk.spec.matMousepadSub": Entry("%d mm 厚 · 右侧鼠标区专用", "%d mm thick · right-side mouse pad", "%d mm厚・右側マウス専用", "%d mm de grosor · zona de ratón"),
        "desk.spec.keycap.full": Entry("全套键帽 · 热升华印图", "Full keycap set · dye-sub print", "フルキーキャップ・昇華印刷", "Juego completo · sublimación"),
        "desk.spec.keycap.full.sub": Entry("67 键全幅连画 · 原厂高度", "67-key full print · OEM profile", "67キー全面プリント・純正高さ", "67 teclas panorámicas · perfil original"),
        "desk.spec.keycap": Entry("空格键 · 热升华印图", "Space bar · dye-sublimated print", "スペースキー・昇華印刷", "Barra espaciadora · impresión por sublimación"),
        "desk.spec.keycap.sub": Entry("单键印图 · 原厂高度", "Single key print · OEM profile", "単キー印刷・純正高さ", "Impresión por tecla · perfil original"),
        "desk.spec.figurine": Entry("单件 · 树脂着色", "Single piece · painted resin", "1点・レジン着色", "Pieza única · resina pintada"),
        "desk.spec.figurine.sub": Entry("高度约 90 mm · 手工上色", "Approx. 90 mm tall · hand painted", "高さ約90mm・手塗り", "Unos 90 mm · pintada a mano"),
        "desk.spec.monitor": Entry("桌面显示器预览", "Desktop monitor preview", "デスクトップモニターのプレビュー", "Vista previa del monitor"),
        "desk.spec.monitor.sub": Entry("实时跟随当前壁纸", "Follows the current wallpaper in real time", "現在の壁紙にリアルタイムで追従", "Sigue el fondo actual en tiempo real"),
        "desk.spec.choose": Entry("选择规格", "Choose size", "サイズを選択", "Elegir tamaño"),

        "desk.compose.title": Entry("画作构图", "Artwork composition", "構図を調整", "Composición de la obra"),
        "desk.compose.preview": Entry("印刷预览", "Print preview", "印刷プレビュー", "Vista previa de impresión"),
        "desk.compose.fitMode": Entry("比例适配", "Aspect mode", "比率モード", "Modo de proporción"),
        "desk.compose.fitMode.fill": Entry("铺满画面", "Fill", "全面表示", "Rellenar"),
        "desk.compose.fitMode.fit": Entry("完整适配", "Fit", "全体表示", "Ajustar"),
        "desk.compose.monitorHint": Entry("按显示器实际比例自适应排版，避免拉伸", "Matches monitor aspect ratio without stretching", "モニター比率に合わせて歪みなく表示", "Se adapta al monitor sin deformar"),
        "desk.compose.keycapHint": Entry("调节画作在全键帽上的取景范围", "Adjust how the artwork frames across the keycaps", "キーキャップ上の構図を調整", "Ajusta el encuadre sobre las teclas"),
        "desk.visibility.title": Entry("桌面物件", "Desk items", "デスク上の小物", "Objetos del escritorio"),
        "desk.visibility.help": Entry("显示或隐藏键盘、鼠标、摆件与桌垫", "Show or hide keyboard, mouse, figurine, and mat", "キーボード・マウス・フィギュア・マットの表示切替", "Mostrar u ocultar teclado, ratón, figura y alfombrilla"),
        "desk.visibility.keyboard": Entry("机械键盘", "Keyboard", "キーボード", "Teclado"),
        "desk.visibility.mouse": Entry("无线鼠标", "Mouse", "マウス", "Ratón"),
        "desk.visibility.figurine": Entry("3D 摆件", "3D figurine", "3Dフィギュア", "Figura 3D"),
        "desk.visibility.mat": Entry("桌垫 / 鼠标垫", "Desk mat", "デスクマット", "Alfombrilla"),
        "desk.visibility.showAll": Entry("全部显示", "Show all", "すべて表示", "Mostrar todo"),
        "desk.visibility.clearForMat": Entry("仅看桌垫", "Mat only", "マットのみ", "Solo alfombrilla"),
        "desk.compose.zoom": Entry("缩放", "Zoom", "拡大縮小", "Zoom"),
        "desk.compose.offsetX": Entry("水平平移", "Horizontal shift", "水平移動", "Desplazamiento horizontal"),
        "desk.compose.offsetY": Entry("垂直平移", "Vertical shift", "垂直移動", "Desplazamiento vertical"),
        "desk.compose.rotation": Entry("旋转", "Rotation", "回転", "Rotación"),
        "desk.compose.artwork": Entry("印花来源", "Artwork source", "プリント元", "Origen de la ilustración"),
        "desk.compose.useWallpaper": Entry("跟随壁纸 / 示例", "Follow wallpaper / sample", "壁紙・サンプルに追従", "Seguir fondo / muestra"),
        "desk.capsule.useWallpaper": Entry("跟随壁纸 / 示例", "Follow wallpaper / sample", "壁紙・サンプルに追従", "Seguir fondo / muestra"),
        "desk.compose.useLocal": Entry("使用本地图片…", "Use local image…", "ローカル画像を使う…", "Usar imagen local…"),
        "desk.compose.dpiNote": Entry("300 DPI · %d × %d px", "300 DPI · %d × %d px", "300 DPI · %d × %d px", "300 DPI · %d × %d px"),
        "desk.compose.dpiNoteCapped": Entry("%d DPI · %d × %d px（长边封顶）", "%d DPI · %d × %d px (long edge capped)", "%d DPI · %d × %d px（長辺上限）", "%d DPI · %d × %d px (lado mayor limitado)"),
        "desk.compose.chooseImageMessage": Entry("选择一张作为桌垫印花的图片", "Choose an image for the mat print", "マット印刷用の画像を選択", "Elige una imagen para la alfombrilla"),

        "desk.export.title": Entry("分享与导出", "Share & export", "共有と書き出し", "Compartir y exportar"),
        "desk.export.print": Entry("导出印刷稿 PNG", "Export print artwork (PNG)", "印刷用 PNG を書き出す", "Exportar impresión PNG"),
        "desk.export.printDetail": Entry("300 DPI · %d × %d px · %@", "300 DPI · %d × %d px · %@", "300 DPI · %d × %d px · %@", "300 DPI · %d × %d px · %@"),
        "desk.export.scene": Entry("导出场景预览 PNG", "Export scene preview (PNG)", "シーンプレビューを PNG で書き出す", "Exportar vista previa PNG"),
        "desk.export.sceneDetail": Entry("1672 × 941 · 不含界面控件", "1672 × 941 · without overlays", "1672 × 941・UIなし", "1672 × 941 · sin controles"),
        "desk.export.copyText": Entry("复制分享文案", "Copy share text", "共有テキストをコピー", "Copiar texto para compartir"),
        "desk.export.copyDetail": Entry("复制当前桌搭方案说明", "Copy current desk setup summary", "現在のデスク構成をコピー", "Copia la configuración actual"),
        "desk.export.success": Entry("已导出", "Exported", "書き出しました", "Exportado"),
        "desk.export.failed": Entry("导出失败：%@", "Export failed: %@", "書き出しに失敗：%@", "Error al exportar: %@"),
        "desk.export.copied": Entry("已复制到剪贴板", "Copied to clipboard", "クリップボードにコピーしました", "Copiado al portapapeles"),
        "desk.export.saving": Entry("正在生成…", "Rendering…", "生成中…", "Generando…"),
        "desk.export.savePrintMessage": Entry("保存桌垫印刷稿", "Save desk mat print artwork", "デスクマット印刷稿を保存", "Guardar la impresión de la alfombrilla"),
        "desk.export.saveSceneMessage": Entry("保存桌搭场景预览", "Save desk scene preview", "デスクシーンのプレビューを保存", "Guardar la vista previa del escritorio"),
        "desk.export.saveSceneName": Entry("桌搭场景预览_%@.png", "DeskScene_%@.png", "デスクシーン_%@.png", "VistaEscritorio_%@.png"),

        "desk.share.mat": Entry("我正在 WaifuX 桌搭工坊搭配「%@」：%d × %d mm 桌垫，4 mm 厚精密锁边。#WaifuX #桌搭工坊", "Pairing “%@” with a %d × %d mm desk mat in WaifuX Desk Studio — 4 mm thick, precision-stitched edge. #WaifuX #DeskStudio", "WaifuX デスクスタジオで「%@」に %d × %d mm のデスクマットを合わせています。4 mm厚の精密ステッチ。 #WaifuX #デスクスタジオ", "Combinando «%@» con una alfombrilla de %d × %d mm en WaifuX Desk Studio: 4 mm de grosor y borde cosido. #WaifuX #DeskStudio"),
        "desk.share.keycap.full": Entry("我把「%@」做成了 WaifuX 桌搭工坊全套 67 键热升华键帽，搭配 %d × %d mm 桌垫。#WaifuX #桌搭工坊", "I turned “%@” into a full 67-key dye-sub keycap set in WaifuX Desk Studio, paired with a %d × %d mm mat. #WaifuX #DeskStudio", "WaifuX デスクスタジオで「%@」を67キー全面昇華キーキャップに。%d × %d mm のマットと合わせています。 #WaifuX #デスクスタジオ", "Convertí «%@» en un juego completo de 67 teclas por sublimación en WaifuX Desk Studio, con alfombrilla de %d × %d mm. #WaifuX #DeskStudio"),
        "desk.share.keycap": Entry("我把「%@」做进了 WaifuX 桌搭工坊：空格键热升华印图，搭配 %d × %d mm 桌垫。#WaifuX #桌搭工坊", "I put “%@” onto a dye-sublimated space bar in WaifuX Desk Studio, alongside a %d × %d mm desk mat. #WaifuX #DeskStudio", "WaifuX デスクスタジオで「%@」をスペースキーの昇華印刷に。%d × %d mm のデスクマットと合わせています。 #WaifuX #デスクスタジオ", "Puse «%@» en una barra espaciadora con impresión por sublimación en WaifuX Desk Studio, junto a una alfombrilla de %d × %d mm. #WaifuX #DeskStudio"),
        "desk.share.figurine": Entry("在 WaifuX 桌搭工坊用「%@」搭配了树脂 3D 摆件和 %d × %d mm 桌垫。#WaifuX #桌搭工坊", "Matching a painted resin 3D figurine with “%@” and a %d × %d mm desk mat in WaifuX Desk Studio. #WaifuX #DeskStudio", "WaifuX デスクスタジオで「%@」にレジンの3Dフィギュアと %d × %d mm のデスクマットを合わせました。 #WaifuX #デスクスタジオ", "Combiné una figura 3D de resina con «%@» y una alfombrilla de %d × %d mm en WaifuX Desk Studio. #WaifuX #DeskStudio"),
        "desk.share.monitor": Entry("在 WaifuX 桌搭工坊预览「%@」的桌面效果，搭配 %d × %d mm 同画桌垫。#WaifuX #桌搭工坊", "Previewing “%@” on my desk in WaifuX Desk Studio with a matching %d × %d mm desk mat. #WaifuX #DeskStudio", "WaifuX デスクスタジオで「%@」のデスク姿をプレビュー。同じ絵柄の %d × %d mm デスクマットを合わせています。 #WaifuX #デスクスタジオ", "Viendo «%@» en mi escritorio con WaifuX Desk Studio y una alfombrilla a juego de %d × %d mm. #WaifuX #DeskStudio"),

        "desk.cta.mat": Entry("去微信小店定制桌垫", "Customize desk mat", "マットを特注する", "Personalizar alfombrilla"),
        "desk.cta.keycap": Entry("去定制键帽", "Customize keycaps", "キーキャップを特注する", "Personalizar teclas"),
        "desk.cta.figurine": Entry("去定制 3D 摆件", "Customize 3D figurine", "3Dフィギュアを特注する", "Personalizar figura 3D"),
        "desk.cta.monitor": Entry("选择一件产品", "Pick a product", "商品を選ぶ", "Elegir un producto"),
        "desk.storefront.unconfigured": Entry("定制店铺链接尚未配置，配置后即可一键跳转。", "The custom shop link is not configured yet.", "特注ショップのリンクがまだ設定されていません。", "El enlace de la tienda aún no está configurado."),
        "desk.storefront.title": Entry("暂未接通店铺", "Shop not connected yet", "ショップ未接続", "Tienda aún no conectada"),

        "desk.import.success": Entry("已导入桌面照片", "Desk photo imported", "デスク写真を読み込みました", "Foto del escritorio importada"),
        "desk.import.failed": Entry("导入失败：%@", "Import failed: %@", "読み込みに失敗：%@", "Error al importar: %@"),
        "desk.import.panelMessage": Entry("选择一张桌面照片", "Choose a desk photo", "デスクの写真を選択", "Elige una foto del escritorio"),
        "desk.import.restoreBuiltin": Entry("恢复内置场景", "Restore built-in scene", "内蔵シーンに戻す", "Restaurar escena integrada"),
        "desk.import.calibrateHint": Entry("拖动四角对准显示器和桌垫", "Drag the corners onto your monitor and mat", "四隅をモニターとマットに合わせる", "Arrastra las esquinas al monitor y la alfombrilla"),
        "desk.import.restored": Entry("已恢复内置场景", "Built-in scene restored", "内蔵シーンに戻しました", "Escena integrada restaurada"),
        "desk.import.noImage": Entry("文件不是可解码的图片", "The file is not a decodable image", "デコードできない画像です", "El archivo no es una imagen válida"),

        "desk.hotspot.figurine": Entry("选择 3D 摆件", "Select 3D figurine", "3Dフィギュアを選択", "Seleccionar figura 3D"),
        "desk.hotspot.monitor": Entry("选择显示器", "Select monitor", "ディスプレイを選択", "Seleccionar monitor"),
        "desk.hotspot.keyboard": Entry("选择键帽", "Select keycaps", "キーキャップを選択", "Seleccionar teclas"),
        "desk.hotspot.mouse": Entry("选择桌垫", "Select desk mat", "デスクマットを選択", "Seleccionar alfombrilla"),
        "desk.calibrate.entry": Entry("校准", "Calibrate", "位置調整", "Calibrar"),
        "desk.calibrate.title": Entry("对齐实拍桌面", "Align desk photo", "写真の位置を合わせる", "Alinear foto"),
        "desk.calibrate.hint": Entry("拖动蓝色四角对准照片里的显示器屏幕，橙色四角对准桌垫四边。", "Drag the blue corners onto the monitor screen and the orange corners onto the desk mat.", "青い点をモニター画面、オレンジの点をデスクマットの四隅に合わせます。", "Arrastra las esquinas azules al monitor y las naranjas a la alfombrilla."),
        "desk.calibrate.done": Entry("完成校准", "Done", "調整完了", "Listo"),
        "desk.calibrate.reset": Entry("恢复默认位置", "Reset positions", "位置をリセット", "Restablecer posiciones"),
        "desk.calibrate.resetDone": Entry("校准位置已恢复默认", "Positions reset", "位置を初期状態に戻しました", "Posiciones restablecidas"),
        "desk.calibrate.cancel": Entry("取消", "Cancel", "キャンセル", "Cancelar"),
        "desk.calibrate.monitorLabel": Entry("显示器", "Monitor", "モニター", "Monitor"),
        "desk.calibrate.matLabel": Entry("桌垫", "Desk mat", "デスクマット", "Alfombrilla"),
        "desk.calibrate.customProps": Entry("实拍照片已包含真实键鼠，预览不再叠加内置键鼠图标。", "Your photo already shows real keyboard and mouse; built-in props are not overlaid.", "写真には実物のキーボードとマウスが写っているため、内蔵パーツは重ねません。", "La foto ya incluye teclado y ratón reales; no se superponen los integrados."),
        "desk.brand": Entry("WaifuX", "WaifuX", "WaifuX", "WaifuX"),
    ]
}
