"""Offline, image-first review. The recipe is data; it never chooses executables."""
import hashlib
import io
import json
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageOps


def require(condition, message):
    if not condition:
        raise ValueError(message)


def save(path, value):
    path.write_text(json.dumps(value, indent=2, ensure_ascii=False, allow_nan=False) + '\n')


def vector(v, size, lo=0, hi=1):
    require(isinstance(v, list) and len(v) == size and
            all(type(x) in (float, int) and lo <= x <= hi for x in v), f'invalid vector {v!r}')
    return v


def rectangle(box, size):
    x, y, X, Y = vector(box, 4)
    w, h = size
    b = round(x * w), round(y * h), round(X * w), round(Y * h)
    require(b[2] > b[0] and b[3] > b[1], 'empty sample or detail region')
    return b


def lab(rgb):
    s = np.asarray(rgb, dtype=float) / 255
    lin = np.where(s <= .04045, s / 12.92, ((s + .055) / 1.055) ** 2.4)
    xyz = np.array([[.4124564, .3575761, .1804375], [.2126729, .7151522, .072175],
                    [.0193339, .119192, .9503041]]) @ lin / [.95047, 1, 1.08883]
    x, y, z = np.where(xyz > (6 / 29) ** 3, np.cbrt(xyz), xyz * 841 / 108 + 4 / 29)
    return np.array([116 * y - 16, 500 * (x - y), 200 * (y - z)])


def median(im, box):
    patch = im.crop(rectangle(box, im.size))
    patch.thumbnail((256, 256))
    a = np.asarray(patch)
    pixels = a[a[:, :, 3] >= 225, :3]
    require(len(pixels) >= 4, 'empty/transparent colour sample')
    return np.rint(np.median(pixels, axis=0)).astype(int).tolist()


def toning(img, shift):
    # A deliberate per-layer correction, not automatic histogram matching.
    shift = vector(shift, 3, -36, 36)
    bands = img.split()
    return Image.merge('RGBA', [b.point(lambda v: round(v + gain * min(v / 64, (255 - v) / 30, 1)))
                                for b, gain in zip(bands, shift)] + [bands[3]])


def split_atlas(source, target, count):
    """Use only transparent gutters. Never infer a contour from the drawing."""
    import cv2
    require(1 <= count <= 64, 'expected 1..64 separated pieces')
    with Image.open(source) as im:
        require(im.mode == 'RGBA' and im.width * im.height <= 16000000, 'expected a transparent RGBA atlas')
        alpha = np.asarray(im.getchannel('A'))
        mask = (alpha > 0).astype('uint8')
        require(not (mask[0].any() or mask[-1].any() or mask[:, 0].any() or mask[:, -1].any()),
                'paint touches atlas edge; regenerate with clear gutters')
        n, ids = cv2.connectedComponents(mask)
        require(n - 1 == count, f'found {n - 1} alpha islands, expected {count}; use separate files for loose details')
        target.mkdir(parents=True, exist_ok=False)
        index = []
        for i in range(1, n):
            a = Image.fromarray(np.where(ids == i, alpha, 0).astype('uint8'))
            box = a.getbbox()
            tile = im.crop(box)
            tile.putalpha(a.crop(box))
            name = f'item-{i:02}.png'
            tile.save(target / name)
            index.append(dict(file=name, box=box))
        save(target / 'index.json', index)
        return index


CHECKLIST = [
    'Compare the original and composite at full size. Match silhouette, face, lighting and palette.',
    'Judge head, jaw, neck, collarbone and nearer shoulder together. Reject a flat jaw seam, missing contact shadow, displaced neck axis or lost shoulder overlap.',
    'Inspect cyan_review.png (or nc.py qa) on bright cyan #00E6E6: reject any translucent mid-sleeve band, joint pinhole, or ghost limb under foreground parts.',
    'Count fingers, check wrist entry and sleeve occlusion. Measure true anatomical shoulder/elbow/wrist pivots with nc.py grid before rigging.',
    'Review each alternate pose in isolation. A numeric pass is not visual approval.',
]


def brief(names):
    return {
        'needed': names,
        'instructions': [
            'Use the user-provided original as the primary reference, never a succession of generated redraws.',
            'Prefer Nano Banana 3 (agy_image) with Canvas Lock (100% locked canvas position, scale, and framing) + native transparent RGBA output (no fake checkerboard).',
            'Generate complete closed-contour independent RGBA parts with 100% opaque rounded joint caps tucked behind parent sockets. NEVER cut mid-sleeve with linear alpha feathering.',
            'Generate a 100% opaque hidden-surface body underpaint with foreground limbs removed and jacket/collar/torso completed behind them; keep body base strictly static (zero flat-mesh polygon warps).',
            'Register each NB3 part with `nc.py register --reproject` (or `--underpaint` for body), then inspect with `nc.py qa` on bright cyan #00E6E6 and measure joint pivots with `nc.py grid`.',
            'No upload without permission. No image generation is performed by this offline command.',
        ],
        'promptTemplates': {
            'foregroundPart': (
                'Canvas Lock: keep exact canvas size, position, scale, line art, and lighting of the reference image. '
                'Isolate ONLY <PART_NAME> on a true transparent alpha background (no fake checkerboard, no shadow halo). '
                'Draw a 100% opaque closed contour with a smoothly rounded joint cap extending slightly past the shoulder/elbow socket. '
                'Remove any hair strands or overlapping objects crossing the hand/fingers. No text, no background.'
            ),
            'bodyUnderpaint': (
                'Canvas Lock: keep exact canvas size, position, scale, face, hair, and outfit hem of the reference image. '
                'Remove ONLY <OCCLUDING_LIMB_OR_PROP> completely, and seamlessly paint the hidden shoulder, collar, torso, and cardigan/outfit '
                '100% opaque behind it so moving the foreground limb reveals zero holes or ghosting. True transparent background.'
            ),
        },
        'review': CHECKLIST,
    }


def read_plan(path):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 1048576, 'invalid manifest')
    p = json.loads(path.read_bytes())
    require(p.get('schema') in (2, 3) and p.get('skillID', 'native-character') == 'native-character',
            'expected native-character schema 2 or 3')
    require(not set(p) - set('schema skillID title reference background fps seconds parts swatches focus links'.split()),
            'unknown manifest fields')
    require(type(p.get('parts')) is list and 1 <= len(p['parts']) <= 64, 'expected 1..64 parts')
    require(type(p.get('seconds')) is int and 2 <= p['seconds'] <= 20 and type(p.get('fps')) is int and p['fps'] in (24, 30, 60),
            'use 2..20 seconds, 24/30/60 fps')
    require(len(p.get('swatches', [])) <= 32 and len(p.get('links', [])) <= 64, 'too many swatches/links')
    return p


def asset_path(root, name):
    require(isinstance(name, str) and name and not Path(name).is_absolute() and '..' not in Path(name).parts,
            'asset path must stay local')
    path = root
    for piece in Path(name).parts:
        path = path / piece
        require(not path.is_symlink(), 'symlinked input')
    return path


def inventory(path):
    plan = read_plan(path)
    names = [plan['background'], plan['reference']] + [p['file'] for p in plan['parts']]
    return list(dict.fromkeys(n for n in names if not asset_path(path.parent.resolve(), n).is_file()))


class Plate:
    def __init__(self, spec, image, size):
        self.spec = spec
        self.name = spec['name']
        x, y = vector(spec['center'], 2)
        orig_cx, orig_cy = x * size[0], y * size[1]
        orig_w, orig_h = image.size

        if spec.get('tightCrop'):
            from live2d import tight_crop_rgba
            arr = np.asarray(image)
            crop_arr, x0, y0, cx_loc, cy_loc = tight_crop_rgba(
                arr, alpha_thresh=int(spec.get('alphaThresh', 3)), pad=int(spec.get('cropPad', 16))
            )
            image = Image.fromarray(crop_arr, 'RGBA')
            # Preserve exact canvas coordinates after tight cropping
            orig_left = orig_cx - orig_w / 2.0
            orig_top = orig_cy - orig_h / 2.0
            orig_cx = orig_left + cx_loc
            orig_cy = orig_top + cy_loc

        self.image = image
        self.center = complex(orig_cx, orig_cy)
        self.wh = complex(*image.size)
        self.xy = (round(self.center.real - image.width / 2), round(self.center.imag - image.height / 2))
        self.depth = spec.get('depth', .58)
        require(type(self.depth) in (float, int) and 0 <= self.depth <= 1, 'invalid depth')
        self.anchor = self.at(spec.get('anchor', [.5, .5]))

    def at(self, uv):
        u, v = vector(uv, 2)
        return self.center + complex((u - .5) * self.image.width, (v - .5) * self.image.height)


def visibility(parts, frames):
    groups = {}
    phases = np.arange(frames) / frames
    for part in parts:
        item = part.spec
        part.show = np.ones(frames, dtype=bool)
        if not {'pose', 'group', 'show'} & item.keys():
            continue
        group, pose, intervals = item['group'], item['pose'], item['show']
        require(all(isinstance(x, str) and 0 < len(x) <= 80 for x in (group, pose)) and 1 <= len(intervals) <= 60,
                'invalid exposure')
        part.show[:] = False
        last = 0
        for interval in intervals:
            a, b = vector(interval, 2)
            on = (phases >= a) & (phases < b)
            require(last <= a < b and on.any(), 'empty or overlapping pose')
            last = b
            part.show |= on
        previous = groups.setdefault(group, {}).setdefault(pose, part.show)
        require(np.array_equal(previous, part.show), 'mismatched pose components')
    for group, states in groups.items():
        require(len(states) >= 2 and np.all(np.sum(list(states.values()), axis=0) == 1),
                f'pose gap/overlap in {group}')


class Artwork:
    def __init__(self, path):
        self.plan = p = read_plan(path)
        self.frames = p['seconds'] * p['fps']
        self.digest = hashlib.sha256(json.dumps(p, sort_keys=True, allow_nan=False).encode())
        self.root = path.parent.resolve()
        self.budget = 48000000
        self.bytes = 256 << 20
        self.bg = self.picture(p['background'])
        self.ref = self.picture(p['reference'])
        self.size = w, h = self.bg.size
        require(min(w, h) >= 64 and self.ref.size == self.size, 'match reference and clean plate canvas (min 64 px)')
        self.parts = []
        self.by_name = {}
        allowed = set('name file center role motion keys anchor parent depth grade blend group pose show'.split())
        if p.get('schema') == 3:
            allowed |= {'rig', 'tightCrop', 'alphaThresh', 'cropPad'}
        for s in p['parts']:
            require(not set(s) - allowed, 'unexpected part fields; no outline or scripts')
            name = s['name']
            require(isinstance(name, str) and 1 <= len(name.encode()) <= 80 and name.strip() and name not in self.by_name,
                    'invalid or duplicate name')
            image = self.picture(s['file'], True)
            if 'grade' in s:
                image = toning(image, s['grade'])
            part = Plate(s, image, self.size)
            self.parts.append(part)
            self.by_name[name] = part
        visibility(self.parts, self.frames)

    def picture(self, name, transparent=False):
        path = asset_path(self.root, name)
        if not path.is_file():
            raise FileNotFoundError(name)
        size = path.stat().st_size
        require(0 < size <= min(self.bytes, 64 << 20), 'asset byte limit')
        self.bytes -= size
        data = path.read_bytes()
        self.digest.update(hashlib.sha256(data).digest())
        with Image.open(io.BytesIO(data), formats=['PNG', 'JPEG', 'WEBP']) as img:
            area = img.width * img.height
            require(max(img.size) <= 8192 and area <= min(16000000, self.budget) and not getattr(img, 'is_animated', False),
                    'asset pixel limit')
            self.budget -= area
            result = ImageOps.exif_transpose(img).convert('RGBA')
        if transparent:
            low, high = result.getchannel('A').getextrema()
            require(low == 0 and high > 64, f'{name}: need a genuine transparent layer with visible pixels')
        return result

    def composite(self, frame=0, bg_override=None):
        im = bg_override.copy() if bg_override is not None else self.bg.copy()
        for part in self.parts:
            if part.show[frame]:
                im.alpha_composite(part.image, part.xy)
        return im

    def review(self, folder):
        im = self.composite()
        im.save(folder / 'assembled.png')
        # Also save bright-cyan (#00E6E6) parts-only composite to expose hidden translucent bands/holes
        cyan_bg = Image.new('RGBA', self.size, (0, 230, 230, 255))
        cyan_comp = self.composite(0, bg_override=cyan_bg)
        cyan_comp.save(folder / 'cyan_review.png')

        swatches = []
        for sample in self.plan.get('swatches', []):
            a = median(self.ref, sample['reference'])
            b = median(im, sample.get('sample', sample['reference']))
            swatches.append(dict(
                name=sample['name'], reference=a, sample=b,
                deltaE76=round(float(np.linalg.norm(lab(a) - lab(b))), 3),
                suggestedShift=np.clip(np.subtract(a, b), -36, 36).tolist(),
            ))
        focus = rectangle(self.plan.get('focus', [0, 0, 1, 1]), self.size)
        sheet = Image.new('RGB', (1600, 1320), '#202332')
        draw = ImageDraw.Draw(sheet)
        for j, (src, title) in enumerate([(self.ref, 'REFERENCE'), (im, 'ASSEMBLED / REST')]):
            draw.text((24 + 800 * j, 15), title, fill='#f0f5ff')
            for top, view in [(42, src), (694, src.crop(focus))]:
                tile = ImageOps.contain(view, (788, 610), Image.Resampling.LANCZOS)
                sheet.paste(tile, (800 * j + (800 - tile.width) // 2, top + (610 - tile.height) // 2), tile)
        draw.text((24, 667), 'FOCUS  /  jaw   neck   shoulder   occlusion', fill='#b4e8f5')
        sheet.save(folder / 'review.png')
        seen = set()
        for i in range(self.frames):
            key = tuple(p.show[i] for p in self.parts)
            if key in seen:
                continue
            require(len(seen) < 64, 'too many combined poses')
            seen.add(key)
            if i:
                self.composite(i).save(folder / f'pose-{i}.png')
        warnings = []
        if not swatches:
            warnings.append('No numeric palette check: add matching swatches before production.')
        if not self.plan.get('links'):
            warnings.append('No contact constraints: hand/prop and joint positions not verified.')
        if not self.plan.get('focus'):
            warnings.append('No detail region: set focus around the head, neck and shoulders.')
        report = dict(
            checklist=CHECKLIST, swatches=swatches, poses=len(seen), warnings=warnings,
            sampled=bool(swatches), outliers=[s['name'] for s in swatches if s['deltaE76'] > 3],
            cyanReviewPath=str(folder / 'cyan_review.png'),
        )
        save(folder / 'static.json', report)
        return report
