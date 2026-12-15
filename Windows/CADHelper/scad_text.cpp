// Build 66: OpenSCAD's text() in the PC app. The iPhone draws letters with CoreText; on Windows they come from
// the fonts installed on the PC, through GDI's glyph outlines. This file stays apart from Open CASCADE's
// headers, which bring in windows.h with NONLS set and leave out the UTF-8 conversions used here.

#include "scad.h"

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#ifndef NOMINMAX
#define NOMINMAX // windows.h otherwise makes min and max macros, which break std::max
#endif
#include <windows.h>

#include <algorithm>
#include <cmath>
#include <vector>

namespace {

double fixedValue(FIXED f) { return f.value + f.fract / 65536.0; }

std::wstring wide(const std::string &s) {
    if (s.empty()) return std::wstring();
    int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
    std::wstring w(static_cast<size_t>(std::max(n, 0)), L'\0');
    if (n > 0) MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), &w[0], n);
    return w;
}

std::string lowerASCII(std::string s) {
    for (char &c : s) if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    return s;
}

} // namespace

bool scadTextOutline(const std::string &text, double size, const std::string &fontSpec, double spacing, SCADRings &rings) {
    // "Liberation Sans:style=Bold Italic": the family before the colon, the style after it.
    std::string family = fontSpec, style;
    size_t colon = fontSpec.find(':');
    if (colon != std::string::npos) {
        family = fontSpec.substr(0, colon);
        std::string rest = fontSpec.substr(colon + 1);
        size_t at = lowerASCII(rest).find("style=");
        style = lowerASCII(at == std::string::npos ? rest : rest.substr(at + 6));
    }
    while (!family.empty() && (family.back() == ' ' || family.back() == '\t')) family.pop_back();
    while (!family.empty() && (family.front() == ' ' || family.front() == '\t')) family.erase(family.begin());
    if (family.empty()) family = "Arial";

    LOGFONTW lf = {};
    lf.lfHeight = -2048;
    lf.lfWeight = style.find("bold") != std::string::npos ? FW_BOLD : FW_NORMAL;
    lf.lfItalic = (style.find("italic") != std::string::npos || style.find("oblique") != std::string::npos) ? TRUE : FALSE;
    lf.lfCharSet = DEFAULT_CHARSET;
    lf.lfOutPrecision = OUT_TT_ONLY_PRECIS;
    lf.lfQuality = ANTIALIASED_QUALITY;
    std::wstring face = wide(family);
    if (face.size() > 31) face.resize(31);
    std::copy(face.begin(), face.end(), lf.lfFaceName);

    HDC dc = CreateCompatibleDC(nullptr);
    if (!dc) return false;
    HFONT font = CreateFontIndirectW(&lf);
    if (!font) { DeleteDC(dc); return false; }
    HGDIOBJ old = SelectObject(dc, font);

    const double scale = size * 1.32 / 2048.0;
    const double gap = std::max(spacing, 0.1);
    MAT2 identity = {};
    identity.eM11.value = 1;
    identity.eM22.value = 1;
    std::wstring w = wide(text);
    double pen = 0;
    std::vector<char> buffer;
    for (wchar_t ch : w) {
        if (ch >= 0xD800 && ch <= 0xDFFF) continue; // letters outside the basic plane are left out
        GLYPHMETRICS gm = {};
        DWORD need = GetGlyphOutlineW(dc, ch, GGO_NATIVE | GGO_UNHINTED, &gm, 0, nullptr, &identity);
        if (need != GDI_ERROR && need > 0) {
            buffer.assign(need, 0);
            if (GetGlyphOutlineW(dc, ch, GGO_NATIVE | GGO_UNHINTED, &gm, need, buffer.data(), &identity) != GDI_ERROR) {
                size_t at = 0;
                while (at + sizeof(TTPOLYGONHEADER) <= need) {
                    const TTPOLYGONHEADER *hdr = reinterpret_cast<const TTPOLYGONHEADER *>(buffer.data() + at);
                    if (hdr->dwType != TT_POLYGON_TYPE || hdr->cb < sizeof(TTPOLYGONHEADER) || at + hdr->cb > need) break;
                    std::vector<std::pair<double, double>> ring;
                    auto add = [&](double x, double y) { ring.emplace_back(pen + x * scale, y * scale); };
                    double cx = fixedValue(hdr->pfxStart.x), cy = fixedValue(hdr->pfxStart.y);
                    double sx = cx, sy = cy;
                    add(cx, cy);
                    size_t c = at + sizeof(TTPOLYGONHEADER);
                    while (c + sizeof(TTPOLYCURVE) - sizeof(POINTFX) <= at + hdr->cb) {
                        const TTPOLYCURVE *curve = reinterpret_cast<const TTPOLYCURVE *>(buffer.data() + c);
                        WORD n = curve->cpfx;
                        if (curve->wType == TT_PRIM_LINE) {
                            for (WORD i = 0; i < n; ++i) {
                                cx = fixedValue(curve->apfx[i].x);
                                cy = fixedValue(curve->apfx[i].y);
                                add(cx, cy);
                            }
                        } else if (curve->wType == TT_PRIM_QSPLINE) {
                            // Control points with on-curve points halfway between them; the last point ends the curve.
                            for (WORD i = 0; i + 1 < n; ++i) {
                                double qx = fixedValue(curve->apfx[i].x), qy = fixedValue(curve->apfx[i].y);
                                double ex, ey;
                                if (i + 2 < n) {
                                    ex = (qx + fixedValue(curve->apfx[i + 1].x)) / 2;
                                    ey = (qy + fixedValue(curve->apfx[i + 1].y)) / 2;
                                } else {
                                    ex = fixedValue(curve->apfx[i + 1].x);
                                    ey = fixedValue(curve->apfx[i + 1].y);
                                }
                                for (int s = 1; s <= 8; ++s) {
                                    double t = s / 8.0, u = 1 - t;
                                    add(u * u * cx + 2 * u * t * qx + t * t * ex, u * u * cy + 2 * u * t * qy + t * t * ey);
                                }
                                cx = ex;
                                cy = ey;
                            }
                        } else if (curve->wType == TT_PRIM_CSPLINE) {
                            for (WORD i = 0; i + 2 < n; i += 3) {
                                double ax = fixedValue(curve->apfx[i].x), ay = fixedValue(curve->apfx[i].y);
                                double bx = fixedValue(curve->apfx[i + 1].x), by = fixedValue(curve->apfx[i + 1].y);
                                double ex = fixedValue(curve->apfx[i + 2].x), ey = fixedValue(curve->apfx[i + 2].y);
                                for (int s = 1; s <= 10; ++s) {
                                    double t = s / 10.0, u = 1 - t;
                                    add(u * u * u * cx + 3 * u * u * t * ax + 3 * u * t * t * bx + t * t * t * ex,
                                        u * u * u * cy + 3 * u * u * t * ay + 3 * u * t * t * by + t * t * t * ey);
                                }
                                cx = ex;
                                cy = ey;
                            }
                        }
                        c += sizeof(TTPOLYCURVE) + (n ? n - 1 : 0) * sizeof(POINTFX);
                    }
                    // The outline closes back to its start.
                    if (!ring.empty() && std::fabs(cx - sx) < 1e-9 && std::fabs(cy - sy) < 1e-9 && ring.size() > 1) ring.pop_back();
                    if (ring.size() >= 3) rings.push_back(ring);
                    at += hdr->cb;
                }
            }
        }
        if (need != GDI_ERROR) pen += gm.gmCellIncX * scale * gap;
    }
    SelectObject(dc, old);
    DeleteObject(font);
    DeleteDC(dc);
    return true;
}

#else

// Other systems (the Linux checks) have no fonts here: text() draws nothing.
bool scadTextOutline(const std::string &, double, const std::string &, double, SCADRings &) { return false; }

#endif
