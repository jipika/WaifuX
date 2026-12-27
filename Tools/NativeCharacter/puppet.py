"""Native 2-D skeletal animation. Author in top-left canvas pixels; encode Y-up.
Supports V2 single-joint/flex parts and V3 hierarchical multi-bone pure-rotation rigs.
"""
from io import BytesIO
import math
import struct

import numpy as np
from PIL import Image

from art import require, save, vector

FLEX = {'hair', 'cloth', 'sleeve', 'neck'}
ROLES = FLEX | {'body', 'torso', 'arm', 'head', 'face', 'hand', 'grip', 'prop', 'other'}
VERTEX = np.dtype([('xyz', '<f4', 3), ('indices', '<u4', 4), ('weights', '<f4', 4), ('uv', '<f4', 2)])
PARALLAX = .115


def smooth(t):
    t = np.clip(t, 0, 1)
    return t * t * (3 - 2 * t)


def _rig_has_motion(spec):
    rig = spec.get('rig')
    if not rig:
        return False
    rtype = rig.get('type')
    if rtype == 'static':
        return False
    if rtype == 'hinge':
        return abs(float(rig.get('deg', 0))) > 1e-6 or bool(rig.get('keys'))
    if rtype == 'chain':
        return any(abs(float(j.get('deg', 0))) > 1e-6 or bool(j.get('keys')) for j in rig.get('joints', []))
    return False


def tracks(art):
    n = art.frames
    t = np.arange(n) / n
    wave = np.sin(t * 2 * np.pi)
    root = (np.zeros(n, dtype=complex), np.zeros(n))
    done = {}

    def solve(part, path):
        s = part.spec
        name = part.name
        if name in done:
            return done[name]
        require(name not in path, 'cyclic joint graph')
        base = root
        if 'parent' in s:
            parent = art.by_name[s['parent']]
            require(part.depth == parent.depth and np.all(~part.show | parent.show), 'joint depth or exposure mismatch')
            base = solve(parent, path | {name})[0]
        role = s.get('role', 'other')
        require(role in ROLES, 'unknown anatomical role')
        if 'blend' in s:
            require(role in FLEX and len(s['blend']) == 2, 'rigid role cannot have flexible weights')
        if 'rig' in s:
            require('parent' not in s and 'blend' not in s and s.get('motion', 'still') == 'still',
                    'schema 3 multi-bone rig handles its own internal joint hierarchy')
            done[name] = (root, root)
            return done[name]
        angle, shift = np.zeros(n), np.zeros(n, dtype=complex)
        motion = s.get('motion', 'still')
        require(('keys' in s) == (motion == 'custom'), 'custom motion requires keys')
        if motion == 'custom':
            keys = s['keys']
            require(2 <= len(keys) <= 120, 'invalid key count')
            a = np.asarray([vector(key, 6, -360, 360) for key in keys], dtype=float)
            require(a[0, 0] == 0 and a[-1, 0] == 1 and np.all(np.diff(a[:, 0]) > 0) and np.array_equal(a[0, 1:], a[-1, 1:]),
                    'keys must close a cycle')
            require(np.all(a[:, 4:] == 1) and np.max(np.abs(a[:, 1:3])) <= 4,
                    'no scale/stretch: use a replacement pose')
            i = np.searchsorted(a[:, 0], t, side='right') - 1
            mix = smooth((t - a[i, 0]) / (a[i + 1, 0] - a[i, 0]))
            dx, dy, angle = (a[i, 1:4] + (a[i + 1, 1:4] - a[i, 1:4]) * mix[:, None]).T
            shift = dx * part.image.width + 1j * dy * part.image.height
        elif motion in ('breathe', 'float'):
            shift = -1j * wave * part.image.height * (.012 if motion == 'breathe' else .037)
        elif motion in ('hair', 'arm'):
            angle = wave * (4 if motion == 'hair' else 7)
        else:
            require(motion == 'still', 'use actual alternate artwork for expression changes')
        offset, theta = base
        theta2 = theta + np.radians(angle)
        target = offset + np.exp(1j * theta) * (part.anchor + shift)
        current = target - np.exp(1j * theta2) * part.anchor, theta2
        done[name] = (current, base)
        return done[name]

    for part in art.parts:
        solve(part, set())
    has_motion = (
        any(np.ptp(d.real) + np.ptp(d.imag) + np.ptp(r) > 1e-6 for (d, r), _ in done.values())
        or any(_rig_has_motion(p.spec) for p in art.parts)
        or any(not p.show.all() for p in art.parts)
    )
    require(has_motion, 'no motion or pose change')
    return done


def pack(fmt, *items):
    return struct.pack('<' + fmt, *items)


def _eval_angle_track(spec, n_frames):
    """Evaluate a pure-rotation angle track (CW deg in top-down canvas) from either harmonic or closed keys."""
    t = np.arange(n_frames, dtype=float) / float(n_frames)
    if 'keys' in spec:
        keys = spec['keys']
        require(2 <= len(keys) <= 120, 'invalid joint key count')
        arr = np.asarray([vector(k, 2, -180, 180) for k in keys], dtype=float)
        require(arr[0, 0] == 0 and arr[-1, 0] == 1 and np.all(np.diff(arr[:, 0]) > 0) and abs(arr[0, 1] - arr[-1, 1]) < 1e-6,
                'joint rotation keys must close a cycle')
        i = np.searchsorted(arr[:, 0], t, side='right') - 1
        mix = smooth((t - arr[i, 0]) / (arr[i + 1, 0] - arr[i, 0]))
        return arr[i, 1] + (arr[i + 1, 1] - arr[i, 1]) * mix
    deg = float(spec.get('deg', 0.0))
    cycles = int(spec.get('cycles', 1))
    phase = float(spec.get('phase', 0.0))
    require(-90 <= deg <= 90 and 1 <= cycles <= 12, 'joint angle or cycle out of range')
    return deg * np.sin(t * 2.0 * np.pi * cycles + phase)


def _to_canvas_px(pt, part, art_size, coord_mode):
    u, v = vector(pt, 2)
    if coord_mode == 'uv':
        return (part.xy[0] + u * part.image.width, part.xy[1] + v * part.image.height)
    return (u * art_size[0], v * art_size[1])


def skin_multibone(part, art, fps, frames, material):
    """Build and audit a Schema 3 hierarchical multi-bone pure-rotation or crease-hinge MDL."""
    import rig as mb

    spec = part.spec['rig']
    rtype = spec.get('type')
    require(rtype in ('static', 'chain', 'hinge'), f'{part.name}: rig.type must be static, chain, or hinge')
    coord = spec.get('coord', 'canvas')
    require(coord in ('canvas', 'uv'), f'{part.name}: rig.coord must be canvas or uv')
    grid_px = float(spec.get('gridPx', 12.0))
    rgba = np.asarray(part.image)
    w, h = part.image.size
    cx_full, cy_full = part.center.real, part.center.imag
    x0_full, y0_full = cx_full - w / 2.0, cy_full - h / 2.0

    def c2m(pt_canvas):
        return (float(pt_canvas[0] - cx_full), float(cy_full - pt_canvas[1]))

    if rtype == 'static':
        bones = [
            dict(name='root', parent=-1, pos=(0.0, 0.0)),
            dict(name='body', parent=0, pos=(0.0, 0.0)),
        ]
        def wfn(lx, ly, _im):
            n = len(lx)
            idx = np.zeros((n, 4), dtype=np.uint32)
            wt = np.zeros((n, 4), dtype=np.float32)
            wt[:, 0] = 1.0
            return idx, wt
        def lfn(i, f):
            return (0.0, 0.0, 0.0)
        rigid_ids = [0]
        blob = mb.write_multibone_mdl(rgba, bones, lfn, frames, fps, material, grid_px=max(16.0, grid_px), weights_fn=wfn)
    elif rtype == 'chain':
        jlist = spec.get('joints', [])
        require(1 <= len(jlist) <= 3, f'{part.name}: chain requires 1..3 joints')
        j_canvas = [_to_canvas_px(j['pos'], part, art.size, coord) for j in jlist]
        pin_axis = None
        if 'pinAxis' in spec:
            require(len(spec['pinAxis']) == 2, f'{part.name}: pinAxis needs 2 points')
            pin_axis = [_to_canvas_px(p, part, art.size, coord) for p in spec['pinAxis']]
        root_pos = _to_canvas_px(spec['rootPos'], part, art.size, coord) if 'rootPos' in spec else j_canvas[0]
        bones = [dict(name='root', parent=-1, pos=c2m(root_pos))]
        tracks_deg = [np.zeros(frames, dtype=float)]
        for k, j in enumerate(jlist):
            bones.append(dict(name=str(j.get('name', f'joint_{k + 1}')), parent=k, pos=c2m(j_canvas[k])))
            tracks_deg.append(_eval_angle_track(j, frames))

        transition = float(spec.get('transition', 0.22))
        rigid_tip = bool(spec.get('rigidTip', True))

        def wfn(lx, ly, _im):
            px = x0_full + (lx + w / 2.0)
            py = y0_full + (h / 2.0 - ly)
            return mb.build_chain_weights(px, py, j_canvas, pin_axis=pin_axis, transition=transition, rigid_tip=rigid_tip)

        def lfn(i, f):
            return (0.0, 0.0, -math.radians(float(tracks_deg[i][f])))

        rigid_ids = [len(bones) - 1] if rigid_tip else []
        blob = mb.write_multibone_mdl(rgba, bones, lfn, frames, fps, material, grid_px=grid_px, weights_fn=wfn)
    else:  # hinge
        crease = spec.get('crease')
        require(isinstance(crease, list) and len(crease) == 2, f'{part.name}: hinge requires crease [[x0,y0],[x1,y1]]')
        la = _to_canvas_px(crease[0], part, art.size, coord)
        lb = _to_canvas_px(crease[1], part, art.size, coord)
        pivot = _to_canvas_px(spec['pivot'], part, art.size, coord)
        blend_px = float(spec.get('blendPx', 24.0))
        side = int(spec.get('side', 1))
        require(side in (-1, 1), f'{part.name}: hinge side must be -1 or 1')
        ang_deg = _eval_angle_track(spec, frames)
        bones = [
            dict(name='root', parent=-1, pos=(0.0, 0.0)),
            dict(name=str(spec.get('name', 'hinge')), parent=0, pos=c2m(pivot)),
        ]
        def wfn(lx, ly, _im):
            px = x0_full + (lx + w / 2.0)
            py = y0_full + (h / 2.0 - ly)
            return mb.build_hinge_weights(px, py, la, lb, blend_px=blend_px, side=side)

        def lfn(i, f):
            if i == 1:
                return (0.0, 0.0, -math.radians(float(ang_deg[f])))
            return (0.0, 0.0, 0.0)

        rigid_ids = [1]
        blob = mb.write_multibone_mdl(rgba, bones, lfn, frames, fps, material, grid_px=grid_px, weights_fn=wfn)

    pt_fn, stats = mb.audit_multibone_mdl(
        blob, rgba, frames, fps, canvas_max_dim=max(art.size), rigid_bone_indices=rigid_ids, name=part.name
    )
    return blob, (lambda uv: pt_fn(uv) + part.center), stats


def skin(part, transforms, fps, frames, material):
    w, h = part.image.size
    blend = part.spec.get('blend')
    nx, ny = (min(112, math.ceil(w / 10)), min(112, math.ceil(h / 10))) if blend else (1, 1)
    y, x = np.mgrid[0:ny + 1, 0:nx + 1]
    uv = np.column_stack((x.ravel() / nx, y.ravel() / ny))
    vertices = np.zeros(len(uv), dtype=VERTEX)
    vertices['uv'] = uv
    vertices['xyz'][:, :2] = (uv - .5) * [w, -h]
    vertices['indices'][:, 0] = 1
    vertices['weights'][:, 0] = 1
    if blend:
        a, b = [np.array(vector(p, 2)) * [w, h] for p in blend]
        axis = b - a
        require(axis @ axis >= 4, 'weight transition too narrow')
        mix = smooth((uv * [w, h] - a) @ axis / (axis @ axis))
        vertices['indices'][:, 1] = 2
        vertices['weights'][:, 0] = mix
        vertices['weights'][:, 1] = 1 - mix
    start = (y[:-1, :-1] * (nx + 1) + x[:-1, :-1]).reshape(-1, 1)
    indices = (start + [0, 1, nx + 1, 1, nx + 2, nx + 1]).astype('<u2')
    fmt = 0x01800009
    data = (b'MDLV0019\0' + pack('3I', fmt, 1, 1) + material.encode() + b'\0' + pack('2I', fmt, vertices.nbytes) +
            vertices.tobytes() + pack('I', indices.nbytes) + indices.tobytes())
    names = ['root', 'joint'] + (['parent'] if blend else [])
    bones = bytearray()
    anim = bytearray(pack('3I', 1, 100, 0) + b'pose\0loop\0' + pack('f3I', fps, frames, 0, len(names)))
    for i, name in enumerate(names):
        bones += name.encode() + b'\0' + pack('3i', 0, 0 if i else -1, 64) + np.eye(4, dtype='<f4').tobytes() + b'{}\0'
        line = np.zeros((frames, 9), dtype='<f4')
        line[:, 6:] = 1
        if i:
            delta, angle = transforms[i - 1]
            d = delta + (np.exp(1j * angle) - 1) * part.center
            line[:, 0], line[:, 1], line[:, 5] = d.real, -d.imag, -angle
        anim += pack('2I', i, line.nbytes) + line.tobytes()
    end = len(data) + 17 + len(bones)
    return data + b'MDLS0001\0' + pack('2I', end, len(names)) + bones + b'MDLA0002\0' + pack('I', end + 17 + len(anim)) + anim + pack('I', 0)


def audit(path, part, art):
    """Reconstruct triangles and transforms from the actual emitted file, in bounded batches."""
    blob = path.read_bytes()
    require(blob[:9] == b'MDLV0019\0', 'invalid model')
    pos = blob.index(b'\0', 21) + 9
    size, = struct.unpack_from('<I', blob, pos - 4)
    v = np.frombuffer(blob, VERTEX, size // 52, pos)
    pos += size
    size, = struct.unpack_from('<I', blob, pos)
    tri = np.frombuffer(blob, '<u2', size // 2, pos + 4).reshape(-1, 3)
    require(tri.max() < len(v) and np.allclose(v['weights'].sum(1), 1), 'corrupt indices/weights')
    at = blob.index(b'pose\0loop\0', pos + 4 + size) + 10
    fps, n, _, count = struct.unpack_from('<f3I', blob, at)
    require(n == art.frames and fps == art.plan['fps'] and count in (2, 3), 'animation header')
    at += 16
    lines = []
    for i in range(count):
        k, length = struct.unpack_from('<II', blob, at)
        at += 8
        require(k == i and length == n * 36, 'animation channel size')
        lines.append(np.frombuffer(blob, '<f4', n * 9, at).reshape(n, 9))
        at += length
    m = np.asarray(lines, dtype=float)
    require(np.isfinite(m).all() and np.all(m[:, :, 6:] == 1) and at + 4 == len(blob), 'invalid scale or stream')
    z = v['xyz'][:, 0].astype(float) - 1j * v['xyz'][:, 1]
    rot = np.exp(-1j * m[:, :, 5])
    delta = m[:, :, 0] - 1j * m[:, :, 1]
    nx = int(np.count_nonzero(v['uv'][:, 1] == 0)) - 1
    ny = len(v) // (nx + 1) - 1

    def move(vid, start, end):
        idx = v['indices'][vid]
        return (v['weights'][vid, :, None] * (rot[idx, start:end] * z[vid, None, None] + delta[idx, start:end])).sum(axis=1)

    all_triangles = tri
    def point(uv):
        x, y = vector(uv, 2)
        px, py = x * nx, y * ny
        i, j = min(int(px), nx - 1), min(int(py), ny - 1)
        a, b = px - i, py - j
        second = a + b > 1
        ids = all_triangles[2 * (i + j * nx) + int(second)]
        weights = [1 - b, a + b - 1, 1 - a] if second else [1 - a - b, a, b]
        return np.array(weights) @ move(ids, 0, n) + part.center

    def area(q):
        a, b, c = q[tri.T]
        return ((b - a).conj() * (c - a)).imag

    alpha = np.asarray(part.image.getchannel('A'))
    w, h = part.image.size
    xs = [(i * w // nx, math.ceil((i + 1) * w / nx)) for i in range(nx)]
    ys = [(j * h // ny, math.ceil((j + 1) * h / ny)) for j in range(ny)]
    visible = np.repeat([alpha[t:b, l:r].any() for t, b in ys for l, r in xs], 2)
    tri = tri[visible]
    require(len(tri) > 0, 'no visible mesh')
    rest = area(z[:, None])
    lo, hi, drift, travel = 1., 1., 0., 0.
    ids = np.arange(len(z))
    first = move(ids, 0, 1)
    last = move(ids, n - 1, n)
    for i in range(0, n, 8):
        chunk = move(ids, i, min(i + 8, n))
        ratio = area(chunk) / rest
        lo, hi = min(lo, float(ratio.min())), max(hi, float(ratio.max()))
        if not lo > .03 or hi > 3:
            raise ValueError(f'{part.name}: folded or overstretched mesh at frames {i}..{i + chunk.shape[1] - 1} (area {lo:.3f}..{hi:.3f})')
        if part.spec.get('role') not in FLEX:
            drift = max(drift, float(np.max(abs(abs(chunk - chunk[0]) - abs(z - z[0])[:, None]))))
        travel = max(travel, float(abs(np.diff(np.column_stack([last, chunk]), axis=1)).max()))
        last = chunk[:, -1:]
    require(drift < .002, f'{part.name}: rigid distance drift {drift}')
    seam = float(abs(last - first).max())
    require(travel < .15 * max(art.size), f'{part.name}: large single-frame displacement including seam')
    return point, dict(minArea=lo, maxArea=hi, maxRigidDrift=drift if part.spec.get('role') not in FLEX else None,
                       maxStep=travel, seam=seam, triangles=len(tri))


def links(art, points):
    out = []
    phase = np.arange(art.frames) / art.frames
    for item in art.plan.get('links', []):
        a, b = (art.by_name[item[k]] for k in ['a', 'b'])
        require(a != b and a.depth == b.depth, 'invalid contact or parallax mismatch')
        start, end = vector(item.get('hold', [0, 1]), 2)
        hold = (phase >= start) & (phase < end)
        require(hold.any() and np.all((a.show & b.show)[hold]), 'invisible or empty contact')
        for p, key in [(a, 'uv'), (b, 'target')]:
            x, y = vector(item[key], 2)
            require(p.image.getpixel((round(x * (p.image.width - 1)), round(y * (p.image.height - 1))))[3] > 32,
                    'contact point in transparent space')
        gap = abs(points[a.name](item['uv']) - points[b.name](item['target']))
        error = float(gap[hold].max())
        tol = item.get('tolerance', 1.)
        require(0 <= tol <= 8 and error <= tol, f'{a.name}/{b.name}: contact drift {error:.3f}px')
        release = float(gap[~hold & a.show & b.show].max(initial=0))
        require(release >= item.get('minRelease', 0), 'prop did not separate')
        out.append(dict(a=a.name, b=b.name, maxError=error, release=release))
    return out


def exposure(on, fps):
    if on.all():
        return 1.
    def key(f, x):
        return dict(frame=float(f), value=int(x), front=dict(enabled=False, x=1, y=0), back=dict(enabled=False, x=-1, y=0))
    keys = [key(0, on[0])]
    for i in range(1, len(on) + 1):
        nxt = on[i % len(on)]
        if nxt != on[i - 1]:
            edge = np.float32(i - .5)
            keys.extend([key(np.nextafter(edge, np.float32(0)), on[i - 1]), key(edge, nxt)])
    keys.append(key(len(on), on[0]))
    return dict(value=int(on[0]), animation=dict(c0=keys, options=dict(fps=fps, length=len(on), mode='loop', wraploop=True)))


def texture(image):
    w, h = image.size
    buf = BytesIO()
    image.save(buf, 'PNG', compress_level=3)
    payload = buf.getvalue()
    return (b'TEXV0005\0TEXI0001\0' + pack('7I', 0, 0, w, h, w, h, 0) + b'TEXB0003\0' + pack('8I', 1, 13, 1, w, h, 0, 0, len(payload)) + payload)


def export(art, folder):
    dest = folder / 'Character'
    (dest / 'models').mkdir(parents=True)
    (dest / 'materials').mkdir()
    w, h = art.size
    fps = art.plan['fps']
    center = complex(w / 2, h / 2)
    objects, points, stats = [], {}, {}
    motion = tracks(art)
    for i, p in enumerate([None] + art.parts):
        name = f'layer_{i}'
        image = p.image if p else art.bg
        mat = f'materials/{name}.json'
        model = f'models/{name}.json'
        (dest / f'materials/{name}.tex').write_bytes(texture(image))
        save(dest / mat, dict(passes=[dict(
            alphawriting='default', blending='translucent', cullmode='nocull',
            depthtest='disabled', depthwrite='disabled', shader='genericimage4', combos={}, textures=[name],
        )]))
        desc = dict(autosize=True, width=image.width, height=image.height, material=mat)
        depth = p.depth if p else -.19
        pos = center + ((p.center - center).conjugate() / (1 + PARALLAX * depth) if p else 0)
        scale = 1 if p else 1.026
        obj = dict(
            id=10 + i, image=model, name=p.name if p else 'background', visible=True, alignment='center',
            angles='0 0 0', color='1 1 1', origin=f'{pos.real} {pos.imag} 0', size='%d %d' % image.size,
            scale=f'{scale} {scale} 1', parallaxDepth=f'{depth} {depth}', alpha=1.,
        )
        if p:
            desc['puppet'] = f'models/{name}.mdl'
            binary = dest / desc['puppet']
            if 'rig' in p.spec:
                blob, points[p.name], stats[p.name] = skin_multibone(p, art, fps, art.frames, mat)
                binary.write_bytes(blob)
            else:
                binary.write_bytes(skin(p, motion[p.name], fps, art.frames, mat))
                points[p.name], stats[p.name] = audit(binary, p, art)
            obj['alpha'] = exposure(p.show, fps)
            obj['animationlayers'] = [dict(
                id=1010 + i, name='pose', animation=100, visible=True, rate=1., blend=1.,
                blendtime=.5, additive=False, blendin=False, blendout=False,
            )]
        objects.append(obj)
        save(dest / model, desc)
    save(folder / 'mesh.json', dict(frames=art.frames, parts=stats, links=links(art, points)))
    general = dict(
        orthogonalprojection=dict(width=w, height=h), cameraparallax=True, cameraparallaxamount=PARALLAX,
        cameraparallaxdelay=.18, cameraparallaxmouseinfluence=.42, ambientcolor='0.3 0.3 0.3',
        skylightcolor='0.3 0.3 0.3', clearenabled=True, clearcolor='0 0 0', camerashake=False, camerafade=False,
        bloom=False, hdr=False, zoom=1., farz=10000., nearz=.01, fov=50.,
    )
    save(dest / 'scene.json', dict(general=general, camera=dict(center='0 0 0', eye='0 0 1', up='0 1 0'), objects=objects))
    with Image.open(folder / 'assembled.png') as im:
        im.thumbnail((960, 960))
        im.convert('RGB').save(dest / 'preview.jpg', quality=95)
    save(dest / 'project.json', dict(type='scene', file='scene.json', preview='preview.jpg', title=art.plan.get('title', 'Character')))
    return dest
