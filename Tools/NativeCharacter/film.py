"""One native bake; second pass duplicates decoded frames, never motion-interpolates."""
import json
from fractions import Fraction
from pathlib import Path
import subprocess as sp

import numpy as np
from PIL import Image, ImageDraw, ImageFont

from art import require, save


def probe(path, fps, n, size):
    raw = sp.check_output(['ffprobe','-v','error','-select_streams','v:0','-show_entries',
            'stream=width,height,avg_frame_rate,nb_frames,duration','-of','json',str(path)],timeout=25)
    s = json.loads(raw)['streams'][0]
    require(Fraction(s['avg_frame_rate'])==fps and int(s['nb_frames'])==n and
            abs(float(s['duration'])-n/fps)<.002 and [s['width'],s['height']]==list(size),'video timing or resolution mismatch')


def decode(path, w, h, n):
    import cv2
    stream = cv2.VideoCapture(str(path))
    try:
        for i in range(n):
            ok, frame = stream.read()
            require(ok,f'video truncated at {i}')
            yield frame
        require(not stream.grab(),'extra video frames')
    finally:
        stream.release()


def title(width, slow, baseline):
    im = Image.new('RGB',(width,48),'#1e2331')
    d = ImageDraw.Draw(im)
    try: font = ImageFont.load_default(size=max(10,min(19,width//22)))
    except TypeError: font = ImageFont.load_default()
    d.text((8,24),'BASE   |   V2' if baseline else 'V2',font=font,fill='#9aeed5',anchor='lm')
    d.text((width-8,24),'0.5x' if slow else '1x',font=font,fill='#ffd791',anchor='rm')
    return np.asarray(im)[:,:,::-1]


def bake(art, folder, resources, baseline):
    import cv2
    w,h = art.size
    factor = min(1.,(1280 if baseline else 1920)/w,1440/h)
    w,h = [max(2,round(x*factor/2)*2) for x in (w,h)]
    require(min(w,h)>=64,'unsupported preview ratio')
    n,fps,seconds = art.frames,art.plan['fps'],str(art.plan['seconds'])
    source,review = folder/'native.mp4',folder/'review.mp4'
    if baseline:
        base = Path(baseline).resolve(strict=True)
        require(base.is_file() and base.suffix.lower()=='.mp4','use a local MP4 baseline')
        probe(base,fps,n,(w,h))
    cmd = [resources/'wallpaper-wgpu','bake',folder/'Character','--assets',resources/'assets','--out',source,
           '--period',seconds,'--duration',seconds,'--fps',str(fps),'--warmup','0','--no-bake-interpolate',
           '--no-loop-analyze','--size',f'{w}x{h}','--bitrate','24000']
    width = w*(2 if baseline else 1)
    sample = lambda frame: cv2.resize(frame,(64,48),interpolation=cv2.INTER_AREA)
    strip = [title(width,s,baseline) for s in (False,True)]
    signatures = []
    with (folder/'render.log').open('wb') as log:
        sp.run(cmd,stdout=log,stderr=sp.STDOUT,timeout=300,check=True)
        probe(source,fps,n,(w,h))
        encode = ['ffmpeg','-v','error','-f','rawvideo','-pix_fmt','bgr24','-s',f'{width}x{h+48}',
                  '-r',str(fps),'-i','pipe:0','-an','-c:v','libx264','-preset','veryfast','-crf','16',
                  '-threads','3','-pix_fmt','yuv420p','-movflags','+faststart',str(review)]
        with sp.Popen(encode,stdin=sp.PIPE,stderr=log) as enc:
            for speed in (1,2):
                old = decode(base,w,h,n) if baseline else None
                for frame in decode(source,w,h,n):
                    body = np.hstack((next(old),frame)) if old else frame
                    if speed==1: signatures.append(sample(body))
                    buf = np.vstack((strip[speed-1],body)).tobytes()
                    for _ in range(speed): enc.stdin.write(buf)
                if old: require(next(old,None) is None,'baseline overrun')
            enc.stdin.close()
            require(enc.wait(timeout=120)==0,'FFmpeg failed, see render.log')
    probe(review,fps,n*3,(width,h+48))
    maximum = 0
    for i,frame in enumerate(decode(review,width,h+48,n*3)):
        j = i if i<n else (i-n)//2
        maximum = max(maximum,float(cv2.absdiff(sample(frame[48:]),signatures[j]).mean()))
    require(maximum<5,'review frame correspondence failed')
    step = np.array([float(cv2.absdiff(frame,signatures[k-1]).mean()) for k,frame in enumerate(signatures)])
    require(step.max()>.005,'static bake: no measurable motion')
    save(folder/'timing.json',dict(native=n,review=n*3,fps=fps,maxReviewMAD=maximum,loopMAD=float(step[0]),
                                   maxStepMAD=float(step.max()),checkSeam=bool(step[0]>max(2,np.percentile(step,99)*2))))
    return dict(videoPath=str(source),reviewVideoPath=str(review),nativeFrames=n,reviewFrames=3*n)
