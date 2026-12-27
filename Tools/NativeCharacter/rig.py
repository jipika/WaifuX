"""Hierarchical multi-bone skeletal skinning for Wallpaper Engine MDLV0019 / MDLS0001 / MDLA0002.

Matched 100% to wallpaper-wgpu (mdl_loader.rs / pose.rs / evaluate.rs / genericimage4.vert):
- Vertex format 0x01800009 (52B): xyz(f32x3) + blendIndices(u32x4) + blendWeights(f32x4) + uv(f32x2)
- Mesh-local Y-up coords: lx = x - w/2, ly = h/2 - y
- Z-euler angle in Y-up right-handed coords: rz_up = -radians(angle_clockwise_in_topdown_canvas)
- Enforces pure anatomical joint-pivot rotation chains & crease hinges (zero rubber-band shear!).
"""
import math
import struct
import numpy as np

from art import require

FMT = 0x01800009
VERTEX_DTYPE = np.dtype([
    ('xyz', '<f4', 3),
    ('indices', '<u4', 4),
    ('weights', '<f4', 4),
    ('uv', '<f4', 2),
])


def _pack(fmt, *items):
    return struct.pack('<' + fmt, *items)


def smoothstep(e0, e1, x):
    span = e1 - e0
    if abs(span) < 1e-6:
        span = 1e-6 if span >= 0 else -1e-6
    t = np.clip((x - e0) / span, 0.0, 1.0)
    return t * t * (3.0 - 2.0 * t)


def seg_proj(px, py, a, b):
    vx, vy = b[0] - a[0], b[1] - a[1]
    l2 = max(1e-6, vx * vx + vy * vy)
    return ((px - a[0]) * vx + (py - a[1]) * vy) / l2


def _trs_math(tx, ty, tz, rz_rad, sx=1.0, sy=1.0):
    """Standard mathematical 4x4 matrix M where p' = M @ p for column vector p = [x, y, z, 1]^T."""
    c, s = math.cos(rz_rad), math.sin(rz_rad)
    return np.array([
        [c * sx, -s * sy, 0.0, tx],
        [s * sx,  c * sy, 0.0, ty],
        [0.0,     0.0,    1.0, tz],
        [0.0,     0.0,    0.0, 1.0],
    ], dtype=np.float64)


def make_grid(cw: int, ch: int, grid_px: float = 12.0, max_verts: int = 58000):
    """Build a regular grid whose vertex count is strictly safe for uint16 indices (< 65535)."""
    gp = max(2.0, float(grid_px))
    nx = max(2, int(math.ceil(cw / gp)))
    ny = max(2, int(math.ceil(ch / gp)))
    while (nx + 1) * (ny + 1) > max_verts:
        gp *= 1.15
        nx = max(2, int(math.ceil(cw / gp)))
        ny = max(2, int(math.ceil(ch / gp)))
    gx = np.linspace(0.0, cw, nx + 1, dtype=np.float32)
    gy = np.linspace(0.0, ch, ny + 1, dtype=np.float32)
    XX, YY = np.meshgrid(gx, gy)
    return nx, ny, XX.ravel(), YY.ravel()


def build_chain_weights(px, py, joints, pin_axis=None, transition=0.22, rigid_tip=True):
    """Build normalized 4-slot weights for a pure rotational kinematic chain:
    bone 0 = root (static anchor), bones 1..K = joints[0..K-1] (e.g. shoulder -> elbow -> wrist).
    K must be in 1..3 (so total bone count <= 4 fits directly into 4-slot GPU skinning).
    """
    K = len(joints)
    require(1 <= K <= 3, 'chain supports 1..3 moving joints (+ root = max 4 bones)')
    N = len(px)

    if pin_axis is not None:
        a, b = pin_axis
        t_pin = seg_proj(px, py, a, b)
        w_root = 1.0 - smoothstep(0.0, 1.0, t_pin)
    else:
        w_root = np.zeros(N, dtype=np.float32)

    rem = 1.0 - w_root
    if K == 1:
        idx = np.column_stack([np.zeros(N), np.ones(N), np.zeros(N), np.zeros(N)]).astype(np.uint32)
        w = np.column_stack([w_root, rem, np.zeros(N), np.zeros(N)]).astype(np.float32)
    elif K == 2:
        t1 = seg_proj(px, py, joints[0], joints[1])
        u2 = smoothstep(1.0 - transition, 1.0 + (0.08 if rigid_tip else transition), t1)
        w1 = rem * (1.0 - u2)
        w2 = rem * u2
        idx = np.column_stack([np.zeros(N), np.ones(N), np.full(N, 2), np.zeros(N)]).astype(np.uint32)
        w = np.column_stack([w_root, w1, w2, np.zeros(N)]).astype(np.float32)
    else:
        t1 = seg_proj(px, py, joints[0], joints[1])
        t2 = seg_proj(px, py, joints[1], joints[2])
        u2 = smoothstep(1.0 - transition, 1.0 + transition * 0.8, t1)
        u3 = smoothstep(1.0 - transition, 1.0 + (0.08 if rigid_tip else transition), t2) * u2
        w1 = rem * (1.0 - u2)
        w2 = rem * u2 * (1.0 - u3)
        w3 = rem * u3
        idx = np.column_stack([np.zeros(N), np.ones(N), np.full(N, 2), np.full(N, 3)]).astype(np.uint32)
        w = np.column_stack([w_root, w1, w2, w3]).astype(np.float32)

    w /= np.maximum(1e-8, w.sum(axis=1, keepdims=True))
    return idx, w


def build_hinge_weights(px, py, line_a, line_b, blend_px=24.0, side=1):
    """Split mesh cleanly along an anatomical crease line (line_a -> line_b).
    Bone 0 = static root on one side; Bone 1 = rigid rotating limb/prop on the other side.
    """
    vx, vy = line_b[0] - line_a[0], line_b[1] - line_a[1]
    length = max(1e-6, math.hypot(vx, vy))
    # Signed perpendicular distance to crease line in top-down canvas pixels
    signed_d = ((px - line_a[0]) * (-vy) + (py - line_a[1]) * vx) / length * float(side)
    u = smoothstep(-blend_px * 0.5, blend_px * 0.5, signed_d)
    N = len(px)
    idx = np.column_stack([np.zeros(N), np.ones(N), np.zeros(N), np.zeros(N)]).astype(np.uint32)
    w = np.column_stack([1.0 - u, u, np.zeros(N), np.zeros(N)]).astype(np.float32)
    return idx, w


def write_multibone_mdl(
    image_rgba: np.ndarray,
    bones: list,
    frame_locals_fn,
    n_frames: int,
    fps: int,
    material_name: str,
    grid_px: float = 12.0,
    weights_fn=None,
):
    """Write a native Wallpaper Engine MDLV0019 / MDLS0001 / MDLA0002 multi-bone skeletal model.
    bones: [{'name': str, 'parent': int (-1 for root), 'pos': (x_up, y_up)}, ...]
    frame_locals_fn(bone_idx, frame_idx) -> (dx_local_up, dy_local_up, rz_local_rad)
    """
    h, w = image_rgba.shape[:2]
    nx, ny, gx, gy = make_grid(w, h, grid_px=grid_px)
    uv_u = (gx / w).astype(np.float32)
    uv_v = (gy / h).astype(np.float32)
    lx = (gx - w / 2.0).astype(np.float32)
    ly = (h / 2.0 - gy).astype(np.float32)

    n_bones = len(bones)
    require(1 <= n_bones <= 32, 'bone count must be 1..32')
    require(bones[0]['parent'] == -1, 'bone 0 must be root (parent=-1)')
    if weights_fn is None:
        idx4 = np.zeros((len(lx), 4), dtype=np.uint32)
        w4 = np.zeros((len(lx), 4), dtype=np.float32)
        w4[:, 0] = 1.0
    else:
        idx4, w4 = weights_fn(lx, ly, image_rgba)
        w4 = w4.astype(np.float32)
        w4 /= np.maximum(1e-8, w4.sum(axis=1, keepdims=True))

    vertices = np.zeros(len(lx), dtype=VERTEX_DTYPE)
    vertices['xyz'][:, 0] = lx
    vertices['xyz'][:, 1] = ly
    vertices['xyz'][:, 2] = 0.0
    vertices['indices'] = idx4.astype(np.uint32)
    vertices['weights'] = w4.astype(np.float32)
    vertices['uv'][:, 0] = uv_u
    vertices['uv'][:, 1] = uv_v

    start = (np.arange(ny)[:, None] * (nx + 1) + np.arange(nx)[None, :]).reshape(-1, 1)
    indices = (start + [0, 1, nx + 1, 1, nx + 2, nx + 1]).astype('<u2').ravel()

    mat_b = material_name.encode('utf-8')
    data = (
        b'MDLV0019\0' + _pack('3I', FMT, 1, 1) + mat_b + b'\0' +
        _pack('2I', FMT, vertices.nbytes) + vertices.tobytes() +
        _pack('I', indices.nbytes) + indices.tobytes()
    )

    bind_offsets = []
    for i, b in enumerate(bones):
        px, py = b['pos']
        par = b['parent']
        require(par < i, 'bones must be topologically ordered (parent < child)')
        if par < 0:
            bind_offsets.append((float(px), float(py)))
        else:
            ppar = bones[par]['pos']
            bind_offsets.append((float(px - ppar[0]), float(py - ppar[1])))

    bones_blob = bytearray()
    for i, b in enumerate(bones):
        nm = b['name'].encode('utf-8')
        ox, oy = bind_offsets[i]
        mat = np.array([
            [1.0, 0.0, 0.0, 0.0],
            [0.0, 1.0, 0.0, 0.0],
            [0.0, 0.0, 1.0, 0.0],
            [ox,  oy,  0.0, 1.0],
        ], dtype='<f4')
        bones_blob += nm + b'\0' + _pack('3i', 0, int(b['parent']), 64) + mat.tobytes() + b'{}\0'

    anim_records = [np.zeros((n_frames, 9), dtype='<f4') for _ in range(n_bones)]
    for f in range(n_frames):
        for i in range(n_bones):
            dx, dy, rz = frame_locals_fn(i, f)
            ox, oy = bind_offsets[i]
            anim_records[i][f, 0] = ox + dx
            anim_records[i][f, 1] = oy + dy
            anim_records[i][f, 2] = 0.0
            anim_records[i][f, 5] = rz
            anim_records[i][f, 6:9] = 1.0

    anim = bytearray()
    anim += _pack('3I', 1, 100, 0) + b'pose\0loop\0' + _pack('f3I', float(fps), int(n_frames), 0, int(n_bones))
    for i in range(n_bones):
        raw = anim_records[i].tobytes()
        anim += _pack('2I', i, len(raw)) + raw

    end_mdls = len(data) + 17 + len(bones_blob)
    blob = bytearray(data + b'MDLS0001\0' + _pack('2I', end_mdls, n_bones) + bones_blob)
    blob += b'MDLA0002\0' + _pack('I', end_mdls + 17 + len(anim)) + anim + _pack('I', 0)
    return bytes(blob)


def cpu_skin_points(points_xy_up, weights_idx, weights_val, bones, frame_locals_fn, f):
    """Exact CPU forward kinematics matching GPU `sum(w_i * (world_i * inv_bind_i))`."""
    n_b = len(bones)
    bind_world = []
    world = []
    for i, b in enumerate(bones):
        par = b['parent']
        ox = float(b['pos'][0]) if par < 0 else float(b['pos'][0] - bones[par]['pos'][0])
        oy = float(b['pos'][1]) if par < 0 else float(b['pos'][1] - bones[par]['pos'][1])
        B = _trs_math(ox, oy, 0.0, 0.0)
        bind_world.append(B if par < 0 else (bind_world[par] @ B))
        dx, dy, rz = frame_locals_fn(i, f)
        L = _trs_math(ox + dx, oy + dy, 0.0, rz)
        world.append(L if par < 0 else (world[par] @ L))

    skins = [world[i] @ np.linalg.inv(bind_world[i]) for i in range(n_b)]
    P = np.ones((len(points_xy_up), 4), dtype=np.float64)
    P[:, 0] = points_xy_up[:, 0]
    P[:, 1] = points_xy_up[:, 1]
    out = np.zeros((len(points_xy_up), 2), dtype=np.float64)
    for k in range(4):
        wk = weights_val[:, k]
        if not np.any(wk):
            continue
        ik = weights_idx[:, k].astype(int)
        for b_idx in np.unique(ik):
            m = ik == b_idx
            moved = (skins[b_idx] @ P[m].T).T
            out[m] += wk[m, None] * moved[:, :2]
    return out


def audit_multibone_mdl(blob: bytes, image_rgba: np.ndarray, expected_frames: int, expected_fps: int,
                        canvas_max_dim: int = None, rigid_bone_indices=None, name: str = 'part'):
    """Parse an emitted MDLV0019/MDLS0001/MDLA0002 binary back from disk and verify:
    - Exact binary structure, weight sum == 1, unit scale == 1
    - Every visible triangle keeps positive oriented area ratio in (0.03, 3.0)
    - Optional rigid-bone segments have < 0.01px pairwise distance drift
    - Bounded single-frame travel including loop seam
    """
    require(blob[:9] == b'MDLV0019\0', f'{name}: invalid MDLV0019 header')
    pos = blob.index(b'\0', 21) + 9
    vbytes, = struct.unpack_from('<I', blob, pos - 4)
    v = np.frombuffer(blob, VERTEX_DTYPE, vbytes // 52, pos)
    pos += vbytes
    ibytes, = struct.unpack_from('<I', blob, pos)
    tri = np.frombuffer(blob, '<u2', ibytes // 2, pos + 4).reshape(-1, 3)
    require(len(v) <= 65535 and int(tri.max()) < len(v), f'{name}: vertex/index overflow')
    require(np.allclose(v['weights'].sum(axis=1), 1.0, atol=1e-4), f'{name}: weights not normalized')

    mdls = blob.index(b'MDLS0001\0', pos + 4 + ibytes)
    _, n_bones = struct.unpack_from('<II', blob, mdls + 9)
    p = mdls + 17
    parents = []
    bind_local = []
    for _ in range(n_bones):
        nul = blob.index(b'\0', p)
        p = nul + 1
        _, par, _ = struct.unpack_from('<3i', blob, p)
        p += 12
        mat = np.frombuffer(blob, '<f4', 16, p).reshape(4, 4).astype(np.float64)
        # Stored in column-major layout matching _trs_col_major (mat[3, 0..2] = translation)
        p += 64
        p = blob.index(b'\0', p) + 1
        parents.append(par)
        bind_local.append(mat.T)

    at = blob.index(b'pose\0loop\0', p) + 10
    fps, n_f, _, count = struct.unpack_from('<f3I', blob, at)
    require(n_f == expected_frames and abs(fps - expected_fps) < 1e-3 and count == n_bones,
            f'{name}: animation header mismatch')
    at += 16
    channels = []
    for i in range(n_bones):
        k, length = struct.unpack_from('<II', blob, at)
        at += 8
        require(k == i and length == n_f * 36, f'{name}: channel {i} size mismatch')
        channels.append(np.frombuffer(blob, '<f4', n_f * 9, at).reshape(n_f, 9))
        at += length
    m = np.asarray(channels, dtype=np.float64)
    require(np.isfinite(m).all() and np.allclose(m[:, :, 6:], 1.0, atol=1e-5) and at + 4 == len(blob),
            f'{name}: non-unit scale or corrupt MDLA stream')

    # Precompute bind world & inverse bind matrices (row-vector convention matching col-major storage: M_col^T)
    bind_world = []
    for i in range(n_bones):
        par = parents[i]
        B = bind_local[i]
        bind_world.append(B if par < 0 else (bind_world[par] @ B))
    inv_bind = [np.linalg.inv(B) for B in bind_world]

    # Visible triangle mask (any visible alpha pixel inside cell keeps both triangles)
    nx = int(np.count_nonzero(v['uv'][:, 1] == 0)) - 1
    ny = len(v) // (nx + 1) - 1
    alpha = image_rgba[..., 3]
    h, w = alpha.shape
    xs = [(i * w // nx, math.ceil((i + 1) * w / nx)) for i in range(nx)]
    ys = [(j * h // ny, math.ceil((j + 1) * h / ny)) for j in range(ny)]
    vis = np.repeat([bool(alpha[t:b, l:r].any()) for t, b in ys for l, r in xs], 2)
    vis_tri = tri[vis]
    require(len(vis_tri) > 0, f'{name}: no visible triangles')

    P = np.ones((len(v), 4), dtype=np.float64)
    P[:, 0] = v['xyz'][:, 0]
    P[:, 1] = v['xyz'][:, 1]
    z0 = P[:, 0] + 1j * P[:, 1]

    def signed_area(z):
        a, b, c = z[vis_tri[:, 0]], z[vis_tri[:, 1]], z[vis_tri[:, 2]]
        return ((b - a).conj() * (c - a)).imag

    rest_area = signed_area(z0)
    idx_arr = v['indices'].astype(int)
    w_arr = v['weights'].astype(np.float64)

    def eval_frame(f_idx):
        world = []
        for i in range(n_bones):
            tx, ty, tz, _, _, rz, sx, sy, _ = m[i, f_idx]
            L = _trs_math(tx, ty, tz, rz, sx, sy)
            par = parents[i]
            world.append(L if par < 0 else (world[par] @ L))
        skins = np.stack([world[i] @ inv_bind[i] for i in range(n_bones)], axis=0)  # (B, 4, 4)
        out = np.zeros((len(v), 2), dtype=np.float64)
        for k in range(4):
            wk = w_arr[:, k]
            if not np.any(wk):
                continue
            S = skins[idx_arr[:, k]]  # (N, 4, 4)
            moved = np.einsum('nij,nj->ni', S, P)
            out += wk[:, None] * moved[:, :2]
        return out[:, 0] + 1j * out[:, 1]

    # Rigid vertex subset (purely weighted > 0.999 onto a single rigid bone)
    rigid_checks = []
    for rb in (rigid_bone_indices or []):
        mask_r = (w_arr[:, 0] > 0.999) & (idx_arr[:, 0] == rb)
        for k in range(1, 4):
            mask_r |= ((w_arr[:, k] > 0.999) & (idx_arr[:, k] == rb))
        r_ids = np.where(mask_r)[0]
        if len(r_ids) >= 2:
            rigid_checks.append((r_ids, np.abs(z0[r_ids] - z0[r_ids[0]])))

    lo, hi, drift, travel = 1.0, 1.0, 0.0, 0.0
    first = eval_frame(0)
    prev = eval_frame(n_f - 1)
    for f_idx in range(n_f):
        cur = eval_frame(f_idx)
        ratio = signed_area(cur) / rest_area
        lo = min(lo, float(ratio.min()))
        hi = max(hi, float(ratio.max()))
        if not (lo > 0.03 and hi < 3.0):
            raise ValueError(f'{name}: folded or overstretched mesh at frame {f_idx} (area {lo:.3f}..{hi:.3f})')
        travel = max(travel, float(np.abs(cur - prev).max()))
        for r_ids, d0 in rigid_checks:
            d_cur = np.abs(cur[r_ids] - cur[r_ids[0]])
            drift = max(drift, float(np.abs(d_cur - d0).max()))
        prev = cur

    seam = float(np.abs(prev - first).max())
    limit = 0.15 * float(canvas_max_dim or max(w, h))
    require(drift < 0.01, f'{name}: rigid bone distance drift {drift:.4f}px')
    require(travel < limit, f'{name}: single-frame displacement {travel:.1f}px exceeds limit {limit:.1f}px')

    def point_fn(uv):
        u, vv = float(uv[0]), float(uv[1])
        px, py = u * nx, vv * ny
        i_c, j_c = min(int(px), nx - 1), min(int(py), ny - 1)
        a_b, b_b = px - i_c, py - j_c
        second = (a_b + b_b) > 1
        t_ids = tri[2 * (i_c + j_c * nx) + int(second)]
        bw = np.array([1 - b_b, a_b + b_b - 1, 1 - a_b] if second else [1 - a_b - b_b, a_b, b_b])
        pts = np.zeros(n_f, dtype=complex)
        for f_idx in range(n_f):
            cur = eval_frame(f_idx)
            # Convert Y-up mesh displacement back to top-down complex (x + 1j * y_down)
            c_td = np.conj(cur[t_ids])
            pts[f_idx] = float(bw @ c_td.real) + 1j * float(bw @ c_td.imag)
        return pts

    return point_fn, dict(
        bones=n_bones,
        vertices=len(v),
        triangles=int(len(vis_tri)),
        minArea=round(lo, 4),
        maxArea=round(hi, 4),
        maxRigidDrift=round(drift, 5) if rigid_checks else None,
        maxStep=round(travel, 3),
        seam=round(seam, 4),
    )
