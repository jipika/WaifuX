"""Small original paper-robot fixture. No model, network or application needed."""
from PIL import Image, ImageDraw
from art import save


def create(folder, portrait=False, multibone=False):
    folder.mkdir(parents=True, exist_ok=False)
    w, h = (384, 576) if portrait else (640, 384)
    x, y = w // 2, h // 2
    bg = Image.new('RGB', (w, h), '#162639')
    ctx = ImageDraw.Draw(bg)
    for i in range(0, w, 28):
        for j in range(0, h, 28):
            ctx.ellipse((i, j, i + 2, j + 2), fill='#32495b')
    bg.save(folder / 'plate.png')
    ref = bg.convert('RGBA')
    parts = []

    def piece(name, role, cx, cy, width, height, colour, **extra):
        im = Image.new('RGBA', (width, height))
        d = ImageDraw.Draw(im)
        d.rounded_rectangle((2, 2, width - 3, height - 3), radius=min(17, height // 3), fill=colour, outline='#0c1727', width=3)
        if role == 'head':
            d.rounded_rectangle((14, 13, 112, 62), 18, fill='#20304a')
            for u in (42, 82):
                d.rounded_rectangle((u - 4, 29, u + 4, 46), 4, fill='#9effdf')
        if role == 'torso':
            d.ellipse((35, 34, 64, 63), fill='#fff1b6')
        im.save(folder / (name + '.png'))
        parts.append(dict(name=name, role=role, file=name + '.png', center=[cx / w, cy / h], **extra))
        if extra.get('pose') != 'warm':
            ref.alpha_composite(im, (cx - width // 2, cy - height // 2))

    if multibone:
        # Schema 3 fixture: 100% static torso + closed-contour 3-bone rotational arm (shoulder -> elbow -> wrist)
        piece('body', 'torso', x, y + 46, 100, 114, '#619db5', tightCrop=True, rig=dict(type='static'))
        piece('helmet', 'head', x, y - 54, 126, 90, '#ffb97c', anchor=[.5, .98], motion='custom',
              keys=[[0, 0, 0, 0, 1, 1], [.5, 0, 0, 6, 1, 1], [1, 0, 0, 0, 1, 1]])
        # Single closed-contour articulated arm (upper sleeve + forearm + rigid hand) on full canvas crop
        arm_im = Image.new('RGBA', (180, 64))
        ad = ImageDraw.Draw(arm_im)
        ad.rounded_rectangle((8, 12, 130, 52), radius=18, fill='#619db5', outline='#0c1727', width=3)
        ad.rounded_rectangle((118, 6, 168, 58), radius=14, fill='#ffb97c', outline='#0c1727', width=3)
        arm_im.save(folder / 'arm_chain.png')
        ax, ay = x + 110, y + 31
        ref.alpha_composite(arm_im, (ax - 90, ay - 32))
        parts.append(dict(
            name='arm_chain', role='arm', file='arm_chain.png', center=[ax / w, ay / h],
            tightCrop=True,
            rig=dict(
                type='chain', coord='canvas', gridPx=10, rigidTip=True,
                joints=[
                    dict(name='shoulder', pos=[(ax - 70) / w, ay / h], deg=2.5, cycles=1, phase=0.0),
                    dict(name='elbow', pos=[(ax - 15) / w, ay / h], deg=5.0, cycles=1, phase=-0.4),
                    dict(name='wrist', pos=[(ax + 38) / w, ay / h], deg=-3.0, cycles=1, phase=-0.8),
                ],
            ),
        ))
        ref.save(folder / 'original.png')
        def box(a, b, c, d):
            return [(x + a) / w, (y + b) / h, (x + c) / w, (y + d) / h]
        save(folder / 'character.json', dict(
            schema=3, title='Signal V3 / multi-bone automaton', fps=24, seconds=2,
            reference='original.png', background='plate.png', parts=parts,
            focus=box(-80, -110, 180, 60),
            swatches=[
                dict(name='helmet', reference=box(-30, -96, 30, -88)),
                dict(name='torso', reference=box(-38, 18, -24, 68)),
            ],
            links=[],
        ))
        return folder / 'character.json'

    piece('body', 'torso', x, y + 46, 100, 114, '#619db5', motion='float')
    piece('collar', 'neck', x, y - 15, 48, 50, '#aecde4', parent='body')
    piece('helmet', 'head', x, y - 64, 126, 90, '#ffb97c', parent='collar', anchor=[.5, .98], motion='custom',
          keys=[[0, 0, 0, 0, 1, 1], [.5, 0, 0, 9, 1, 1], [1, 0, 0, 0, 1, 1]])
    piece('arm', 'sleeve', x + 74, y + 31, 90, 40, '#619db5', parent='body', anchor=[.12, .5], motion='arm', blend=[[.08, .5], [.63, .5]])
    piece('mitt', 'hand', x + 122, y + 31, 40, 52, '#ffb97c', parent='arm', anchor=[.1, .5])
    piece('stick', 'prop', x + 133, y - 6, 12, 80, '#f9ecd5', parent='mitt')
    for pose, colour, interval in [('cool', '#77fddd', [0, .5]), ('warm', '#ff8877', [.5, 1])]:
        piece(pose, 'prop', x + 133, y - 45, 34, 34, colour, parent='stick', group='light', pose=pose, show=[interval])
    ref.save(folder / 'original.png')
    def box(a, b, c, d):
        return [(x + a) / w, (y + b) / h, (x + c) / w, (y + d) / h]
    save(folder / 'character.json', dict(
        schema=2, title='Signal / paper automaton', fps=24, seconds=2,
        reference='original.png', background='plate.png', parts=parts, focus=box(-80, -122, 80, 34),
        swatches=[
            dict(name='helmet', reference=box(-30, -106, 30, -98)),
            dict(name='torso', reference=box(-38, 18, -24, 68)),
        ],
        links=[dict(a='mitt', uv=[.775, .5], b='stick', target=[.5, .9625], tolerance=.2)],
    ))
    return folder / 'character.json'
