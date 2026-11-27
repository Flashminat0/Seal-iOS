"""Python side of Seal. Swift calls these functions with one JSON string and gets JSON back.

Every public function takes a JSON string and returns a JSON string, and never raises:
errors come back as {"error": "..."} so the Swift side has one shape to handle.
"""
from __future__ import annotations

import json
import os
import sys
import threading
import traceback

_state = {'ready': False}
_jobs: dict[str, dict] = {}
_jobs_lock = threading.Lock()

YOUTUBE_HEIGHTS = (360, 480, 720, 1080)


class Cancelled(Exception):
    pass


def _api(fn):
    def wrapper(arg: str) -> str:
        try:
            result = fn(json.loads(arg) if arg else {})
        except Cancelled:
            result = {'error': 'Cancelled', 'cancelled': True}
        except Exception as e:  # noqa: BLE001
            result = {'error': _clean_error(e), 'trace': traceback.format_exc()[-4000:]}
        return json.dumps(result)
    wrapper.__name__ = fn.__name__
    return wrapper


def _clean_error(e: Exception) -> str:
    msg = str(e) or e.__class__.__name__
    # yt-dlp prefixes messages with terminal colour codes and "ERROR: "
    for prefix in ('\x1b[0;31mERROR:\x1b[0m ', 'ERROR: '):
        if msg.startswith(prefix):
            msg = msg[len(prefix):]
    return msg


@_api
def setup(args):
    """args: ytdlp_path (built in), update_path (downloaded by the updater, optional),
    app_path, cache_dir, cert_file.

    Uses the downloaded yt-dlp when it is newer than the built-in one and imports cleanly;
    otherwise the built-in one. Reports which it used."""
    if args.get('cert_file'):
        os.environ['SSL_CERT_FILE'] = args['cert_file']
    app = args.get('app_path')
    if app and app not in sys.path:
        sys.path.insert(0, app)
    _state['cache_dir'] = args.get('cache_dir')
    builtin, update = args.get('ytdlp_path'), args.get('update_path')
    _state['builtin_path'] = builtin
    result = {'python_version': sys.version.split()[0], 'platform': sys.platform,
              'builtin_version': _zip_version(builtin)}
    if update and os.path.exists(update):
        if _version_key(_zip_version(update)) > _version_key(result['builtin_version']):
            try:
                result['ytdlp_version'] = _load_ytdlp(update)
                result['using_update'] = True
                return result
            except Exception as e:  # noqa: BLE001
                result['update_error'] = _clean_error(e)
        else:
            result['update_stale'] = True       # the app now ships this version or newer
    result['ytdlp_version'] = _load_ytdlp(builtin)
    result['using_update'] = False
    return result


@_api
def reload_ytdlp(args):
    """args: path. Swaps the running yt-dlp for the one at path, without restarting.
    If the new one doesn't import, the previous one is loaded again and the error raised."""
    with _jobs_lock:
        if any(j.get('state') == 'downloading' for j in _jobs.values()):
            raise RuntimeError('Wait for the download to finish, then update yt-dlp.')
    previous = _state.get('ytdlp_path')
    try:
        return {'ytdlp_version': _load_ytdlp(args['path'])}
    except Exception:
        if previous:
            _load_ytdlp(previous)
        raise


@_api
def zip_version(args):
    """args: path. The yt-dlp version inside a zipapp, without importing it."""
    return {'version': _zip_version(args['path'])}


def _zip_version(path):
    import re
    import zipfile
    try:
        with zipfile.ZipFile(path) as z:
            text = z.read('yt_dlp/version.py').decode('utf-8', 'replace')
    except Exception:  # noqa: BLE001
        return None
    m = re.search(r"^__version__\s*=\s*['\"]([^'\"]+)['\"]", text, re.M)
    return m.group(1) if m else None


def _version_key(v):
    try:
        return tuple(int(x) for x in (v or '').split('.'))
    except ValueError:
        return ()


def _load_ytdlp(path):
    """Imports yt-dlp from the zipapp at path, replacing any yt-dlp already loaded,
    and re-adds Seal's pieces (the JavaScriptCore solver and the Instagram capture)."""
    import importlib
    old = _state.get('ytdlp_path')
    for name in [m for m in sys.modules if m == 'yt_dlp' or m.startswith('yt_dlp.')
                 or m == 'yt_dlp_ejs' or m.startswith('yt_dlp_ejs.') or m == 'seal_jsc']:
        del sys.modules[name]
    for p in (old, path):
        while p and p in sys.path:
            sys.path.remove(p)
        if p:
            sys.path_importer_cache.pop(p, None)
    try:
        import zipimport
        zipimport._zip_directory_cache.pop(path, None)  # noqa: SLF001
    except Exception:  # noqa: BLE001
        pass
    sys.path.insert(0, path)
    importlib.invalidate_caches()
    _state['ytdlp_path'] = path
    import yt_dlp  # noqa: F401
    import yt_dlp.version
    import seal_jsc  # noqa: F401  registers the JavaScriptCore challenge solver
    _install_instagram_capture()
    _state['ready'] = True
    return yt_dlp.version.__version__


class _Log:
    def debug(self, msg):
        pass

    def info(self, msg):
        pass

    def warning(self, msg):
        _state.setdefault('log', []).append(str(msg)[:300])

    def error(self, msg):
        _state.setdefault('log', []).append(str(msg)[:300])


def _base_opts():
    return {
        'logger': _Log(),
        'quiet': True,
        'no_warnings': True,
        'noprogress': True,
        'js_runtimes': {},          # only our JavaScriptCore provider; iOS can't run deno/node
        'cachedir': _state.get('cache_dir') or False,
        'socket_timeout': 20,
        'retries': 3,
    }


def _ydl(extra=None):
    import yt_dlp
    opts = _base_opts()
    if extra:
        opts.update(extra)
    ydl = yt_dlp.YoutubeDL(opts)
    _add_cookies(ydl)
    return ydl


# MARK: Instagram sign-in

@_api
def set_cookies(args):
    """args: cookies = [{name, value, domain, path, secure, expires}] from Seal's Instagram sign-in.
    An empty list signs out."""
    _state['cookies'] = [c for c in (args.get('cookies') or []) if c.get('name') and c.get('domain')]
    return {'ok': True, 'count': len(_state['cookies'])}


def _add_cookies(ydl):
    import http.cookiejar
    for c in _state.get('cookies') or []:
        domain = c['domain']
        ydl.cookiejar.set_cookie(http.cookiejar.Cookie(
            version=0, name=c['name'], value=c.get('value', ''), port=None, port_specified=False,
            domain=domain, domain_specified=True, domain_initial_dot=domain.startswith('.'),
            path=c.get('path') or '/', path_specified=True, secure=bool(c.get('secure', True)),
            expires=int(c['expires']) if c.get('expires') else None, discard=False,
            comment=None, comment_url=None, rest={}))


_capture = threading.local()


def _install_instagram_capture():
    """Keep the raw post yt-dlp's Instagram extractor reads. yt-dlp only keeps the videos;
    Seal also wants the photos and the song."""
    from yt_dlp.extractor import instagram
    if getattr(instagram.InstagramIE, '_seal_capture', False):
        return
    original = instagram.InstagramIE._extract_product

    def extract_product(self, product_info, *a, **kw):
        _capture.product = product_info[0] if isinstance(product_info, list) else product_info
        return original(self, product_info, *a, **kw)

    instagram.InstagramIE._extract_product = extract_product
    instagram.InstagramIE._seal_capture = True


def _signed_in():
    return any(c.get('name') == 'sessionid' and c.get('value') for c in _state.get('cookies') or [])


def _ms(v):
    try:
        return float(v) / 1000.0 if v is not None else None
    except (TypeError, ValueError):
        return None


def _find_key(obj, keys, depth=0):
    """First value for any of `keys`, searching nested dicts and lists."""
    if depth > 6:
        return None
    if isinstance(obj, dict):
        for k in keys:
            if obj.get(k) is not None:
                return obj[k]
        for v in obj.values():
            found = _find_key(v, keys, depth + 1)
            if found is not None:
                return found
    elif isinstance(obj, list):
        for v in obj[:20]:
            found = _find_key(v, keys, depth + 1)
            if found is not None:
                return found
    return None


def _song(product):
    """The song a photo post plays: its file, and which part of it the post uses."""
    music = product.get('music_metadata') or {}
    info = music.get('music_info') or {}
    asset = info.get('music_asset_info') or {}
    original = music.get('original_sound_info') or {}
    url = (asset.get('progressive_download_url') or asset.get('fast_start_progressive_download_url')
           or original.get('progressive_download_url'))
    if not url:
        url = _find_key(product.get('clips_metadata') or {}, ('progressive_download_url',))
    if not url:
        return None
    start = _ms(_find_key(music, ('audio_asset_start_time_in_ms', 'start_time_in_ms')))
    length = _ms(_find_key(music, ('overlap_duration_in_ms', 'snippet_duration_in_ms')))
    full = _ms(asset.get('duration_in_ms') or original.get('duration_in_ms'))
    return {
        'url': url,
        'title': asset.get('title') or original.get('original_audio_title'),
        'artist': asset.get('display_artist') or (original.get('ig_artist') or {}).get('username'),
        'start': start or 0.0,
        'length': length,
        'duration': full,
    }


def _music_debug(product):
    """One line for the device log: is Seal signed in, and what song part did the post give."""
    song = _song(product)
    return json.dumps({
        'signed_in': _signed_in(),
        'song': song and {k: song[k] for k in ('title', 'artist', 'start', 'length', 'duration')},
        'warnings': _state.pop('log', [])[-3:],
    })


def _best_image(item):
    cands = [c for c in ((item.get('image_versions2') or {}).get('candidates') or []) if c.get('url')]
    if not cands:
        return None
    # Sizes are sometimes missing; the first candidate is the full-size one.
    best = max(cands, key=lambda c: (c.get('width') or 0) * (c.get('height') or 0)) \
        if any(c.get('width') for c in cands) else cands[0]
    return {'url': best['url'],
            'width': best.get('width') or item.get('original_width'),
            'height': best.get('height') or item.get('original_height')}


def _photo_post(product):
    """Photos (and any videos) of an Instagram post, in order, plus its song.
    None when the post has no photos (a reel or an all-video carousel)."""
    items = product.get('carousel_media') or [product]
    out = []
    for it in items:
        videos = [v for v in (it.get('video_versions') or []) if v.get('url')]
        if videos:
            v = max(videos, key=lambda v: (v.get('width') or 0) * (v.get('height') or 0))
            out.append({'kind': 'video', 'url': v['url'], 'width': v.get('width'), 'height': v.get('height'),
                        'duration': it.get('video_duration')})
        else:
            img = _best_image(it)
            if img:
                out.append({'kind': 'photo', **img})
    if not any(i['kind'] == 'photo' for i in out):
        return None
    return {'items': out, 'song': _song(product), 'signed_in': _signed_in(), 'music_debug': _music_debug(product)}


def _size(f):
    return f.get('filesize') or f.get('filesize_approx') or 0


def _audio_tracks(formats):
    """M4A audio grouped by track (a dubbed video has one per language), best file of each.
    The original track comes first. Returns [] for a video with only one track."""
    audio = [f for f in formats
             if f.get('ext') == 'm4a' and f.get('vcodec') == 'none'
             and f.get('protocol') == 'https' and '-drc' not in str(f.get('format_id'))]
    groups = {}
    for f in audio:
        groups.setdefault(f.get('language') or '', []).append(f)
    tracks = []
    for key, fs in groups.items():
        fs.sort(key=lambda f: (str(f.get('format_id')).split('-')[0] == '140', f.get('abr') or 0), reverse=True)
        best = fs[0]
        # format_note looks like "German (DE), medium" or "English (US) original (default), medium".
        note = (best.get('format_note') or '').split(',')[0].strip() if key else ''
        low = note.lower()
        if 'original' in low or (best.get('language_preference') or 0) >= 10:
            kind = 'original'
        elif 'dubbed-auto' in low:
            kind = 'auto'
        elif 'dubbed' in low:
            kind = 'dubbed'
        else:
            kind = None
        name = note
        for word in (' original', ' (default)', ' dubbed-auto', ' dubbed', ' descriptive'):
            name = name.replace(word, '')
        tracks.append({'id': key, 'label': name.strip() or key or 'Audio', 'kind': kind,
                       'language': best.get('language'), 'format_id': best['format_id'],
                       'abr': best.get('abr'), 'size': _size(best),
                       '_pref': best.get('language_preference') or 0})
    if any(t['kind'] == 'original' for t in tracks):
        for t in tracks:
            t['kind'] = t['kind'] or 'dubbed'
    tracks.sort(key=lambda t: (t['kind'] != 'original', -t['_pref'], t['label']))
    for t in tracks:
        del t['_pref']
    return tracks


def _youtube_choices(info):
    formats = info.get('formats') or []
    tracks = _audio_tracks(formats)
    # The original track (or the only one) goes with every video choice by default.
    best_audio = next((f for f in formats if tracks and f.get('format_id') == tracks[0]['format_id']), None)

    videos = []
    for h in YOUTUBE_HEIGHTS:
        cands = [f for f in formats
                 if f.get('height') == h and str(f.get('vcodec', '')).startswith('avc1')
                 and f.get('acodec') == 'none' and f.get('protocol') == 'https']
        if not cands:
            continue
        cands.sort(key=lambda f: (f.get('fps') or 0, f.get('tbr') or 0), reverse=True)
        v = cands[0]
        videos.append({
            'label': f'{h}p',
            'height': h,
            'fps': v.get('fps'),
            'format_ids': [v['format_id']] + ([best_audio['format_id']] if best_audio else []),
            'size': _size(v) + (_size(best_audio) if best_audio else 0),
        })
    audio_choice = None
    if best_audio:
        audio_choice = {
            'label': 'Best audio · M4A',
            'abr': best_audio.get('abr'),
            'format_ids': [best_audio['format_id']],
            'size': _size(best_audio),
        }
    return videos, audio_choice, (tracks if len(tracks) > 1 else [])


@_api
def info(args):
    """args: url → title, duration, thumbnail, chapters, site, choices"""
    _capture.product = None
    # Photo posts have no video formats; let them through so Seal can read the photos.
    with _ydl({'skip_download': True, 'ignore_no_formats_error': True}) as ydl:
        data = ydl.extract_info(args['url'], download=False)
        data = ydl.sanitize_info(data)
    product = getattr(_capture, 'product', None)

    entries = data.get('entries')
    if entries:  # e.g. an Instagram post with several items
        items = [e for e in entries if e]
    else:
        items = [data]

    site = (data.get('extractor_key') or data.get('extractor') or '').lower()
    result = {
        'id': data.get('id'),
        'site': 'youtube' if site.startswith('youtube') else 'instagram' if site.startswith('instagram') else site,
        'title': data.get('title') or data.get('id'),
        'uploader': data.get('uploader') or data.get('channel'),
        'duration': data.get('duration'),
        'thumbnail': data.get('thumbnail'),
        'chapters': [
            {'title': c.get('title'), 'start': c.get('start_time'), 'end': c.get('end_time')}
            for c in (data.get('chapters') or [])
        ],
        'webpage_url': data.get('webpage_url') or args['url'],
        'item_count': len(items),
    }
    if result['site'] == 'instagram':
        # yt-dlp titles reels "Video by <handle>"; the caption's first line says more.
        handle = data.get('channel') or data.get('uploader_id') or data.get('uploader')
        caption = (data.get('description') or '').strip().splitlines()
        first = caption[0].strip() if caption else ''
        post = _photo_post(product) if isinstance(product, dict) else None
        if first:
            result['title'] = first if len(first) <= 90 else first[:89].rstrip() + '…'
        elif handle:
            result['title'] = f'{"Post" if post else "Reel"} by @{handle}'
        if handle:
            result['uploader'] = f'@{handle}'
        if post:
            result['photo_post'] = post
            result['duration'] = None
            first_photo = next(i for i in post['items'] if i['kind'] == 'photo')
            result['thumbnail'] = result.get('thumbnail') or first_photo['url']
    elif not (data.get('formats') or data.get('url') or entries):
        raise Exception('There is no video at this link.')
    if result['site'] == 'youtube':
        videos, audio, tracks = _youtube_choices(data)
        result['videos'] = videos
        result['audio'] = audio
        result['audio_tracks'] = tracks
    return result


def _fix_fragmented_mp4(path: str) -> bool:
    """Zero the declared durations in a fragmented MP4's moov box.

    YouTube's DASH files are fragmented MP4s whose mvhd/tkhd/mdhd still carry the full
    duration. AVFoundation adds that to the fragments' own timing and plays the file at
    half speed (a 10:35 video reads as 21:09). Fragmented files normally declare 0 here,
    which AVFoundation handles correctly. Only touches header bytes; returns True if patched.
    """
    import struct
    with open(path, 'r+b') as f:
        f.seek(0, 2)
        file_end = f.tell()
        f.seek(0)
        moov = None
        fragmented = False
        off = 0
        while off + 8 <= file_end:
            f.seek(off)
            size, typ = struct.unpack('>I4s', f.read(8))
            hdr = 8
            if size == 1:
                size = struct.unpack('>Q', f.read(8))[0]
                hdr = 16
            elif size == 0:
                size = file_end - off
            if size < hdr:
                break
            if typ == b'moov':
                moov = (off, size, hdr)
            elif typ == b'moof':
                fragmented = True
                break
            off += size
        if not (moov and fragmented):
            return False
        m_off, m_size, m_hdr = moov
        f.seek(m_off)
        data = bytearray(f.read(m_size))

    def walk(start, end):
        pos = start
        while pos + 8 <= end:
            size, typ = struct.unpack('>I4s', data[pos:pos + 8])
            if size < 8 or pos + size > end:
                return
            body = pos + 8
            version = data[body]
            if typ in (b'mvhd', b'mdhd'):
                # v0: ver/flags(4) ctime(4) mtime(4) timescale(4) duration(4)
                # v1: ver/flags(4) ctime(8) mtime(8) timescale(4) duration(8)
                if version == 0:
                    data[body + 16:body + 20] = b'\0' * 4
                else:
                    data[body + 24:body + 32] = b'\0' * 8
            elif typ == b'tkhd':
                # v0: ver/flags(4) ctime(4) mtime(4) track_id(4) reserved(4) duration(4)
                # v1: ver/flags(4) ctime(8) mtime(8) track_id(4) reserved(4) duration(8)
                if version == 0:
                    data[body + 20:body + 24] = b'\0' * 4
                else:
                    data[body + 28:body + 36] = b'\0' * 8
            elif typ in (b'trak', b'mdia'):
                walk(body, pos + size)
            pos += size

    walk(m_hdr, m_size)
    with open(path, 'r+b') as f:
        f.seek(m_off)
        f.write(data)
    return True


def _progress_hook(job_id, part_index, part_count):
    def hook(d):
        with _jobs_lock:
            job = _jobs.get(job_id)
            if job is None:
                return
            if job.get('cancel'):
                raise Cancelled()
            total = d.get('total_bytes') or d.get('total_bytes_estimate') or 0
            done = d.get('downloaded_bytes') or 0
            frac = (done / total) if total else 0.0
            if d.get('status') == 'finished':
                frac = 1.0
            job.update({
                'part': part_index + 1,
                'parts': part_count,
                'downloaded': done,
                'total': total,
                'speed': d.get('speed') or 0,
                'eta': d.get('eta'),
                'fraction': (part_index + frac) / part_count,
            })
    return hook


@_api
def download(args):
    """args: job, url, format_ids (list; downloaded separately, not merged), outdir

    Returns files: [{format_id, path}] in the same order as format_ids.
    For an Instagram/source download pass format_ids = ["best"].
    """
    job_id = args['job']
    outdir = args['outdir']
    format_ids = args.get('format_ids') or ['best']
    os.makedirs(outdir, exist_ok=True)
    with _jobs_lock:
        _jobs[job_id] = {'fraction': 0.0, 'state': 'downloading'}
    files = []
    try:
        for i, fid in enumerate(format_ids):
            safe_fid = fid.replace('/', '_').replace('+', '_')
            opts = {
                'format': fid,
                'outtmpl': os.path.join(outdir, f'{job_id}.{safe_fid}.%(autonumber)s.%(ext)s'),
                'progress_hooks': [_progress_hook(job_id, i, len(format_ids))],
                'overwrites': True,
                'continuedl': False,
            }
            with _ydl(opts) as ydl:
                data = ydl.extract_info(args['url'], download=True)
                data = ydl.sanitize_info(data)
            entries = [e for e in (data.get('entries') or [data]) if e]
            for e in entries:
                for rd in (e.get('requested_downloads') or []):
                    path = rd.get('filepath') or rd.get('filename')
                    if path and os.path.exists(path):
                        patched = False
                        if str(rd.get('ext')).lower() in ('mp4', 'm4a', 'mov', 'm4v'):
                            try:
                                patched = _fix_fragmented_mp4(path)
                            except Exception:  # noqa: BLE001  a header fix must never fail the download
                                patched = False
                        files.append({'format_id': fid, 'path': path, 'ext': rd.get('ext'), 'header_fixed': patched})
        with _jobs_lock:
            _jobs[job_id].update({'state': 'done', 'fraction': 1.0})
        return {'files': files}
    except BaseException:
        with _jobs_lock:
            job = _jobs.get(job_id) or {}
            job['state'] = 'failed'
            cancelled = bool(job.get('cancel'))
        if cancelled:  # yt-dlp may wrap our Cancelled in a DownloadError
            raise Cancelled()
        raise


@_api
def fetch(args):
    """args: job, outdir, items = [{url, name}] → files: [path] in the same order.

    Downloads files by their direct links (an Instagram post's photos, videos and song),
    with the same sign-in and progress reporting as `download`."""
    from yt_dlp.networking import Request
    job_id = args['job']
    outdir = args['outdir']
    items = args.get('items') or []
    os.makedirs(outdir, exist_ok=True)
    with _jobs_lock:
        _jobs[job_id] = {'fraction': 0.0, 'state': 'downloading'}
    files = []
    started = __import__('time').monotonic()
    done_bytes = 0
    try:
        with _ydl() as ydl:
            for i, item in enumerate(items):
                path = os.path.join(outdir, item['name'])
                resp = ydl.urlopen(Request(item['url'], headers={'Referer': 'https://www.instagram.com/'}))
                total = int(resp.headers.get('Content-Length') or 0)
                got = 0
                with open(path, 'wb') as f:
                    while True:
                        chunk = resp.read(256 * 1024)
                        if not chunk:
                            break
                        f.write(chunk)
                        got += len(chunk)
                        with _jobs_lock:
                            job = _jobs[job_id]
                            if job.get('cancel'):
                                raise Cancelled()
                            elapsed = max(0.001, __import__('time').monotonic() - started)
                            part = (got / total) if total else 0.0
                            job.update({'part': i + 1, 'parts': len(items), 'downloaded': done_bytes + got,
                                        'speed': (done_bytes + got) / elapsed,
                                        'fraction': (i + min(part, 1.0)) / max(1, len(items))})
                done_bytes += got
                files.append(path)
        with _jobs_lock:
            _jobs[job_id].update({'state': 'done', 'fraction': 1.0})
        return {'files': files}
    except BaseException:
        with _jobs_lock:
            job = _jobs.get(job_id) or {}
            job['state'] = 'failed'
            cancelled = bool(job.get('cancel'))
        if cancelled:
            raise Cancelled()
        raise


@_api
def progress(args):
    with _jobs_lock:
        return dict(_jobs.get(args['job']) or {'state': 'unknown'})


@_api
def cancel(args):
    with _jobs_lock:
        if args['job'] in _jobs:
            _jobs[args['job']]['cancel'] = True
    return {'ok': True}


@_api
def forget(args):
    with _jobs_lock:
        _jobs.pop(args['job'], None)
    return {'ok': True}
