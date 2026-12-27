/*
    This file is part of darktable / lighttable,
    Copyright (C) 2026 darktable developers.

    darktable is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    darktable is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.

    You should have received a copy of the GNU General Public License
    along with darktable.  If not, see <http://www.gnu.org/licenses/>.
*/

#pragma once

#include "bauhaus/bauhaus.h"
#include "common/colorspaces.h"
#include "common/darktable.h"
#include "gui/draw.h"
#include "libs/scopes.h"

#include <math.h>

typedef struct _hdr_tick_t
{
  float value;         // normalized signal in [0, 1]
  const char *label;   // short display label
  gboolean sdr_white;  // TRUE for the SDR/HDR boundary (203 nits / HLG 75%)
  int priority;        // lower = higher priority when space is tight
} _hdr_tick_t;

// ST.2084 PQ inverse EOTF reference ticks (exact signal values for 0..10000 nits)
static const _hdr_tick_t _pq_ticks[] = {
  { 0.5806889f, "203 SDR", TRUE,  0 },
  { 0.7518271f, "1000",    FALSE, 1 },
  { 0.5080784f, "100",     FALSE, 2 },
  { 0.9025724f, "4000",    FALSE, 3 },
  { 0.8007189f, "1600",    FALSE, 4 },
  { 0.6525786f, "400",     FALSE, 5 },
  { 0.3005471f, "10",      FALSE, 6 },
  { 1.0000000f, "10k",     FALSE, 7 },
};

// ITU-R BT.2100 / BT.2408 HLG reference ticks (75% == SDR diffuse white)
static const _hdr_tick_t _hlg_ticks[] = {
  { 0.7500000f, "75% SDR", TRUE,  0 },
  { 0.5000000f, "50%",     FALSE, 1 },
  { 1.0000000f, "100%",    FALSE, 2 },
  { 0.2500000f, "25%",     FALSE, 3 },
};

static inline dt_colorspaces_color_profile_type_t
_scopes_hdr_profile_type(const dt_scopes_mode_t *const self)
{
  dt_colorspaces_color_profile_type_t type = self->scopes->profile_type;
  if(type == DT_COLORSPACE_NONE)
    type = darktable.color_profiles->histogram_type;
  return type;
}

static inline gboolean
_scopes_get_hdr_ticks(const dt_colorspaces_color_profile_type_t type,
                      const _hdr_tick_t **ticks,
                      size_t *count,
                      float *sdr_white_val)
{
  switch(type)
  {
    case DT_COLORSPACE_PQ_REC2020:
    case DT_COLORSPACE_PQ_P3:
      *ticks = _pq_ticks;
      *count = G_N_ELEMENTS(_pq_ticks);
      *sdr_white_val = 0.5806889f;
      return TRUE;
    case DT_COLORSPACE_HLG_REC2020:
    case DT_COLORSPACE_HLG_P3:
      *ticks = _hlg_ticks;
      *count = G_N_ELEMENTS(_hlg_ticks);
      *sdr_white_val = 0.7500000f;
      return TRUE;
    default:
      return FALSE;
  }
}

static inline void
_scopes_setup_hdr_font(cairo_t *cr)
{
  cairo_select_font_face(cr, "sans-serif", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
  cairo_set_font_size(cr, DT_PIXEL_APPLY_DPI(8.5));
}

static inline gboolean
dt_scopes_draw_hdr_waveform_grid(const dt_scopes_mode_t *const self,
                                 cairo_t *cr,
                                 const int width,
                                 const int height,
                                 const gboolean horizontal)
{
  const _hdr_tick_t *ticks = NULL;
  size_t count = 0;
  float sdr_white = 0.0f;
  if(!_scopes_get_hdr_ticks(_scopes_hdr_profile_type(self), &ticks, &count, &sdr_white))
    return FALSE;

  cairo_save(cr);
  const double base_wd = cairo_get_line_width(cr);
  const double dashes = DT_PIXEL_APPLY_DPI(4.0);
  const float scale_89 = 8.0f / 9.0f; // waveform maps signal 1.0 to 8/9 of extent

  // Subtle warm tint across the HDR highlight zone (above SDR diffuse white)
  cairo_set_source_rgba(cr, 1.0, 0.72, 0.18, 0.08);
  if(horizontal)
  {
    const double y_top = (1.0 - scale_89) * height;
    const double y_sdr = (1.0 - scale_89 * sdr_white) * height;
    cairo_rectangle(cr, 0.0, y_top, width, y_sdr - y_top);
  }
  else
  {
    const double x_sdr = scale_89 * sdr_white * width;
    const double x_top = scale_89 * width;
    cairo_rectangle(cr, x_sdr, 0.0, x_top - x_sdr, height);
  }
  cairo_fill(cr);

  // Draw reference lines
  for(size_t i = 0; i < count; i++)
  {
    const _hdr_tick_t *t = &ticks[i];
    if(t->sdr_white)
    {
      cairo_set_source_rgba(cr, 1.0, 0.78, 0.25, 0.85);
      cairo_set_dash(cr, &dashes, 1, 0);
      cairo_set_line_width(cr, base_wd * 2.5);
    }
    else if(t->value >= 0.999f)
    {
      set_color(cr, darktable.bauhaus->graph_grid);
      cairo_set_dash(cr, &dashes, 1, 0);
      cairo_set_line_width(cr, base_wd * 2.0);
    }
    else
    {
      set_color(cr, darktable.bauhaus->graph_grid);
      cairo_set_dash(cr, NULL, 0, 0);
      cairo_set_line_width(cr, base_wd);
    }

    if(horizontal)
    {
      const double y = (1.0 - scale_89 * t->value) * height;
      dt_draw_line(cr, 0.0, y, width, y);
    }
    else
    {
      const double x = scale_89 * t->value * width;
      dt_draw_line(cr, x, 0.0, x, height);
    }
    cairo_stroke(cr);
  }

  // Draw non-overlapping nits / SDR labels (ticks are ordered by descending priority)
  _scopes_setup_hdr_font(cr);
  cairo_set_dash(cr, NULL, 0, 0);
  double placed[16];
  size_t placed_n = 0;
  const double min_gap = horizontal ? DT_PIXEL_APPLY_DPI(10.5) : DT_PIXEL_APPLY_DPI(26.0);

  for(size_t i = 0; i < count && placed_n < G_N_ELEMENTS(placed); i++)
  {
    const _hdr_tick_t *t = &ticks[i];
    const double coord = horizontal
      ? (1.0 - scale_89 * t->value) * height
      : scale_89 * t->value * width;

    gboolean collides = FALSE;
    for(size_t j = 0; j < placed_n; j++)
    {
      if(fabs(coord - placed[j]) < min_gap)
      {
        collides = TRUE;
        break;
      }
    }
    if(collides) continue;
    placed[placed_n++] = coord;

    if(t->sdr_white)
      cairo_set_source_rgba(cr, 1.0, 0.82, 0.30, 0.95);
    else
      cairo_set_source_rgba(cr, 0.82, 0.82, 0.82, 0.72);

    if(horizontal)
    {
      const double ty = MAX(DT_PIXEL_APPLY_DPI(9.0), coord - DT_PIXEL_APPLY_DPI(2.0));
      cairo_move_to(cr, DT_PIXEL_APPLY_DPI(3.0), ty);
      cairo_show_text(cr, t->label);
    }
    else
    {
      cairo_text_extents_t ext;
      cairo_text_extents(cr, t->label, &ext);
      const double tx = CLAMP(coord - ext.width * 0.5,
                              DT_PIXEL_APPLY_DPI(2.0),
                              width - ext.width - DT_PIXEL_APPLY_DPI(2.0));
      cairo_move_to(cr, tx, DT_PIXEL_APPLY_DPI(10.0));
      cairo_show_text(cr, t->label);
    }
  }

  cairo_restore(cr);
  return TRUE;
}

static inline gboolean
dt_scopes_draw_hdr_histogram_grid(const dt_scopes_mode_t *const self,
                                  cairo_t *cr,
                                  const int width,
                                  const int height)
{
  const _hdr_tick_t *ticks = NULL;
  size_t count = 0;
  float sdr_white = 0.0f;
  if(!_scopes_get_hdr_ticks(_scopes_hdr_profile_type(self), &ticks, &count, &sdr_white))
    return FALSE;

  cairo_save(cr);
  const double base_wd = cairo_get_line_width(cr);
  const double dashes = DT_PIXEL_APPLY_DPI(4.0);

  // Subtle warm tint across the HDR highlight zone (right of SDR diffuse white)
  const double x_sdr = sdr_white * width;
  cairo_set_source_rgba(cr, 1.0, 0.72, 0.18, 0.08);
  cairo_rectangle(cr, x_sdr, 0.0, width - x_sdr, height);
  cairo_fill(cr);

  // Horizontal quarter grid lines (same as standard histogram)
  set_color(cr, darktable.bauhaus->graph_grid);
  for(int k = 1; k < 4; k++)
  {
    dt_draw_line(cr, 0.0, k / 4.0 * height, width, k / 4.0 * height);
    cairo_stroke(cr);
  }

  // Vertical HDR nits lines
  for(size_t i = 0; i < count; i++)
  {
    const _hdr_tick_t *t = &ticks[i];
    if(t->value >= 0.999f) continue;

    if(t->sdr_white)
    {
      cairo_set_source_rgba(cr, 1.0, 0.78, 0.25, 0.85);
      cairo_set_dash(cr, &dashes, 1, 0);
      cairo_set_line_width(cr, base_wd * 2.5);
    }
    else
    {
      set_color(cr, darktable.bauhaus->graph_grid);
      cairo_set_dash(cr, NULL, 0, 0);
      cairo_set_line_width(cr, base_wd);
    }
    const double x = t->value * width;
    dt_draw_line(cr, x, 0.0, x, height);
    cairo_stroke(cr);
  }

  // Non-overlapping labels along top edge
  _scopes_setup_hdr_font(cr);
  cairo_set_dash(cr, NULL, 0, 0);
  double placed_x[16];
  double placed_w[16];
  size_t placed_n = 0;
  const double pad = DT_PIXEL_APPLY_DPI(4.0);

  for(size_t i = 0; i < count && placed_n < G_N_ELEMENTS(placed_x); i++)
  {
    const _hdr_tick_t *t = &ticks[i];
    if(t->value >= 0.999f) continue;

    cairo_text_extents_t ext;
    cairo_text_extents(cr, t->label, &ext);
    const double x = t->value * width;
    const double tx = CLAMP(x + DT_PIXEL_APPLY_DPI(2.0),
                            DT_PIXEL_APPLY_DPI(2.0),
                            width - ext.width - DT_PIXEL_APPLY_DPI(2.0));

    gboolean collides = FALSE;
    for(size_t j = 0; j < placed_n; j++)
    {
      if(tx < placed_x[j] + placed_w[j] + pad && tx + ext.width + pad > placed_x[j])
      {
        collides = TRUE;
        break;
      }
    }
    if(collides) continue;
    placed_x[placed_n] = tx;
    placed_w[placed_n] = ext.width;
    placed_n++;

    if(t->sdr_white)
      cairo_set_source_rgba(cr, 1.0, 0.82, 0.30, 0.95);
    else
      cairo_set_source_rgba(cr, 0.82, 0.82, 0.82, 0.72);

    cairo_move_to(cr, tx, DT_PIXEL_APPLY_DPI(10.0));
    cairo_show_text(cr, t->label);
  }

  cairo_restore(cr);
  return TRUE;
}
