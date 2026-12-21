#!/usr/bin/env python3
"""Frames raw simulator screenshots into App Store images (1320 × 2868, the 6.9" iPhone size).

    python3 -m pip install pillow
    python3 scripts/appstore-screenshots/compose.py --raw build/appstore-shots/raw --out build/appstore-shots/final

Each slide in slides.json names a raw shot (`shot-<lang>-<name>.png`, from capture.sh), a background panel
(docs/release/screenshots/backgrounds) and per-language text. A language without text in slides.json is
skipped, so adding a language means adding its captions there and capturing with LOCIAR_SHOT_LANGS.

Fonts: Inter Display (OFL) if installed, otherwise SF Pro on macOS, otherwise DejaVu Sans; set
LOCIAR_SHOT_FONT_BOLD / LOCIAR_SHOT_FONT_REGULAR to font files to override.
"""
import argparse
import json
import os
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
W, H = 1320, 2868
MINT = (56, 224, 184)
WHITE = (255, 255, 255)
SECONDARY = (196, 200, 208)  # ~74% white on the night background (brand/README.md)

BOLD_CANDIDATES = [
    '/usr/share/fonts/opentype/inter/InterDisplay-Bold.otf',
    '/Library/Fonts/InterDisplay-Bold.otf',
    os.path.expanduser('~/Library/Fonts/InterDisplay-Bold.otf'),
    '/System/Library/Fonts/SFNS.ttf',
    '/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf',
]
REGULAR_CANDIDATES = [
    '/usr/share/fonts/opentype/inter/InterDisplay-Medium.otf',
    '/Library/Fonts/InterDisplay-Medium.otf',
    os.path.expanduser('~/Library/Fonts/InterDisplay-Medium.otf'),
    '/System/Library/Fonts/SFNS.ttf',
    '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf',
]


def font_path(env, candidates):
    chosen = os.environ.get(env)
    if chosen:
        if not chosen.lower().endswith(('.ttf', '.otf', '.ttc')) or not Path(chosen).is_file():
            raise SystemExit(f'{env} must name a .ttf, .otf or .ttc font file.')
        return chosen
    for candidate in candidates:
        if Path(candidate).exists():
            return candidate
    raise SystemExit(f'No font found; set {env}.')


def load_font(path, size, weight):
    font = ImageFont.truetype(path, size)
    if path.endswith('SFNS.ttf'):  # variable SF Pro
        try:
            font.set_variation_by_axes([weight])
        except OSError:
            pass
    return font


def rounded_mask(size, radius):
    scale = 4
    mask = Image.new('L', (size[0] * scale, size[1] * scale), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, size[0] * scale - 1, size[1] * scale - 1),
                                           radius=radius * scale, fill=255)
    return mask.resize(size, Image.LANCZOS)


def phone(shot, width):
    """The screenshot inside a dark titanium iPhone frame. Returns an RGBA image."""
    scale = width / shot.width
    screen = shot.convert('RGB').resize((width, round(shot.height * scale)), Image.LANCZOS)
    screen_radius = round(165 * scale)
    border, rim = round(22 * scale * 1.25), round(5 * scale * 1.25)
    outer = (screen.width + 2 * border, screen.height + 2 * border)
    body = Image.new('RGBA', outer, (0, 0, 0, 0))
    # Titanium rim, then black bezel, then the screen.
    rim_layer = Image.new('RGBA', outer, (0, 0, 0, 0))
    grad = Image.linear_gradient('L').rotate(-35, expand=True).resize(outer)
    metal = Image.merge('RGBA', (
        grad.point(lambda v: 58 + v * 60 // 255),
        grad.point(lambda v: 62 + v * 62 // 255),
        grad.point(lambda v: 70 + v * 66 // 255),
        Image.new('L', outer, 255)))
    rim_layer.paste(metal, (0, 0), rounded_mask(outer, screen_radius + border))
    body = Image.alpha_composite(body, rim_layer)
    inner = (outer[0] - 2 * rim, outer[1] - 2 * rim)
    bezel = Image.new('RGBA', inner, (6, 7, 10, 255))
    body.paste(bezel, (rim, rim), rounded_mask(inner, screen_radius + border - rim))
    body.paste(screen, (border, border), rounded_mask(screen.size, screen_radius))
    # Faint glass highlight on the rim edge.
    edge = ImageDraw.Draw(body)
    edge.rounded_rectangle((1, 1, outer[0] - 2, outer[1] - 2), radius=screen_radius + border,
                           outline=(255, 255, 255, 40), width=2)
    return body


def shadowed(layer, blur, opacity, tint=(0, 0, 0)):
    alpha = layer.getchannel('A').point(lambda v: v * opacity // 255)
    pad = blur * 3
    shadow = Image.new('RGBA', (layer.width + 2 * pad, layer.height + 2 * pad), tint + (0,))
    a = Image.new('L', shadow.size, 0)
    a.paste(alpha, (pad, pad))
    shadow.putalpha(a.filter(ImageFilter.GaussianBlur(blur)))
    return shadow, pad


def wrap(draw, text, font, max_width):
    lines = []
    for paragraph in text.split('\n'):
        words, line = paragraph.split(), ''
        for word in words:
            trial = f'{line} {word}'.strip()
            if draw.textlength(trial, font=font) <= max_width or not line:
                line = trial
            else:
                lines.append(line)
                line = word
        lines.append(line)
    return lines


def balanced(draw, text, font, max_width):
    """Wrap, then narrow the measure while the line count holds, so no line is left with one word."""
    lines = wrap(draw, text, font, max_width)
    width = max_width
    while width > max_width * 0.55:
        trial = wrap(draw, text, font, width - 20)
        if len(trial) != len(lines):
            break
        lines, width = trial, width - 20
    return lines


def fit_title(draw, text, path, max_width, size, min_size, max_lines):
    while size >= min_size:
        font = load_font(path, size, 700)
        lines = balanced(draw, text, font, max_width)
        if len(lines) <= max_lines and all(draw.textlength(l, font=font) <= max_width for l in lines):
            return font, lines
        size -= 4
    font = load_font(path, min_size, 700)
    return font, wrap(draw, text, font, max_width)


def callout(raw_dir, lang, spec):
    """A card cropped from a real screenshot, enlarged and floated over the device."""
    stem = raw_dir / lang / f"shot-{lang}-{spec['shot']}"
    source = next((p for p in (stem.with_suffix('.png'), stem.with_suffix('.jpg')) if p.exists()), None)
    if source is None:
        return None
    card = Image.open(source).convert('RGB').crop(tuple(spec['box']))
    scale = spec['width'] / card.width
    card = card.resize((spec['width'], round(card.height * scale)), Image.LANCZOS)
    radius = round(spec.get('radius', 60) * scale)
    layer = Image.new('RGBA', card.size, (0, 0, 0, 0))
    layer.paste(card, (0, 0), rounded_mask(card.size, radius))
    ImageDraw.Draw(layer).rounded_rectangle((1, 1, card.width - 2, card.height - 2), radius=radius,
                                            outline=MINT + (150,), width=3)
    return layer


def compose(slide, copy, shot_path, out_path, bold, regular, layout, raw_dir=None, lang=None):
    canvas = Image.open(ROOT / 'docs/release/screenshots/backgrounds' / slide['background']).convert('RGBA')
    canvas = canvas.resize((W, H), Image.LANCZOS)
    # Darken the headline zone a touch so text keeps contrast on every panel.
    veil = Image.new('RGBA', (W, H), (0, 0, 0, 0))
    vd = ImageDraw.Draw(veil)
    for y in range(0, 1000):
        vd.line([(0, y), (W, y)], fill=(4, 6, 14, int(120 * (1 - y / 1000))))
    canvas = Image.alpha_composite(canvas, veil)
    draw = ImageDraw.Draw(canvas)
    margin = 104
    y = layout['text_top']
    if slide.get('wordmark'):
        # Logomark + "LociDrop" (brand/wordmark-*.png still spell the old LociAR name).
        mark = Image.open(ROOT / 'brand/logomark.png').convert('RGBA')
        mark = mark.resize((96, 96), Image.LANCZOS)
        nf = load_font(bold, 68, 700)
        loci, drop = 'Loci', 'Drop'
        text_w = draw.textlength(loci, font=nf) + draw.textlength(drop, font=nf)
        x = (W - (mark.width + 18 + text_w)) / 2
        canvas.alpha_composite(mark, (round(x), y))
        tx = x + mark.width + 18
        draw.text((tx, y + 48), loci, font=nf, fill=WHITE, anchor='lm')
        draw.text((tx + draw.textlength(loci, font=nf), y + 48), drop, font=nf, fill=MINT, anchor='lm')
        y += mark.height + 60
    eyebrow = copy.get('eyebrow')
    if eyebrow:
        ef = load_font(bold, 40, 700)
        text = eyebrow.upper()
        tracking = 6
        total = sum(draw.textlength(c, font=ef) for c in text) + tracking * (len(text) - 1)
        x = (W - total) / 2
        for ch in text:
            draw.text((x, y), ch, font=ef, fill=MINT)
            x += draw.textlength(ch, font=ef) + tracking
        y += 40 + 40
    tf, lines = fit_title(draw, copy['title'], bold, W - 2 * margin, layout['title_size'], 84, 3)
    line_h = round(tf.size * 1.08)
    for line in lines:
        draw.text((W / 2, y), line, font=tf, fill=WHITE, anchor='ma')
        y += line_h
    if copy.get('subtitle'):
        y += 30
        sf = load_font(regular, 50, 500)
        for line in balanced(draw, copy['subtitle'], sf, W - 2 * margin - 40):
            draw.text((W / 2, y), line, font=sf, fill=SECONDARY, anchor='ma')
            y += 66
    shot = Image.open(shot_path)
    device = phone(shot, layout['phone_width'])
    top = max(y + 70, layout['phone_top'])
    x = (W - device.width) // 2
    glow, pad = shadowed(device, 90, 110, MINT)
    canvas.alpha_composite(glow, (x - pad, top - pad + 60))
    shadow, pad = shadowed(device, 40, 200)
    canvas.alpha_composite(shadow, (x - pad, top - pad + 30))
    canvas.alpha_composite(device, (x, top))
    spec = slide.get('callout')
    card = callout(raw_dir, lang, spec) if spec and raw_dir else None
    if card is not None:
        cx = (W - card.width) // 2 + spec.get('dx', 0)
        cy = spec['y']
        shadow, pad = shadowed(card, 50, 230)
        canvas.alpha_composite(shadow, (cx - pad, cy - pad + 36))
        canvas.alpha_composite(card, (cx, cy))
    out_path.parent.mkdir(parents=True, exist_ok=True)
    canvas.convert('RGB').save(out_path, 'PNG', optimize=True)


def inside(arg, base):
    """Only paths under `base` are read or written."""
    path = os.path.realpath(arg)
    root = os.path.realpath(base)
    if not path.startswith(root + os.sep):
        raise SystemExit(f'{arg}: use a path inside {root}')
    return Path(path)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--raw', default='build/appstore-shots/raw', type=Path)
    parser.add_argument('--out', default='build/appstore-shots/final', type=Path)
    parser.add_argument('--slides', default=HERE / 'slides.json', type=Path)
    parser.add_argument('--langs', nargs='*')
    args = parser.parse_args()
    args.raw, args.out = inside(args.raw, ROOT), inside(args.out, ROOT)
    config = json.loads(inside(args.slides, HERE).read_text())
    bold = font_path('LOCIAR_SHOT_FONT_BOLD', BOLD_CANDIDATES)
    regular = font_path('LOCIAR_SHOT_FONT_REGULAR', REGULAR_CANDIDATES)
    langs = args.langs or sorted({lang for slide in config['slides'] for lang in slide['text']})
    for lang in langs:
        for index, slide in enumerate(config['slides'], 1):
            copy = slide['text'].get(lang)
            stem = args.raw / lang / f"shot-{lang}-{slide['shot']}"
            shot = next((p for p in (stem.with_suffix('.png'), stem.with_suffix('.jpg')) if p.exists()), stem.with_suffix('.png'))
            if not copy:
                continue
            if not shot.exists():
                print(f'skip {lang} {slide["id"]}: {shot} missing')
                continue
            out = args.out / lang / f"{index:02d}-{slide['id']}.png"
            compose(slide, copy, shot, out, bold, regular, config['layout'], args.raw, lang)
            print(out)


if __name__ == '__main__':
    main()
