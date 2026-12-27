"""Scene closure validation, PKGV0013 scene.pkg packer, ZIP integrity, and bare-PKG parity verification."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess as sp
import tempfile
import zipfile

import numpy as np
from PIL import Image

from art import require


def verify_scene_closure(scene_dir: Path):
    """Ensure every asset referenced by scene.json exists, every .mdl starts with MDLV0019 and
    embeds its exact material path, and no orphan files pollute the scene folder.
    """
    scene_dir = Path(scene_dir).resolve()
    require((scene_dir / 'scene.json').is_file(), 'scene.json not found')
    require((scene_dir / 'project.json').is_file(), 'project.json not found')
    scene = json.loads((scene_dir / 'scene.json').read_bytes())
    project = json.loads((scene_dir / 'project.json').read_bytes())

    refs = {'scene.json', 'project.json'}
    preview = project.get('preview')
    if preview:
        refs.add(preview)

    for obj in scene.get('objects', []):
        m_rel = obj.get('image')
        if not m_rel:
            continue
        refs.add(m_rel)
        m_path = scene_dir / m_rel
        require(m_path.is_file(), f'missing model json: {m_rel}')
        m = json.loads(m_path.read_bytes())
        mat_rel = m.get('material')
        require(mat_rel, f'model {m_rel} missing material')
        refs.add(mat_rel)
        mat_path = scene_dir / mat_rel
        require(mat_path.is_file(), f'missing material json: {mat_rel}')
        if 'puppet' in m:
            mdl_rel = m['puppet']
            refs.add(mdl_rel)
            mdl_path = scene_dir / mdl_rel
            require(mdl_path.is_file(), f'missing puppet mdl: {mdl_rel}')
            raw = mdl_path.read_bytes()
            require(raw.startswith(b'MDLV0019\0') and mat_rel.encode('utf-8') in raw,
                    f'invalid MDLV0019 or material mismatch in {mdl_rel}')
        mat = json.loads(mat_path.read_bytes())
        for layer in mat.get('passes', []):
            for tname in layer.get('textures', []):
                tex_rel = f'materials/{tname}.tex'
                refs.add(tex_rel)
                require((scene_dir / tex_rel).is_file(), f'missing texture: {tex_rel}')

    actual = {
        str(p.relative_to(scene_dir))
        for p in scene_dir.rglob('*')
        if p.is_file() and p.name != '.DS_Store'
    }
    missing = sorted(refs - actual)
    extra = sorted(actual - refs)
    require(not missing, f'missing referenced files: {missing}')
    require(not extra, f'orphan unreferenced files in scene dir: {extra}')
    return sorted(actual)


def write_pkg(out_path: Path, root_dir: Path, rel_files):
    """Pack relative files from root_dir into a valid Wallpaper Engine PKGV0013 container."""
    magic = b'PKGV0013'
    files = sorted(rel_files)
    header = bytearray(struct.pack('<I', len(magic)) + magic + struct.pack('<I', len(files)))
    cur = 0
    blob = bytearray()
    for rel in files:
        data = (root_dir / rel).read_bytes()
        kb = rel.encode('utf-8')
        header += struct.pack('<I', len(kb)) + kb + struct.pack('<II', cur, len(data))
        blob += data
        cur += len(data)
    out_path.write_bytes(bytes(header) + bytes(blob))


def pack_scene(scene_dir: Path, out_dir: Path, zip_path: Path = None, zip_prefix: str = None):
    """Validate scene closure, build import-ready out_dir/{scene.pkg, project.json, preview.jpg},
    and optionally write + verify a portable ZIP archive.
    """
    scene_dir = Path(scene_dir).resolve()
    out_dir = Path(out_dir).resolve()
    actual = verify_scene_closure(scene_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    pkg_files = [f for f in actual if f != 'project.json']
    pkg_path = out_dir / 'scene.pkg'
    write_pkg(pkg_path, scene_dir, pkg_files)
    shutil.copyfile(scene_dir / 'project.json', out_dir / 'project.json')
    project = json.loads((scene_dir / 'project.json').read_bytes())
    preview = project.get('preview')
    copied = ['scene.pkg', 'project.json']
    if preview and (scene_dir / preview).is_file():
        shutil.copyfile(scene_dir / preview, out_dir / preview)
        copied.append(preview)

    result = dict(
        closureFiles=len(actual),
        packedFiles=len(pkg_files),
        pkgDir=str(out_dir),
        pkgPath=str(pkg_path),
        pkgBytes=pkg_path.stat().st_size,
    )

    if zip_path is not None:
        zip_path = Path(zip_path).resolve()
        zip_path.parent.mkdir(parents=True, exist_ok=True)
        prefix = zip_prefix or out_dir.name
        with zipfile.ZipFile(zip_path, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=4) as z:
            for fn in copied:
                z.write(out_dir / fn, f'{prefix}/{fn}')
        with zipfile.ZipFile(zip_path) as z:
            require(z.testzip() is None, 'corrupt ZIP archive')
            for fn in copied:
                h_zip = hashlib.sha256(z.read(f'{prefix}/{fn}')).hexdigest()
                h_disk = hashlib.sha256((out_dir / fn).read_bytes()).hexdigest()
                require(h_zip == h_disk, f'ZIP hash mismatch for {fn}')
        result['zipPath'] = str(zip_path)
        result['zipBytes'] = zip_path.stat().st_size
    return result


def find_capture_frame(resources: Path = None):
    """Locate optional wallpaper-wgpu capture_frame binary for fast single-frame headless parity checks."""
    candidates = []
    if os.environ.get('WAIFUX_CAPTURE_FRAME'):
        candidates.append(Path(os.environ['WAIFUX_CAPTURE_FRAME']).expanduser())
    if resources:
        res = Path(resources).resolve()
        candidates.extend([
            res / 'capture_frame',
            res.parent.parent / 'wallpaper-wgpu/target/release/capture_frame',
            res.parent / 'wallpaper-wgpu/target/release/capture_frame',
        ])
    for c in candidates:
        if c.is_file() and os.access(c, os.X_OK):
            return c
    return None


def _render_frame(src_dir: Path, resources: Path, out_png: Path, log_path: Path,
                  capture_bin: Path = None, size=(1280, 720), frames: int = 24):
    env = {**os.environ, 'RUST_LOG': 'info', 'PATH': f'{resources}:' + os.environ.get('PATH', '')}
    if capture_bin is not None:
        cmd = [
            str(capture_bin), str(src_dir), '--assets', str(resources / 'assets'),
            '--out', str(out_png), '--frames', str(frames),
            '--size', f'{size[0]}x{size[1]}', '--fixed-dt', '30',
            '--pointer-path', f'{size[0]/2:.1f},{size[1]/2:.1f}:{size[0]/2:.1f},{size[1]/2:.1f}',
        ]
        with log_path.open('wb') as lf:
            sp.run(cmd, stdout=lf, stderr=sp.STDOUT, check=True, timeout=180, env=env)
        img = np.array(Image.open(out_png).convert('RGB'), dtype=np.float32)
    else:
        import cv2 as cv
        mp4 = out_png.with_suffix('.mp4')
        cmd = [
            str(resources / 'wallpaper-wgpu'), 'bake', str(src_dir),
            '--assets', str(resources / 'assets'), '--out', str(mp4),
            '--period', '2', '--duration', '2', '--fps', '24', '--warmup', '0',
            '--no-bake-interpolate', '--no-loop-analyze',
            '--size', f'{size[0]}x{size[1]}', '--bitrate', '18000',
        ]
        with log_path.open('wb') as lf:
            sp.run(cmd, stdout=lf, stderr=sp.STDOUT, check=True, timeout=240, env=env)
        cap = cv.VideoCapture(str(mp4))
        ok, frame = cap.read()
        cap.release()
        require(ok, f'failed to decode baked frame from {mp4}')
        img = frame[:, :, ::-1].astype(np.float32)
        Image.fromarray(img.astype(np.uint8)).save(out_png)
        mp4.unlink(missing_ok=True)

    log_txt = log_path.read_text(errors='replace')
    bad_markers = ('MDLE matrix count mismatch', 'Failed to load', 'not found')
    hits = [m for m in bad_markers if m in log_txt]
    require(not hits, f'renderer warnings in {log_path.name}: {hits}')
    return img


def verify_bare_pkg(scene_dir: Path, pkg_dir: Path, resources: Path, capture_bin: Path = None,
                    size=(1280, 720), frames: int = 24, max_mae: float = 0.5):
    """Copy ONLY scene.pkg into an isolated bare folder (zero loose files) and verify
    zero loader warnings plus pixel parity against the loose scene directory.
    """
    scene_dir = Path(scene_dir).resolve()
    pkg_file = Path(pkg_dir).resolve() / 'scene.pkg'
    require(pkg_file.is_file(), 'scene.pkg not found for bare verification')
    resources = Path(resources).resolve()
    cap = capture_bin or find_capture_frame(resources)

    with tempfile.TemporaryDirectory(prefix='nc-bare-pkg-') as td:
        tmp = Path(td)
        bare = tmp / 'bare'
        bare.mkdir()
        shutil.copyfile(pkg_file, bare / 'scene.pkg')
        require(len(list(bare.iterdir())) == 1, 'bare directory must contain only scene.pkg')

        loose_img = _render_frame(scene_dir, resources, tmp / 'loose.png', tmp / 'loose.log', cap, size, frames)
        bare_img = _render_frame(bare, resources, tmp / 'bare.png', tmp / 'bare.log', cap, size, frames)
        mae = float(np.abs(loose_img - bare_img).mean())
        require(mae <= max_mae, f'loose vs bare scene.pkg pixel MAE {mae:.4f} > {max_mae}')
        return dict(
            bareParityMAE=round(mae, 5),
            backend='capture_frame' if cap else 'wallpaper-wgpu-bake',
            size=list(size),
            warningsClean=True,
        )
