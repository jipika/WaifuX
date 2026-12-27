"""Strict Live2D NB3 layer preparation: SIFT+ECC registration, original-pixel reprojection,
opaque hidden-surface underpainting, anti-seam hover masks, cyan-backdrop QA, and joint grids.
"""
from pathlib import Path
import numpy as np
from PIL import Image, ImageDraw, ImageFont

from art import require


def load_font(size=18):
    for candidate in (
        '/System/Library/Fonts/STHeiti Medium.ttc',
        '/System/Library/Fonts/PingFang.ttc',
        '/System/Library/Fonts/Helvetica.ttc',
    ):
        if Path(candidate).is_file():
            try:
                return ImageFont.truetype(candidate, size)
            except Exception:
                pass
    try:
        return ImageFont.load_default(size=size)
    except TypeError:
        return ImageFont.load_default()


def tight_crop_rgba(rgba: np.ndarray, alpha_thresh: int = 3, pad: int = 24):
    """Strip invisible Lanczos ringing (alpha <= alpha_thresh) and compute a tight crop.
    Prevents 2048x2048 empty-border mesh blowups and MDLE matrix count mismatches.
    """
    require(rgba.ndim == 3 and rgba.shape[2] == 4, 'expected HxWx4 RGBA array')
    clean = rgba.copy()
    clean[clean[..., 3] <= alpha_thresh] = 0
    ys, xs = np.where(clean[..., 3] > alpha_thresh)
    require(len(xs) > 0, 'layer has no visible pixels above alpha threshold')
    x0 = max(0, int(xs.min()) - pad)
    y0 = max(0, int(ys.min()) - pad)
    x1 = min(clean.shape[1], int(xs.max()) + 1 + pad)
    y1 = min(clean.shape[0], int(ys.max()) + 1 + pad)
    crop = clean[y0:y1, x0:x1].copy()
    cw, ch = x1 - x0, y1 - y0
    cx_full = x0 + cw / 2.0
    cy_full = y0 + ch / 2.0
    return crop, x0, y0, cx_full, cy_full


def _to_gray_u8(rgba: np.ndarray):
    import cv2 as cv
    a = rgba[..., 3:4].astype(np.float32) / 255.0
    comp = rgba[..., :3].astype(np.float32) * a + 128.0 * (1.0 - a)
    return cv.cvtColor(np.clip(comp, 0, 255).astype(np.uint8), cv.COLOR_RGB2GRAY)


def _warp_premultiplied(rgba: np.ndarray, M: np.ndarray, size_wh):
    import cv2 as cv
    f = rgba.astype(np.float32)
    a = f[..., 3:4] / 255.0
    pm = np.concatenate([f[..., :3] * a, f[..., 3:4]], axis=-1)
    warped_pm = cv.warpAffine(
        pm, M, size_wh, flags=cv.INTER_LANCZOS4,
        borderMode=cv.BORDER_CONSTANT, borderValue=(0, 0, 0, 0),
    )
    wa = np.clip(warped_pm[..., 3:4], 0.0, 255.0)
    wrgb = np.where(wa > 1.0, warped_pm[..., :3] / np.maximum(wa / 255.0, 1e-4), 0.0)
    out = np.concatenate([np.clip(wrgb, 0, 255), wa], axis=-1).astype(np.uint8)
    out[out[..., 3] <= 2] = 0
    return out


def sift_register_rgba(
    src_rgba: np.ndarray,
    ref_rgba: np.ndarray,
    src_mask: np.ndarray = None,
    ref_mask: np.ndarray = None,
    label: str = '',
    match_tone: bool = True,
):
    """Register a Canvas-Locked native RGBA part (e.g. 1024x1024 NB3 output) onto full-res ref_rgba.
    Uses SIFT similarity RANSAC + premultiplied RGBA warp + optional translation-only ECC + mild tone match.
    """
    import cv2 as cv
    H, W = ref_rgba.shape[:2]
    src_up = cv.resize(src_rgba, (W, H), interpolation=cv.INTER_LANCZOS4)
    g_src = _to_gray_u8(src_up)
    g_ref = _to_gray_u8(ref_rgba)

    m_src = (src_up[..., 3] > 30).astype(np.uint8) * 255
    if src_mask is not None:
        m_src &= src_mask
    m_ref = (ref_rgba[..., 3] > 30).astype(np.uint8) * 255
    if ref_mask is not None:
        m_ref &= ref_mask

    sift = cv.SIFT_create(nfeatures=6000)
    kp1, des1 = sift.detectAndCompute(g_src, m_src)
    kp2, des2 = sift.detectAndCompute(g_ref, m_ref)

    M = np.array([[1.0, 0.0, 0.0], [0.0, 1.0, 0.0]], dtype=np.float64)
    inliers_cnt = 0
    scale = 1.0
    if des1 is not None and des2 is not None and len(kp1) >= 8 and len(kp2) >= 8:
        bf = cv.BFMatcher(cv.NORM_L2)
        raw = bf.knnMatch(des1, des2, k=2)
        good = [m for m, n in raw if m.distance < 0.75 * n.distance]
        if len(good) >= 6:
            pts1 = np.float32([kp1[m.queryIdx].pt for m in good]).reshape(-1, 1, 2)
            pts2 = np.float32([kp2[m.trainIdx].pt for m in good]).reshape(-1, 1, 2)
            M_est, inl = cv.estimateAffinePartial2D(
                pts1, pts2, method=cv.RANSAC, ransacReprojThreshold=4.0, maxIters=5000
            )
            if M_est is not None and inl is not None:
                inliers_cnt = int(inl.sum())
                sc = float(np.hypot(M_est[0, 0], M_est[0, 1]))
                if inliers_cnt >= 6 and 0.65 <= sc <= 1.55:
                    M = M_est
                    scale = sc

    warped = _warp_premultiplied(src_up, M, (W, H))

    # Fine translation-only ECC refinement on opaque overlap
    ov = (warped[..., 3] > 180) & (ref_rgba[..., 3] > 180)
    if ref_mask is not None:
        ov &= (ref_mask > 0)
    tx, ty = 0.0, 0.0
    if ov.sum() > 2000:
        ys, xs = np.where(ov)
        x0, y0 = max(0, int(xs.min()) - 20), max(0, int(ys.min()) - 20)
        x1, y1 = min(W, int(xs.max()) + 20), min(H, int(ys.max()) + 20)
        gw = _to_gray_u8(warped[y0:y1, x0:x1]).astype(np.float32) / 255.0
        gr = _to_gray_u8(ref_rgba[y0:y1, x0:x1]).astype(np.float32) / 255.0
        om = (ov[y0:y1, x0:x1]).astype(np.uint8) * 255
        w_ecc = np.eye(2, 3, dtype=np.float32)
        try:
            _, w_ecc = cv.findTransformECC(
                gr, gw, w_ecc, cv.MOTION_TRANSLATION,
                (cv.TERM_CRITERIA_EPS | cv.TERM_CRITERIA_COUNT, 80, 1e-5),
                inputMask=om, gaussFiltSize=5,
            )
            if abs(w_ecc[0, 2]) < 15.0 and abs(w_ecc[1, 2]) < 15.0:
                tx, ty = float(-w_ecc[0, 2]), float(-w_ecc[1, 2])
                M_fine = np.array([[1.0, 0.0, tx], [0.0, 1.0, ty]], dtype=np.float64)
                warped = _warp_premultiplied(warped, M_fine, (W, H))
        except cv.error:
            pass

    if match_tone:
        ov2 = (warped[..., 3] > 220) & (ref_rgba[..., 3] > 220)
        if ref_mask is not None:
            ov2 &= (ref_mask > 0)
        if ov2.sum() > 800:
            wf = warped.astype(np.float32)
            rf = ref_rgba.astype(np.float32)
            for c in range(3):
                x = wf[..., c][ov2]
                y = rf[..., c][ov2]
                good = np.abs(x - y) < 28.0
                if good.sum() > 400:
                    xm, ym = x[good].mean(), y[good].mean()
                    xs_std, ys_std = x[good].std() + 1e-5, y[good].std() + 1e-5
                    gain = float(np.clip(ys_std / xs_std, 0.94, 1.06))
                    bias = ym - gain * xm
                    wf[..., c] = np.clip(wf[..., c] * gain + bias, 0, 255)
            warped[..., :3] = wf[..., :3].astype(np.uint8)

    info = dict(
        label=label, inliers=inliers_cnt, scale=round(scale, 5),
        shift=[round(float(M[0, 2] + tx), 2), round(float(M[1, 2] + ty), 2)],
    )
    return warped, M, info


def reproject_visible(
    part_rgba: np.ndarray,
    ref_rgba: np.ndarray,
    protect_mask: np.ndarray = None,
    protect_boxes=None,
    diff_thresh: float = 26.0,
):
    """Preserve NB3's crisp closed-contour native RGBA alpha while re-projecting high-resolution
    original artwork RGB onto matching visible interior pixels (never touching edges or protected caps).
    """
    import cv2 as cv
    out = part_rgba.copy()
    H, W = out.shape[:2]
    diff = np.abs(part_rgba[..., :3].astype(np.float32) - ref_rgba[..., :3].astype(np.float32)).max(axis=-1)
    core = cv.erode(
        (part_rgba[..., 3] > 235).astype(np.uint8) * 255,
        cv.getStructuringElement(cv.MORPH_ELLIPSE, (5, 5)),
    ) > 0
    agree = core & (ref_rgba[..., 3] > 235) & (diff < diff_thresh)
    if protect_mask is not None:
        agree &= (~protect_mask)
    if protect_boxes:
        for x0, y0, x1, y1 in protect_boxes:
            agree[max(0, int(y0)):min(H, int(y1)), max(0, int(x0)):min(W, int(x1))] = False
    w = cv.GaussianBlur(agree.astype(np.float32), (5, 5), 1.1)[..., None]
    out_rgb = part_rgba[..., :3].astype(np.float32) * (1.0 - w) + ref_rgba[..., :3].astype(np.float32) * w
    out[..., :3] = np.clip(out_rgb, 0, 255).astype(np.uint8)
    return out


def underpaint_body(
    ref_rgba: np.ndarray,
    body_reg: np.ndarray,
    occluder_alpha: np.ndarray,
    dilate_px: int = 8,
):
    """Keep bit-exact original artwork outside the occluder silhouette and substitute registered
    100% opaque body underpainting behind the occluder. Zero mid-sleeve cutoffs or alpha bands.
    """
    import cv2 as cv
    arm_bin = (occluder_alpha > 20).astype(np.uint8) * 255
    k_d = cv.getStructuringElement(cv.MORPH_ELLIPSE, (2 * dilate_px + 1, 2 * dilate_px + 1))
    repl = cv.dilate(arm_bin, k_d)
    rf = cv.GaussianBlur(repl.astype(np.float32) / 255.0, (9, 9), 2.0)
    core = cv.dilate(arm_bin, cv.getStructuringElement(cv.MORPH_ELLIPSE, (7, 7))) > 0
    rf[core] = 1.0

    c_f = ref_rgba.astype(np.float32)
    b_f = body_reg.astype(np.float32)
    ca = c_f[..., 3:4] / 255.0
    ba = b_f[..., 3:4] / 255.0
    w = rf[..., None]
    oa = ca * (1.0 - w) + ba * w
    orgb_pm = c_f[..., :3] * ca * (1.0 - w) + b_f[..., :3] * ba * w
    orgb = np.where(oa > 1e-4, orgb_pm / np.maximum(oa, 1e-4), 0.0)
    return np.concatenate([np.clip(orgb, 0, 255), np.clip(oa * 255.0, 0, 255)], axis=-1).astype(np.uint8)


def clean_hover_mask(
    fg_rgba: np.ndarray,
    crop_box=None,
    dilate_px: int = 10,
    edge_fade_px: int = 36,
    feather_sigma: float = 2.5,
):
    """Tighten a hover/highlight RGBA overlay around its character silhouette and smoothly fade
    all inner crop boundaries to alpha=0 over edge_fade_px so zero rectangular hard-cut seams occur.
    """
    import cv2 as cv
    require(fg_rgba.ndim == 3 and fg_rgba.shape[2] == 4, 'expected RGBA image')
    H, W = fg_rgba.shape[:2]
    out = fg_rgba.copy()
    alpha = out[..., 3]

    if crop_box is None:
        ys, xs = np.where(alpha > 5)
        require(len(xs) > 0, 'empty hover overlay')
        x0, y0, x1, y1 = int(xs.min()), int(ys.min()), int(xs.max()) + 1, int(ys.max()) + 1
    else:
        x0, y0, x1, y1 = [int(v) for v in crop_box]

    # Smoothly tighten outer glow if requested
    if dilate_px >= 0:
        core = (alpha > 128).astype(np.uint8) * 255
        if dilate_px > 0:
            k = cv.getStructuringElement(cv.MORPH_ELLIPSE, (2 * dilate_px + 1, 2 * dilate_px + 1))
            grown = cv.dilate(core, k)
        else:
            grown = core
        if feather_sigma > 0:
            ks = max(3, int(round(feather_sigma * 6)) | 1)
            mask_f = cv.GaussianBlur(grown.astype(np.float32) / 255.0, (ks, ks), feather_sigma)
        else:
            mask_f = grown.astype(np.float32) / 255.0
        mask_f[core > 0] = 1.0
    else:
        mask_f = np.ones((H, W), dtype=np.float32)

    # Fade any interior crop edge (edges that do not touch the outer canvas border) to strictly 0
    edge_ramp = np.ones((H, W), dtype=np.float32)
    yy, xx = np.mgrid[0:H, 0:W]
    fade = max(1.0, float(edge_fade_px))
    inner_checks = []
    if x0 > 0:
        t = np.clip((xx - x0) / fade, 0.0, 1.0)
        edge_ramp *= t * t * (3.0 - 2.0 * t)
        edge_ramp[:, :x0 + 1] = 0.0
        inner_checks.append(('L', x0))
    if x1 < W:
        t = np.clip(((x1 - 1) - xx) / fade, 0.0, 1.0)
        edge_ramp *= t * t * (3.0 - 2.0 * t)
        edge_ramp[:, x1 - 1:] = 0.0
        inner_checks.append(('R', x1 - 1))
    if y0 > 0:
        t = np.clip((yy - y0) / fade, 0.0, 1.0)
        edge_ramp *= t * t * (3.0 - 2.0 * t)
        edge_ramp[:y0 + 1, :] = 0.0
        inner_checks.append(('T', y0))
    if y1 < H:
        t = np.clip(((y1 - 1) - yy) / fade, 0.0, 1.0)
        edge_ramp *= t * t * (3.0 - 2.0 * t)
        edge_ramp[y1 - 1:, :] = 0.0
        inner_checks.append(('B', y1 - 1))

    new_a = np.clip(alpha.astype(np.float32) * mask_f * edge_ramp, 0, 255).astype(np.uint8)
    out[..., 3] = new_a
    out[new_a == 0, :3] = 0

    edge_max = {}
    for side, pos in inner_checks:
        if side in ('L', 'R'):
            edge_max[side] = int(new_a[:, pos].max())
        else:
            edge_max[side] = int(new_a[pos, :].max())
    return out, dict(box=[x0, y0, x1, y1], innerEdgeMaxAlpha=edge_max, opaquePx=int((new_a > 5).sum()))


def cyan_qa_sheet(
    ref_rgba: np.ndarray,
    body_rgba: np.ndarray,
    fg_list,
    out_path: Path,
    view_box=None,
    shifts=None,
    front_overlays=None,
    title: str = 'Live2D QA',
):
    """Emit a 5-panel strict Live2D inspection sheet on bright cyan (#00E6E6) to immediately expose
    any translucent bands, joint holes, mid-sleeve cuts, or residual ghost limbs.
    """
    H, W = ref_rgba.shape[:2]
    front_overlays = front_overlays or []
    shifts = shifts or [(12, -8)] * len(fg_list)
    if len(shifts) < len(fg_list):
        shifts = list(shifts) + [(12, -8)] * (len(fg_list) - len(shifts))

    if view_box is None:
        union = np.zeros((H, W), dtype=bool)
        for ly in fg_list:
            union |= (ly[..., 3] > 20)
        ys, xs = np.where(union)
        if len(xs):
            pad = max(80, min(H, W) // 12)
            view_box = (
                max(0, int(xs.min()) - pad),
                max(0, int(ys.min()) - pad),
                min(W, int(xs.max()) + pad),
                min(H, int(ys.max()) + pad),
            )
        else:
            view_box = (0, 0, W, H)

    SLATE = (36, 44, 62, 255)
    CYAN = (0, 230, 230, 255)

    def comp_on(bg_col, layers):
        bg = Image.new('RGBA', (W, H), bg_col)
        for ly in layers:
            bg.alpha_composite(Image.fromarray(ly, 'RGBA'))
        return bg

    orig_im = comp_on(SLATE, [ref_rgba])
    restack_slate = comp_on(SLATE, [body_rgba] + list(fg_list) + list(front_overlays))
    restack_cyan = comp_on(CYAN, [body_rgba] + list(fg_list) + list(front_overlays))
    body_only = comp_on(SLATE, [body_rgba])
    arms_only = comp_on(SLATE, list(fg_list))

    shifted_arms = []
    for ly, (dx, dy) in zip(fg_list, shifts):
        sh = Image.new('RGBA', (W, H), (0, 0, 0, 0))
        sh.paste(Image.fromarray(ly, 'RGBA'), (int(dx), int(dy)))
        shifted_arms.append(np.array(sh))
    shift_cyan = comp_on(CYAN, [body_rgba] + shifted_arms + list(front_overlays))

    vb = tuple(int(v) for v in view_box)
    mae = float(np.abs(
        np.array(orig_im.crop(vb).convert('RGB'), float) -
        np.array(restack_slate.crop(vb).convert('RGB'), float)
    ).mean())
    restack_a = np.array(comp_on((0, 0, 0, 0), [body_rgba] + list(fg_list) + list(front_overlays)))[..., 3]
    shift_a = np.array(comp_on((0, 0, 0, 0), [body_rgba] + shifted_arms + list(front_overlays)))[..., 3]

    orig_op_view = ref_rgba[vb[1]:vb[3], vb[0]:vb[2], 3] > 240
    view_holes = int((orig_op_view & (restack_a[vb[1]:vb[3], vb[0]:vb[2]] < 235)).sum())
    full_op = ref_rgba[..., 3] > 240
    full_holes = int((full_op & (restack_a < 235)).sum())
    shifted_holes = int((orig_op_view & (shift_a[vb[1]:vb[3], vb[0]:vb[2]] < 235)).sum())

    font = load_font(18)
    panels = [
        (f'{title} | Reference', orig_im.crop(vb).convert('RGB')),
        (f'Restack Cyan (holes={view_holes}px)', restack_cyan.crop(vb).convert('RGB')),
        ('Body Underpaint (solo)', body_only.crop(vb).convert('RGB')),
        ('Foreground Closed Contour (solo)', arms_only.crop(vb).convert('RGB')),
        (f'Shifted Cyan (MAE={mae:.1f}, h={shifted_holes})', shift_cyan.crop(vb).convert('RGB')),
    ]
    pw, ph = vb[2] - vb[0], vb[3] - vb[1]
    sc = min(1.0, 480.0 / max(1, pw), 520.0 / max(1, ph))
    dw, dh = max(1, int(pw * sc)), max(1, int(ph * sc))
    sheet = Image.new('RGB', (5 * (dw + 14), dh + 48), (18, 22, 30))
    draw = ImageDraw.Draw(sheet)
    for i_p, (lbl, pim) in enumerate(panels):
        sheet.paste(pim.resize((dw, dh), Image.Resampling.LANCZOS), (i_p * (dw + 14) + 7, 40))
        draw.text((i_p * (dw + 14) + 7, 10), lbl, font=font, fill=(255, 224, 130))
    out_path = Path(out_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(out_path, quality=94, subsampling=0)
    return dict(
        qaPath=str(out_path),
        viewBox=list(vb),
        restackMAE=round(mae, 3),
        viewHoles=view_holes,
        fullCanvasHoles=full_holes,
        shiftedHoles=shifted_holes,
    )


def joint_grid(
    rgba: np.ndarray,
    out_path: Path,
    step: int = 100,
    minor: int = 50,
    markers=None,
    title: str = '',
    crop_to_content: bool = True,
    pad: int = 80,
):
    """Render a pixel-coordinate measurement grid over an RGBA part so anatomical pivots
    (shoulder, elbow, wrist, hinge crease) are read directly from pixels, never guessed.
    """
    H, W = rgba.shape[:2]
    if crop_to_content:
        ys, xs = np.where(rgba[..., 3] > 5)
        if len(xs):
            x0 = max(0, (int(xs.min()) - pad) // minor * minor)
            y0 = max(0, (int(ys.min()) - pad) // minor * minor)
            x1 = min(W, ((int(xs.max()) + pad + minor - 1) // minor) * minor)
            y1 = min(H, ((int(ys.max()) + pad + minor - 1) // minor) * minor)
        else:
            x0, y0, x1, y1 = 0, 0, W, H
    else:
        x0, y0, x1, y1 = 0, 0, W, H

    bg = Image.new('RGBA', (W, H), (30, 36, 52, 255))
    bg.alpha_composite(Image.fromarray(rgba, 'RGBA'))
    crop = bg.crop((x0, y0, x1, y1)).convert('RGB')
    draw = ImageDraw.Draw(crop)
    font = load_font(14)

    for gx in range((x0 // minor) * minor, x1 + 1, minor):
        if gx < x0:
            continue
        is_major = (gx % step == 0)
        col = (255, 220, 90) if is_major else (100, 118, 150)
        draw.line([(gx - x0, 0), (gx - x0, y1 - y0)], fill=col, width=1)
        if is_major:
            draw.text((gx - x0 + 3, 4), str(gx), font=font, fill=(255, 235, 130))
    for gy in range((y0 // minor) * minor, y1 + 1, minor):
        if gy < y0:
            continue
        is_major = (gy % step == 0)
        col = (255, 220, 90) if is_major else (100, 118, 150)
        draw.line([(0, gy - y0), (x1 - x0, gy - y0)], fill=col, width=1)
        if is_major:
            draw.text((4, gy - y0 + 2), str(gy), font=font, fill=(255, 235, 130))

    for name, mx, my in (markers or []):
        rx, ry = mx - x0, my - y0
        draw.ellipse((rx - 6, ry - 6, rx + 6, ry + 6), fill=(0, 255, 220), outline=(10, 20, 30), width=2)
        draw.text((rx + 9, ry - 8), f'{name} ({int(mx)},{int(my)})', font=font, fill=(0, 255, 220))

    if title:
        draw.rectangle((0, y1 - y0 - 26, x1 - x0, y1 - y0), fill=(18, 22, 30))
        draw.text((8, y1 - y0 - 22), title, font=load_font(16), fill=(255, 224, 130))

    out_path = Path(out_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    crop.save(out_path, quality=94, subsampling=0)
    return dict(gridPath=str(out_path), cropBox=[x0, y0, x1, y1], canvasSize=[W, H])
