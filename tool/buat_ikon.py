"""Buat ikon peluncur Android dari wordmark di assets/brand/.

Ikon memakai wordmark AFASkin apa adanya, sama persis dengan yang tampil di
dalam aplikasi: tujuh bentuk, huruf A dan F bergaris sage, lalu "Skin" bergaris
ink. Tidak ada bentuk yang digambar ulang dan tidak ada yang ditambahkan.

Karena wordmark berasio 388:84, ikon diisi penuh selebar kanvas dan hurufnya
dipusatkan tegak. Pada ikon 48dp hasilnya tetap terbaca karena stroke-nya tebal,
dan pada ukuran besar tampil utuh seperti logonya.

Rendering. Wordmark memakai kurva Bezier (perintah C), jadi tidak bisa digambar
sebagai poligon seperti pendekatan pertama. Modul ini mem-parse path sendiri:
M, L, C, Z absolut, lalu mem-flatten kurva dengan fungsi Bezier kubik. Tidak
memakai cairosvg karena di Windows modul itu menuntut pustaka cairo native yang
tidak selalu ada.

Dua varian dihasilkan dengan latar yang membuat logonya terlihat:
  terang  - latar mist #E3F0ED, wordmark biasa (sage + ink),  dipakai secara default
  gelap   - latar ink  #2B3B4B, wordmark dark (sage + putih), untuk values-night

Jalankan dari akar repo Flutter:
    python tool/buat_ikon.py
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parents[1]
BRAND = ROOT / "assets/brand"
RES = ROOT / "android/app/src/main/res"

# Warna dari palet aplikasi, sama dengan AppColors.
MIST = (0xE3, 0xF0, 0xED)
INK = (0x2B, 0x3B, 0x4B)

DENSITY = {"mdpi": 48, "hdpi": 72, "xhdpi": 96, "xxhdpi": 144, "xxxhdpi": 192}

# Berapa bagian lebar kanvas yang dipakai wordmark. Pada ikon biasa wordmark
# dibuat selebar mungkin supaya tetap terbaca di 48dp. Nilai di bawah adalah
# 0,94 dan 0,72 dikali 0,95, yaitu permintaan logo 5% lebih kecil.
LEBAR_BIASA = 0.893
# Lapisan depan ikon adaptif. Peluncur hanya menampilkan tengah 72dp dari kanvas
# 108dp, dan mask lingkaran memotong lebih ketat lagi pada diameter 66dp. Wordmark
# berasio 4,84, jadi pada isi 0,58 lebarnya 62,6dp dan sudutnya 32,0dp dari pusat.
# Keduanya masih di dalam batas dengan sisa sekitar 1,5dp. Di isi 0,684 lebar
# 73,9dp melewati kotak 72dp, dan itulah yang membuat huruf pertama dan terakhir
# terpotong di peluncur.
LEBAR_ADAPTIF = 0.58

SS = 4   # supersampling


# ---------------------------------------------------------------- parser path

def _angka(teks: str) -> list[float]:
    return [float(v) for v in re.findall(r"-?\d+\.?\d*(?:[eE][-+]?\d+)?", teks)]


def _bezier(p0, p1, p2, p3, langkah: int = 16) -> list[tuple[float, float]]:
    """Flatten satu kurva Bezier kubik jadi titik-titik garis lurus."""
    titik = []
    for i in range(1, langkah + 1):
        t = i / langkah
        u = 1 - t
        x = (u**3) * p0[0] + 3 * u * u * t * p1[0] + 3 * u * t * t * p2[0] + t**3 * p3[0]
        y = (u**3) * p0[1] + 3 * u * u * t * p1[1] + 3 * u * t * t * p2[1] + t**3 * p3[1]
        titik.append((x, y))
    return titik


def parse_d(d: str) -> list[list[tuple[float, float]]]:
    """Ubah atribut d jadi daftar sub-path berisi titik, kurva sudah di-flatten.

    Hanya menangani perintah absolut M, L, C, Z. Itu saja yang dipakai wordmark.
    """
    sub: list[list[tuple[float, float]]] = []
    kini: list[tuple[float, float]] = []
    pos = (0.0, 0.0)

    for perintah, argumen in re.findall(r"([MLCZ])\s*([-\d.,\s]*)", d):
        a = _angka(argumen)
        if perintah == "M":
            if kini:
                sub.append(kini)
            pos = (a[0], a[1])
            kini = [pos]
        elif perintah == "L":
            for i in range(0, len(a) - 1, 2):
                pos = (a[i], a[i + 1])
                kini.append(pos)
        elif perintah == "C":
            for i in range(0, len(a) - 5, 6):
                p1 = (a[i], a[i + 1])
                p2 = (a[i + 2], a[i + 3])
                p3 = (a[i + 4], a[i + 5])
                kini.extend(_bezier(pos, p1, p2, p3))
                pos = p3
        elif perintah == "Z":
            if kini:
                kini.append(kini[0])
                sub.append(kini)
                kini = []
    if kini:
        sub.append(kini)
    return sub


def baca_wordmark(path: Path) -> tuple[list[tuple[str, list[list[tuple[float, float]]]]], tuple]:
    """Kembalikan [(warna, sub-path)] dan kotak batas seluruh wordmark."""
    svg = path.read_text(encoding="utf-8")
    bentuk = []
    x0 = y0 = float("inf")
    x1 = y1 = float("-inf")

    for m in re.finditer(
        r'<path transform="matrix\(1 0 0 1 ([\d.]+) ([\d.]+)\)"\s+fill="([^"]+)"\s+d="([^"]+)"',
        svg):
        tx, ty, warna = float(m.group(1)), float(m.group(2)), m.group(3)
        sub = parse_d(m.group(4))
        # transform matrix(1 0 0 1 tx ty) hanya menggeser.
        sub = [[(x + tx, y + ty) for x, y in s] for s in sub]
        bentuk.append((warna.rstrip("/>").strip('"'), sub))
        for s in sub:
            for x, y in s:
                x0, y0 = min(x0, x), min(y0, y)
                x1, y1 = max(x1, x), max(y1, y)
    if not bentuk:
        raise SystemExit(f"tidak ada path terbaca di {path.name}")
    return bentuk, (x0, y0, x1, y1)


def hex_ke_rgb(h: str) -> tuple[int, int, int]:
    h = h.lstrip("#")
    return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16))


# ---------------------------------------------------------------- render

def render(bentuk, kotak, px: int, lebar_isi: float, latar) -> Image.Image:
    """Ikon persegi px. latar None berarti transparan."""
    besar = px * SS
    img = Image.new("RGBA", (besar, besar),
                    latar + (255,) if latar else (0, 0, 0, 0))
    gambar = ImageDraw.Draw(img)

    x0, y0, x1, y1 = kotak
    skala = besar * lebar_isi / (x1 - x0)
    lebar = (x1 - x0) * skala
    tinggi = (y1 - y0) * skala
    dx = (besar - lebar) / 2 - x0 * skala
    dy = (besar - tinggi) / 2 - y0 * skala

    for warna, sub in bentuk:
        rgb = hex_ke_rgb(warna)
        for s in sub:
            titik = [(x * skala + dx, y * skala + dy) for x, y in s]
            if len(titik) >= 3:
                gambar.polygon(titik, fill=rgb + (255,))

    return img.resize((px, px), Image.LANCZOS)


def tulis(bentuk, kotak, px: int, lebar_isi: float, latar, tujuan: Path) -> None:
    tujuan.parent.mkdir(parents=True, exist_ok=True)
    render(bentuk, kotak, px, lebar_isi, latar).save(tujuan, "PNG", optimize=True)


def main() -> int:
    terang, kotak_terang = baca_wordmark(BRAND / "afaskin_logo.svg")
    gelap, kotak_gelap = baca_wordmark(BRAND / "afaskin_logo_dark.svg")
    print(f"wordmark terang: {len(terang)} bentuk, kotak {kotak_terang}")
    print(f"wordmark gelap : {len(gelap)} bentuk, kotak {kotak_gelap}")

    # Ikon peluncur. Varian gelap ditaruh di folder berkualifikasi -night
    # supaya Android memilihnya sendiri saat tema malam aktif, dan pasangan
    # latar dengan wordmark tetap benar. Tanpa ini, latar ink bertemu wordmark
    # terang yang huruf "Skin"-nya juga ink, sehingga separuh logo hilang.
    for dens, px in DENSITY.items():
        tulis(terang, kotak_terang, px, LEBAR_BIASA, MIST,
              RES / f"mipmap-{dens}" / "ic_launcher.png")
        tulis(gelap, kotak_gelap, px, LEBAR_BIASA, INK,
              RES / f"mipmap-night-{dens}" / "ic_launcher.png")
        sisi = round(px * 108 / 48)
        tulis(terang, kotak_terang, sisi, LEBAR_ADAPTIF, None,
              RES / f"mipmap-{dens}" / "ic_launcher_foreground.png")
        tulis(gelap, kotak_gelap, sisi, LEBAR_ADAPTIF, None,
              RES / f"mipmap-night-{dens}" / "ic_launcher_foreground.png")
        print(f"  {px}x{px} ikon, {sisi}x{sisi} lapisan depan, terang dan gelap")

    # Warna latar adaptif, terang dan gelap.
    for folder, warna, nama in (("values", "#E3F0ED", "mist"), ("values-night", "#2B3B4B", "ink")):
        d = RES / folder
        d.mkdir(parents=True, exist_ok=True)
        (d / "ic_launcher_background.xml").write_text(
            '<?xml version="1.0" encoding="utf-8"?>\n'
            "<resources>\n"
            f'    <color name="ic_launcher_background">{warna}</color>\n'
            "</resources>\n",
            encoding="utf-8", newline="")
        print(f"  {folder}/ic_launcher_background.xml  {warna} ({nama})")

    # Deskriptor ikon adaptif. Satu berkas cukup, karena lapisan depan dan
    # latarnya sama-sama punya varian -night.
    anydpi = RES / "mipmap-anydpi-v26"
    anydpi.mkdir(parents=True, exist_ok=True)
    (anydpi / "ic_launcher.xml").write_text(
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n'
        '    <background android:drawable="@color/ic_launcher_background"/>\n'
        '    <foreground android:drawable="@mipmap/ic_launcher_foreground"/>\n'
        "</adaptive-icon>\n",
        encoding="utf-8", newline="")
    print("  mipmap-anydpi-v26/ic_launcher.xml")
    return 0


if __name__ == "__main__":
    sys.exit(main())
