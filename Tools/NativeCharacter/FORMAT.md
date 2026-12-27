# Native Character V3 · 数据约定、多骨骼与 CLI 参考

## 运行环境

Python 3.11+、Pillow 10+、NumPy 1.26+、OpenCV（`cv2`）；视频烘焙需 PATH 中的 `ffmpeg`（libx264）与 `ffprobe`，原生渲染需兼容本机架构的 `wallpaper-wgpu` 与配套 `assets/`（可选同级 `capture_frame` 加速裸包单帧校验）。按优先级读取 `--resources T_RESOURCES`、环境变量 `WAIFUX_RESOURCES`、程序旁 `local.json`（`{"resources":"T_RESOURCES"}`）或 `/Applications/WaifuX.app/Contents/Resources`。

```sh
NC="$HOME/.agents/skills/native-character/nc.py"
python3 -B "$NC" doctor
python3 -B "$NC" demo signal-v3 --multibone
python3 -B "$NC" run signal-v3/character.json
# 人工确认 review.png 与 cyan_review.png 后：
python3 -B "$NC" run signal-v3/character.json --approve T_APPROVED_DIGEST --pack --zip --verify-pkg
```

## V3 新增 CLI 子命令

| 命令 | 用途 | 关键参数与输出 |
|---|---|---|
| `brief <parts...>` | 生成缺件清单与 NB3 Canvas-Lock 提示词模板 | 输出 `needed`、`instructions`、`promptTemplates`、`review` |
| `register <raw> <ref> <out>` | SIFT+ECC 预乘透明配准 + 可选原画回投 / 补底 | `--reproject`、`--protect x0,y0,x1,y1`、`--underpaint <arm.png>`、`--exclude-ref x0,y0,x1,y1`、`--dilate 8` |
| `qa <ref> <body> <out.jpg>` | 输出 5 联高亮青底 `#00E6E6` 露底质检图 | `--fg <arm.png>`（可多传）、`--front <cape.png>`、`--shift dx,dy`、`--box x0,y0,x1,y1`；返回 `restackMAE`、`viewHoles`、`fullCanvasHoles`、`shiftedHoles` |
| `grid <layer.png> <out.jpg>` | 叠加全画布坐标网格以精确读取关节枢轴 | `--step 100`、`--minor 50`、`--mark elbow:1725,650`、`--full-canvas` |
| `clean-hover <src.png> <out.png>` | 收紧悬停高亮层并对裁剪内边界归零羽化 | `--box x0,y0,x1,y1`、`--dilate 10`、`--fade 36`、`--feather 2.5`；返回 `innerEdgeMaxAlpha`（应全为 0） |
| `pack <scene_dir> <out_dir>` | 文件闭包检查 + `PKGV0013` `scene.pkg` 打包 | `--zip <out.zip>`、`--verify`（孤立裸 `scene.pkg` 渲染校验 `MAE <= 0.5` 与零 loader 警告）、`--size 1280x720` |

## 清单格式（Schema 2 与 Schema 3）

UTF-8 JSON，≤1 MiB；只接受清单同目录或子目录的本地 PNG/JPEG/WEBP（禁绝对路径、上跳、符号链接、远程 URL）。单图 ≤1600 万像素且边长 ≤8192、≤64 MiB；整组 ≤4800 万像素、256 MiB。前景必须为真透明 RGBA（`minAlpha == 0` 且 `maxAlpha > 64`）。

| 键 | 约定 |
|---|---|
| `schema` | `2`（V2 单骨/柔边模式）或 `3`（完整支持 `tightCrop` 与分层多骨骼 `rig`） |
| `skillID`、`title` | 可选 `native-character` 与场景标题 |
| `reference`、`background` | 原稿与干净底图，等大，各边 ≥64 |
| `seconds`、`fps` | 整数 2–20 秒；24、30 或 60 帧 |
| `parts` | 从后向前 1–64 件；每件含 `name`、`file`、`center:[x,y]`（左上归一化 0–1） |
| `focus` | 放大检视框 `[左,上,右,下]`（0–1），覆盖头颈肩、下颌与遮挡接缝 |
| `swatches` | 最多 32 个 `{name,reference,sample}`，取中位色，ΔE76 > 3 退回 |
| `links` | 最多 64 个 `{a,uv,b,target,hold?,tolerance?,minRelease?}` 接触约束 |

### Schema 3 新增部件字段

- **`tightCrop: true`**（可选，配 `alphaThresh: 3`、`cropPad: 16`）：自动清除 `alpha <= 3` 的透明振铃噪点并按真实紧包围盒裁剪，同时自动补偿 `center` 保持画布像素零偏移，彻底杜绝大贴图撞 MDLE 顶点/矩阵上限。
- **`rig`**（可选，与 `parent`/`blend`/`motion` 互斥；支持三种解剖学绑定模式）：
  1. **纯静态底板（推荐用于所有 `body` 与前压披肩层）**：
     ```json
     "rig": { "type": "static" }
     ```
  2. **纯旋转多骨骼链（推荐用于肩→肘→腕手臂、双马尾、长袖）**：
     ```json
     "rig": {
       "type": "chain",
       "coord": "canvas",
       "gridPx": 10,
       "transition": 0.22,
       "rigidTip": true,
       "pinAxis": [[0.38, 0.455], [0.38, 0.427]],
       "joints": [
         {"name": "shoulder", "pos": [0.388, 0.444], "deg": 0.9, "cycles": 3, "phase": 0.0},
         {"name": "elbow",    "pos": [0.383, 0.383], "deg": 2.6, "cycles": 3, "phase": 0.0},
         {"name": "wrist",    "pos": [0.413, 0.325], "deg": -1.5, "cycles": 3, "phase": 0.0}
       ]
     }
     ```
     - `coord`：`canvas`（默认，画布归一化 0–1，与 `grid` 实测像素除以宽高一致）或 `uv`（局部贴图归一化）。
     - 每个 joint 支持简谐 `{deg, cycles, phase}` 或闭合关键帧 `keys: [[t, deg], ...]`（首尾 `t=0` 与 `t=1` 角度一致，纯旋转零缩放）。
     - `rigidTip: true` 保证末节（手掌、握持物）权重 100% 锁定到末骨，审计要求刚性点距漂移 `< 0.01px`。
  3. **解剖折线刚体铰链（推荐用于喝饮品抬瓶、回眸拽领等肘折线刚体旋转）**：
     ```json
     "rig": {
       "type": "hinge",
       "coord": "canvas",
       "gridPx": 10,
       "crease": [[0.791, 0.264], [0.837, 0.339]],
       "pivot": [0.842, 0.317],
       "blendPx": 24,
       "side": 1,
       "deg": 4.0,
       "cycles": 1,
       "phase": 0.0
     }
     ```

### Schema 2 兼容字段

V2 全部字段（`role`、`anchor`、`parent`、`depth`、`motion`、`keys`、`blend`、`grade`、`group`/`pose`/`show`）保持 100% 原样兼容。

## 审计与返回约定

- 退出码：`0` = 当前阶段完成（含 `awaitingReview`）；`2` = 缺件或偏色（`needsArt`）；`1` = 格式/校验失败。
- 静态审片同时输出 `review.png`、`assembled.png` 与 `cyan_review.png`（青底透底查验）。
- 模型审计直接从磁盘读回实际写出的 `MDLV0019/MDLS0001/MDLA0002` 二进制，按帧复算层级正向运动学，校验可见三角形有向面积比在 `(0.03, 3.0)`、缩放恒为 `1`、刚性段零漂移、循环首尾无缝。
- `pack --verify` 在仅含单个 `scene.pkg` 的隔离裸目录里渲染并比对松散源，必须零 loader 告警且像素误差 `MAE <= 0.5`。
