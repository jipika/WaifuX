# Nano Banana 3（`agy_image`）严格 Live2D 拆件提示词速查

在制作新角色动态壁纸时，**始终以用户原稿作为唯一主参考**，不要拿上一轮生成图再二次重绘。优先调用本机 `agy_image`（Nano Banana 3）出原生真透明 RGBA（`aspectRatio: "1:1"` 或与原稿一致），然后立刻用 `nc.py register` + `nc.py qa` 验收。

---

## 模板 1：前景独立闭环肢体 / 手持道具（如揉眼臂、举瓶臂、抱玩偶双臂）

适用：所有需要相对躯干独立旋转的臂、手、袖、握持物。

```text
Canvas Lock Live2D asset extraction from the reference image:
- Keep the EXACT canvas framing, position, scale, anime line art weight, colors, and lighting of the reference image (zero crop, zero zoom, zero repositioning).
- Isolate ONLY <部件描述，如：the character's raised left arm including the fist, white ruffled cuff, and full yellow sleeve> on a TRUE transparent alpha background (no fake checkerboard, no drop shadow, no glow halo).
- Complete the hidden joint end as a 100% opaque, smoothly rounded closed-contour sleeve cap extending ~20-30px past the shoulder/elbow socket so it can rotate freely without ever showing a flat cut or translucent seam.
- Cleanly remove any crossing hair strands, face parts, or background objects overlapping the hand/fingers while keeping exact original finger count and line art.
- Do NOT include the head, torso, hair, or other limbs. No text, no borders.
```

**回投提示**：跑 `nc.py register raw.png ref.png out/arm.png --reproject --protect x0,y0,x1,y1` 时，把新画出来的圆弧肩盖和被清干净杂发的指节区加进 `--protect`，其余可见区自动回投原稿高清锐利像素。

---

## 模板 2：隐藏面 100% 不透明补底底板（去手臂/去道具本体）

适用：前景件移开后会露出的脸颊、闭眼、嘴唇、胸口、衣领、白肩袖、外套下摆。

```text
Canvas Lock Live2D hidden-surface underpaint from the reference image:
- Keep the EXACT canvas framing, position, scale, head, facial expression, hair, lower outfit/cardigan hems, and legs of the reference image pixel-aligned.
- Completely remove ONLY <待移除的前景件，如：the raised left arm and hand / the plush bunny and holding forearms>.
- Paint the newly exposed hidden areas (<被遮挡区域，如：cheek, shoulder socket, white blouse collar, bow, and continuous yellow cardigan side>) 100% opaque with matching anime cel-shading and crisp dark ink outlines, leaving ZERO ghosting or translucent remnants of the removed limb.
- Output on a TRUE transparent alpha background (no fake checkerboard). No text, no background scenery.
```

**补底提示**：跑 `nc.py register raw_body.png ref.png out/body.png --underpaint out/arm.png --dilate 8 --exclude-ref <前景臂框>`，遮挡区外 100% 保持原稿无损像素，仅在前景背后无缝切入 NB3 不透明补底。

---

## 模板 3：关节前压覆盖件（如白蕾丝披肩、衣领、外套前襟）

适用：原画中衣服领口/披肩本身压在手臂肩根前方（例如眩晕双臂上方的白披肩），做成 4 层结构 `body -> armL -> armR -> cape_front` 最自然：
- 若原稿该区域色彩与下方袖子区分清晰，可直接从原稿提取实心前压片并补 1px 柔和边缘；
- 若与前景缠绕复杂，用模板 1 单独抽一层 `cape_front`（只保留披肩与压在袖根前的完整描边）。

---

## 模板 4：交互悬停全彩点亮层（如黑白漫画格悬停变彩）

适用：底图保留未改动原画，悬停时叠加全彩版本并用 `nc.py clean-hover` 收紧遮罩防止硬切竖缝。

```text
Exact composition lock full-color recoloring of the reference panel:
- Keep EVERY line, prop, character contour, framing, and pixel position 100% IDENTICAL to the reference image (zero redrawing of shapes, zero shifting).
- Colorize the character and warm highlights smoothly in the exact palette of the main character artwork, keeping surrounding ink frames and foreground props crisp and unaltered.
```

配准并切到角色遮罩后，务必执行：
```sh
python3 -B "$NC" clean-hover raw_hover.png clean_hover.png --box x0,y0,x1,y1 --dilate 10 --fade 36
```
核对返回的 `innerEdgeMaxAlpha` 全部为 `0`。

---

## 常见避坑检查

- **提示词撞内容审核拒图**：避免出现敏感身体部位词，一律改用标准服装结构词（`white blouse`、`cardigan torso`、`shoulder collar`、`upper bodice fabric`）。
- **生成了带假灰白棋盘格的 RGB 图**：直接废弃重跑；所有输入进入 `nc.py` 前须确认 `mode == RGBA` 且四角 `alpha == 0`。
- **青底 `qa.jpg` 出现任何青色洞或浅灰横带**：说明底板补底面积不够或前景有羽化截断，立刻扩大补底或重出完整闭环前景件，绝不硬着头皮进骨骼绑定。
