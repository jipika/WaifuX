#!/usr/bin/env python3
"""native-character V3 local runner; supports NB3 Live2D prep, multi-bone rigs, and PKGV0013 packing."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import shutil
import sys
import uuid

VERSION = {
    'skillID': 'native-character',
    'version': 3,
    'versions': [2, 3],
    'offline': True,
    'commands': ['brief', 'split', 'register', 'qa', 'grid', 'clean-hover', 'pack', 'demo', 'run', 'status', 'doctor'],
    'approval': 'static digest then motion review',
}


def runtime(resources):
    local = Path(__file__).resolve().with_name('local.json')
    configured = json.loads(local.read_bytes()).get('resources') if local.is_file() else None
    roots = [
        resources,
        os.environ.get('WAIFUX_RESOURCES'),
        configured,
        '/Applications/WaifuX.app/Contents/Resources',
    ]
    for root in roots:
        if not root:
            continue
        folder = Path(root).expanduser().resolve()
        binary = folder / 'wallpaper-wgpu'
        if binary.is_file() and os.access(binary, os.X_OK) and (folder / 'assets').is_dir():
            return folder
        if resources:
            break


def _parse_box(spec):
    vals = [int(v.strip()) for v in spec.split(',')]
    if len(vals) != 4:
        raise ValueError(f'expected x0,y0,x1,y1 got {spec!r}')
    return tuple(vals)


def _parse_shift(spec):
    vals = [int(v.strip()) for v in spec.split(',')]
    if len(vals) != 2:
        raise ValueError(f'expected dx,dy got {spec!r}')
    return tuple(vals)


def _parse_marker(spec):
    name, coords = spec.split(':', 1)
    xs = [float(v.strip()) for v in coords.split(',')]
    if len(xs) != 2:
        raise ValueError(f'expected name:x,y got {spec!r}')
    return (name.strip(), xs[0], xs[1])


def run(args):
    from art import Artwork, brief, inventory, save, require
    root = Path(args.jobs).expanduser().resolve()
    job = str(uuid.uuid4())
    folder = root / job
    folder.mkdir(parents=True, mode=0o700)
    receipt = dict(skillID='native-character', version=3, jobID=job, folder=str(folder), artisticApproval=False)

    def update(state, stage, **kw):
        receipt.update(state=state, stage=stage, **kw)
        save(folder / 'receipt.new', receipt)
        (folder / 'receipt.new').replace(folder / 'receipt.json')
        return receipt

    print('jobID:', job, file=sys.stderr, flush=True)
    update('running', 'inputs')
    try:
        path = Path(args.manifest).expanduser()
        require(path.is_file(), 'manifest not found')
        missing = inventory(path)
        if missing:
            save(folder / 'generation.json', brief(missing))
            return update('needsArt', 'inputs', missing=missing), 2
        art = Artwork(path)
        update('running', 'static')
        report = art.review(folder)
        token = art.digest.hexdigest()
        receipt.update(
            reviewPath=str(folder / 'review.png'),
            cyanReviewPath=report['cyanReviewPath'],
            sampled=report['sampled'],
            outliers=report['outliers'],
            warnings=report['warnings'],
        )
        if report['outliers']:
            return update('needsArt', 'palette', message='Correct sampled colours, then repeat the static review.'), 2
        if not args.approve:
            return update('awaitingReview', 'static', digest=token), 0
        require(args.approve == token, 'stale approval: inspect the new assembly before binding')
        receipt['approvedDigest'] = token
        update('running', 'rig')
        from puppet import export
        scene = export(art, folder)
        receipt.update(scenePath=str(scene), auditPath=str(folder / 'mesh.json'))

        if args.pack or args.zip:
            update('running', 'pack')
            from pkg import pack_scene
            zip_out = (folder / 'Character-PKG.zip') if args.zip else None
            pack_info = pack_scene(scene, folder / 'Packed', zip_path=zip_out, zip_prefix='CharacterPacked')
            receipt.update(pack=pack_info)

        if args.scene_only:
            return update('sceneOnly', 'motionNotReviewed'), 0

        update('running', 'bake')
        resources = runtime(args.resources)
        require(resources is not None, 'renderer unavailable; give --resources or WAIFUX_RESOURCES. Scene retained.')
        from film import bake
        result = bake(art, folder, resources, args.baseline)
        if (args.pack or args.zip) and args.verify_pkg:
            update('running', 'verifyPkg')
            from pkg import verify_bare_pkg
            result['barePkg'] = verify_bare_pkg(scene, folder / 'Packed', resources)
        return update('awaitingReview', 'motion', **result), 0
    except Exception as exc:
        return update('failed', receipt['stage'], error=f'{type(exc).__name__}: {exc}'), 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='cmd', required=True)
    sub.add_parser('list', aliases=['studio_list_skills'])
    sub.add_parser('doctor').add_argument('--resources')
    sub.add_parser('brief').add_argument('names', nargs='+')

    split = sub.add_parser('split')
    split.add_argument('atlas')
    split.add_argument('destination')
    split.add_argument('--count', type=int, required=True)

    reg = sub.add_parser('register', help='SIFT+ECC register NB3 RGBA onto reference, optionally reproject or underpaint')
    reg.add_argument('source')
    reg.add_argument('reference')
    reg.add_argument('output')
    reg.add_argument('--reproject', action='store_true', help='Re-project crisp full-res reference RGB inside NB3 alpha core')
    reg.add_argument('--underpaint', help='Occluder foreground RGBA PNG to composite registered body behind reference')
    reg.add_argument('--dilate', type=int, default=8)
    reg.add_argument('--protect', action='append', default=[], help='Protected box x0,y0,x1,y1 where NB3 pixels stay untouched')
    reg.add_argument('--exclude-ref', action='append', default=[], help='Box x0,y0,x1,y1 excluded from reference SIFT matching')
    reg.add_argument('--no-tone-match', action='store_true')

    qa_p = sub.add_parser('qa', help='Generate 5-panel bright-cyan Live2D hole/seam QA sheet')
    qa_p.add_argument('reference')
    qa_p.add_argument('body')
    qa_p.add_argument('output')
    qa_p.add_argument('--fg', action='append', required=True, help='Foreground RGBA layer (repeatable)')
    qa_p.add_argument('--front', action='append', default=[], help='Optional front overlay RGBA (e.g. cape/collar)')
    qa_p.add_argument('--shift', action='append', default=[], help='Test shift dx,dy matching each --fg')
    qa_p.add_argument('--box', help='Optional zoom view box x0,y0,x1,y1')
    qa_p.add_argument('--title', default='Live2D QA')

    grid_p = sub.add_parser('grid', help='Overlay pixel coordinate measurement grid for exact joint pivot readout')
    grid_p.add_argument('source')
    grid_p.add_argument('output')
    grid_p.add_argument('--step', type=int, default=100)
    grid_p.add_argument('--minor', type=int, default=50)
    grid_p.add_argument('--mark', action='append', default=[], help='Optional joint marker name:x,y')
    grid_p.add_argument('--title', default='')
    grid_p.add_argument('--full-canvas', action='store_true')

    hv_p = sub.add_parser('clean-hover', help='Tighten hover highlight mask and fade inner crop edges to alpha=0')
    hv_p.add_argument('source')
    hv_p.add_argument('output')
    hv_p.add_argument('--box', help='Optional inner crop box x0,y0,x1,y1')
    hv_p.add_argument('--dilate', type=int, default=10)
    hv_p.add_argument('--fade', type=int, default=36)
    hv_p.add_argument('--feather', type=float, default=2.5)

    pk_p = sub.add_parser('pack', help='Verify closure, pack PKGV0013 scene.pkg, and optionally run bare-PKG parity check')
    pk_p.add_argument('scene')
    pk_p.add_argument('output')
    pk_p.add_argument('--zip', dest='zip_path', help='Optional portable ZIP output path')
    pk_p.add_argument('--verify', action='store_true', help='Verify loose vs bare scene.pkg pixel parity via renderer')
    pk_p.add_argument('--resources')
    pk_p.add_argument('--size', default='1280x720')

    demo = sub.add_parser('demo')
    demo.add_argument('destination')
    demo.add_argument('--portrait', action='store_true')
    demo.add_argument('--multibone', action='store_true')

    task = sub.add_parser('run', aliases=['studio_run_skill'])
    task.add_argument('manifest')
    task.add_argument('--approve')
    task.add_argument('--resources')
    task.add_argument('--baseline')
    task.add_argument('--scene-only', action='store_true')
    task.add_argument('--pack', action='store_true')
    task.add_argument('--zip', action='store_true')
    task.add_argument('--verify-pkg', action='store_true')

    query = sub.add_parser('status', aliases=['studio_get_skill_status'])
    query.add_argument('job')
    for p in (task, query):
        p.add_argument('--jobs', default='./character-jobs')

    a = parser.parse_args()
    if a.cmd in ('list', 'studio_list_skills'):
        return {'skills': [VERSION]}, 0
    if a.cmd == 'doctor':
        from pkg import find_capture_frame
        root = runtime(a.resources)
        cap = find_capture_frame(root)
        libs = {k: bool(importlib.util.find_spec(k)) for k in ('PIL', 'numpy', 'cv2')}
        bins = {b: shutil.which(b) for b in ('ffmpeg', 'ffprobe')}
        return dict(
            python=sys.version.split()[0],
            version=3,
            libraries=libs,
            resources=str(root) if root else None,
            captureFrame=str(cap) if cap else None,
            **bins,
        ), int(not (root and all(libs.values()) and all(bins.values())))
    if a.cmd in ('status', 'studio_get_skill_status'):
        job = str(uuid.UUID(a.job))
        return json.loads((Path(a.jobs).expanduser() / job / 'receipt.json').read_bytes()), 0
    if a.cmd == 'brief':
        from art import brief
        return brief(a.names), 0
    if a.cmd == 'split':
        from art import split_atlas
        return split_atlas(a.atlas, Path(a.destination), a.count), 0
    if a.cmd == 'register':
        import numpy as np
        from PIL import Image
        from live2d import sift_register_rgba, reproject_visible, underpaint_body
        src = np.array(Image.open(a.source).convert('RGBA'))
        ref = np.array(Image.open(a.reference).convert('RGBA'))
        ref_mask = None
        if a.exclude_ref:
            ref_mask = np.full(ref.shape[:2], 255, dtype=np.uint8)
            for box in a.exclude_ref:
                x0, y0, x1, y1 = _parse_box(box)
                ref_mask[max(0, y0):min(ref.shape[0], y1), max(0, x0):min(ref.shape[1], x1)] = 0
        warped, _, info = sift_register_rgba(src, ref, ref_mask=ref_mask, label=Path(a.source).stem, match_tone=not a.no_tone_match)
        out = warped
        if a.reproject:
            prot = [_parse_box(b) for b in a.protect]
            out = reproject_visible(warped, ref, protect_boxes=prot)
            info['reprojected'] = True
        if a.underpaint:
            occ = np.array(Image.open(a.underpaint).convert('RGBA'))[..., 3]
            out = underpaint_body(ref, out, occ, dilate_px=a.dilate)
            info['underpainted'] = True
        out_p = Path(a.output)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        Image.fromarray(out, 'RGBA').save(out_p)
        info['output'] = str(out_p.resolve())
        return info, 0
    if a.cmd == 'qa':
        import numpy as np
        from PIL import Image
        from live2d import cyan_qa_sheet
        ref = np.array(Image.open(a.reference).convert('RGBA'))
        body = np.array(Image.open(a.body).convert('RGBA'))
        fgs = [np.array(Image.open(p).convert('RGBA')) for p in a.fg]
        fronts = [np.array(Image.open(p).convert('RGBA')) for p in a.front]
        shifts = [_parse_shift(s) for s in a.shift] if a.shift else None
        vb = _parse_box(a.box) if a.box else None
        return cyan_qa_sheet(ref, body, fgs, Path(a.output), view_box=vb, shifts=shifts, front_overlays=fronts, title=a.title), 0
    if a.cmd == 'grid':
        import numpy as np
        from PIL import Image
        from live2d import joint_grid
        im = np.array(Image.open(a.source).convert('RGBA'))
        marks = [_parse_marker(m) for m in a.mark]
        return joint_grid(im, Path(a.output), step=a.step, minor=a.minor, markers=marks, title=a.title, crop_to_content=not a.full_canvas), 0
    if a.cmd == 'clean-hover':
        import numpy as np
        from PIL import Image
        from live2d import clean_hover_mask
        im = np.array(Image.open(a.source).convert('RGBA'))
        box = _parse_box(a.box) if a.box else None
        cleaned, info = clean_hover_mask(im, crop_box=box, dilate_px=a.dilate, edge_fade_px=a.fade, feather_sigma=a.feather)
        out_p = Path(a.output)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        Image.fromarray(cleaned, 'RGBA').save(out_p)
        info['output'] = str(out_p.resolve())
        return info, 0
    if a.cmd == 'pack':
        from pkg import pack_scene, verify_bare_pkg
        res = pack_scene(Path(a.scene), Path(a.output), zip_path=Path(a.zip_path) if a.zip_path else None)
        if a.verify:
            root = runtime(a.resources)
            if root is None:
                raise RuntimeError('renderer unavailable; pass --resources or WAIFUX_RESOURCES')
            sw, sh = [int(v) for v in a.size.lower().split('x')]
            res['barePkg'] = verify_bare_pkg(Path(a.scene), Path(a.output), root, size=(sw, sh))
        return res, 0
    if a.cmd == 'demo':
        from sample import create
        return {'manifest': str(create(Path(a.destination), a.portrait, a.multibone))}, 0
    return run(a)


if __name__ == '__main__':
    try:
        result, code = main()
    except Exception as exc:
        result, code = {'error': str(exc)}, 1
    print(json.dumps(result, ensure_ascii=False, indent=2))
    sys.exit(code)
