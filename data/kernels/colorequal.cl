/*
    This file is part of darktable,
    Copyright (C) 2024 darktable developers.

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
typedef enum dt_iop_colorequal_channel_t
{
  HUE = 0,
  SATURATION = 1,
  BRIGHTNESS = 2,
  NUM_CHANNELS = 3,
  GRAD_SWITCH = 4,
  SATURATION_GRAD = SATURATION + GRAD_SWITCH,
  BRIGHTNESS_GRAD = BRIGHTNESS + GRAD_SWITCH
} dt_iop_colorequal_channel_t;

#define SAT_EFFECT 2.0f
#define BRIGHT_EFFECT 8.0f

#include "common.h"
#include "colorspace.h"
#include "color_conversion.h"

#define SATSIZE 4096.0f

static inline float _get_satweight(const float sat, global float *weights)
{
  const float isat = SATSIZE * (1.0f + clamp(sat, -1.0f, 1.0f - (1.0f / SATSIZE)));
  const float base = floor(isat);
  const int i = (int)base;
  return weights[i] + (isat - base) * (weights[i+1] - weights[i]);
}

static inline float gamut_map_HSB(const float4 HSB, global float *gamut_LUT, const float L_white)
{
  const float4 JCH = dt_UCS_HSB_to_JCH(HSB);
  const float max_colorfulness = lookup_gamut(gamut_LUT, JCH.z);
  const float max_chroma = fp32_div((15.932993652962535f * pow(JCH.x * L_white, 0.6523997524738018f)) * pow(max_colorfulness, 0.6007557017508491f), L_white);
  const float4 JCH_gamut_boundary = { JCH.x, max_chroma, JCH.z, 0.0f };
  const float4 HSB_gamut_boundary = dt_UCS_JCH_to_HSB(JCH_gamut_boundary);

  // Soft-clip the current pixel saturation at constant brightness
  return soft_clip(HSB.y, 0.8f * HSB_gamut_boundary.y, HSB_gamut_boundary.y);
}

__kernel void init_covariance(global float4 *covariance,
                              global float2 *uv,
                              const int width,
                              const int height)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(col >= width || row >= height) return;

  const int k = mad24(row, width, col);

  covariance[k].x = uv[k].x * uv[k].x;
  covariance[k].y = uv[k].x * uv[k].y;
  covariance[k].z = uv[k].x * uv[k].y;
  covariance[k].w = uv[k].y * uv[k].y;
}

// Finishes the covariance (subtracts uv*uv) and derives the prefilter
// coefficients a, b in one pass (was finish_covariance + prepare_prefilter).
__kernel void prepare_prefilter(global float2 *uv,
                                global float4 *covariance,
                                global float4 *a,
                                global float2 *b,
                                const float eps,
                                const int width,
                                const int height)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(col >= width || row >= height) return;

  const int k = mad24(row, width, col);

  const float2 uvk = uv[k];
  const float4 cov = covariance[k];
  const float4 cov_res = { cov.x - uvk.x * uvk.x, cov.y - uvk.x * uvk.y,
                           cov.z - uvk.x * uvk.y, cov.w - uvk.y * uvk.y };
  const float4 sigma = { cov_res.x + eps, cov_res.y, cov_res.z, cov_res.w + eps };
  const float det = sigma.x * sigma.w - sigma.y * sigma.z;

  float4 av;
  if(fabs(det) > 4.0f * FLT_EPSILON)
  {
    const float4 sigma_inv = { fp32_div(sigma.w, det), fp32_div(-sigma.y, det), fp32_div(-sigma.z, det), fp32_div(sigma.x, det) };
    av.x = cov_res.x * sigma_inv.x + cov_res.y * sigma_inv.y;
    av.y = cov_res.x * sigma_inv.z + cov_res.y * sigma_inv.w;
    av.z = cov_res.z * sigma_inv.x + cov_res.w * sigma_inv.y;
    av.w = cov_res.z * sigma_inv.z + cov_res.w * sigma_inv.w;
  }
  else
    av = (float4)0.0f;

  a[k] = av;
  b[k] = (float2)(uvk.x - av.x * uvk.x - av.y * uvk.y,
                  uvk.y - av.z * uvk.x - av.w * uvk.y);
}

// Builds the covariance of the guide and the guide/correction correlations in
// one pass (was init_covariance + prepare_correlations).
__kernel void prepare_guide_terms(global float2 *uv,
                                  global float2 *corrections,
                                  global float *b_corrections,
                                  global float4 *covariance,
                                  global float4 *correlations,
                                  const int width,
                                  const int height)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(col >= width || row >= height) return;

  const int k = mad24(row, width, col);

  const float2 uvk = uv[k];
  const float2 corr = corrections[k];
  const float bcorr = b_corrections[k];

  covariance[k].x = uvk.x * uvk.x;
  covariance[k].y = uvk.x * uvk.y;
  covariance[k].z = uvk.x * uvk.y;
  covariance[k].w = uvk.y * uvk.y;

  correlations[k].x = uvk.x * corr.y;
  correlations[k].y = uvk.y * corr.y;
  correlations[k].z = uvk.x * bcorr;
  correlations[k].w = uvk.y * bcorr;
}

// Finish the guide/correction covariance and correlation computations (the
// "finish_correlations" step) and derive the guided-filter parameters a, b in
// one pass.  a may alias correlations: all inputs are loaded before writing.
__kernel void final_guide(global float4 *covariance,
                          global float4 *correlations,
                          global float2 *corrections,
                          global float *b_corrections,
                          global float2 *uv,
                          global float4 *a,
                          global float2 *b,
                          const float eps,
                          const int width,
                          const int height)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(col >= width || row >= height) return;

  const int k = mad24(row, width, col);

  const float4 cov = covariance[k];
  const float4 corr = correlations[k];
  const float2 corr2 = corrections[k];
  const float bcorr = b_corrections[k];
  const float2 uvk = uv[k];

  const float4 sigma = { cov.x - uvk.x * uvk.x + eps, cov.y - uvk.x * uvk.y,
                         cov.z - uvk.x * uvk.y, cov.w - uvk.y * uvk.y + eps };
  const float4 corr_res = { corr.x - uvk.x * corr2.y, corr.y - uvk.y * corr2.y,
                            corr.z - uvk.x * bcorr, corr.w - uvk.y * bcorr };
  const float det = sigma.x * sigma.w - sigma.y * sigma.z;

  float4 av;
  if(fabs(det) > 4.0f * FLT_EPSILON)
  {
    const float4 sigma_inv = { fp32_div(sigma.w, det), fp32_div(-sigma.y, det), fp32_div(-sigma.z, det), fp32_div(sigma.x, det) };
    av.x = corr_res.x * sigma_inv.x + corr_res.y * sigma_inv.y;
    av.y = corr_res.x * sigma_inv.z + corr_res.y * sigma_inv.w;
    av.z = corr_res.z * sigma_inv.x + corr_res.w * sigma_inv.y;
    av.w = corr_res.z * sigma_inv.z + corr_res.w * sigma_inv.w;
  }
  else
    av = (float4)0.0f;

  a[k] = av;
  b[k] = (float2)(corr2.y - av.x * uvk.x - av.y * uvk.y,
                  bcorr - av.z * uvk.x - av.w * uvk.y);
}

__kernel void apply_guided(global float2 *uv,
                           global float *saturation,
                           global float *scharr,
                           global float4 *a,
                           global float2 *b,
                           global float2 *corrections,
                           global float *b_corrections,
                           global float *weights,
                           const float sat_shift,
                           const float bright_shift,
                           const int width,
                           const int height)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(col >= width || row >= height) return;

  const int k = mad24(row, width, col);

  const float2 CV = { a[k].x * uv[k].x + a[k].y * uv[k].y + b[k].x,
                      a[k].z * uv[k].x + a[k].w * uv[k].y + b[k].y };

  corrections[k].y = 1.0f + (CV.x - 1.0f) * _get_satweight(saturation[k] - sat_shift, weights);
  const float gradient_weight = 1.0f - clipf(scharr[k]);
  b_corrections[k] = CV.y * gradient_weight * _get_satweight(saturation[k] - bright_shift, weights);
}

__kernel void sample_input(__read_only image2d_t dev_in,
                           global float *saturation,
                           global float *lum,
                           global float2 *uv,
                           global float4 *pix_out,
                           global float4 *mat,
                           const int width,
                           const int height)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(col >= width || row >= height) return;

  const int k = mad24(row, width, col);

  const float4 pix_in = Areadpixel(dev_in, col, row);
  // calc saturation from input data
  const float dmin = fmin3(pix_in);
  const float dmax = fmax3(pix_in);
  const float delta = dmax - dmin;
  saturation[k] = (dmax > NORM_MIN && delta > NORM_MIN) ? fp32_div(delta, dmax) : 0.0f;

  const float4 M[3] = { mat[0], mat[1], mat[2] };
  const float4 XYZ_D65 = matrix_dot(pix_in, M);
  const float4 xyY = dt_D65_XYZ_to_xyY(XYZ_D65);

  lum[k] = Y_to_dt_UCS_L_star(xyY.z);
  uv[k] = xyY_to_dt_UCS_UV(xyY);
  pix_out[k].w = pix_in.w;
}

__kernel void write_output(__write_only image2d_t dev_out,
                            global float4 *pix_out,
                            global float2 *corrections,
                            global float *b_corrections,
                            global float4 *mat,
                            global float *gamut_LUT,
                            const float white,
                            const int width,
                            const int height)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(col >= width || row >= height) return;

  const float4 M[3] = { mat[0], mat[1], mat[2] };

  const int k = mad24(row, width, col);

  pix_out[k].x += corrections[k].x;
  pix_out[k].y = fmax(0.0f, pix_out[k].y * (1.0f + SAT_EFFECT * (corrections[k].y - 1.0f)));
  pix_out[k].z = fmax(0.0f, pix_out[k].z * (1.0f + BRIGHT_EFFECT * b_corrections[k]));

  pix_out[k].y = gamut_map_HSB(pix_out[k], gamut_LUT, white);
  const float4 XYZ_D65 = dt_UCS_HSB_to_XYZ(pix_out[k], white);
  const float4 pout = matrix_dot(XYZ_D65, M);
  write_imagef(dev_out, (int2)(col, row), pout);
}

__kernel void write_visual (__write_only image2d_t dev_out,
                            global float4 *pixout,
                            global float2 *corrections,
                            global float *b_corrections,
                            global float *saturation,
                            global float *scharr,
                            global float *weights,
                            const float bright_shift,
                            const float sat_shift,
                            const float white,
                            const int mode,
                            const int width,
                            const int height)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(col >= width || row >= height) return;

  const int k = mad24(row, width, col);
  const float val = dtcl_sqrt(fmax(0.0f,  pixout[k].z * white));
  float corr = 0.0f;
  switch(mode)
  {
    case BRIGHTNESS:
        corr = BRIGHT_EFFECT * b_corrections[k];
        break;
    case SATURATION:
        corr = SAT_EFFECT * (corrections[k].y - 1.0f);
        break;
    case BRIGHTNESS_GRAD:
        corr = _get_satweight(saturation[k] - bright_shift, weights) - 0.5f;
        break;
    case SATURATION_GRAD:
        corr = _get_satweight(saturation[k] - sat_shift, weights) - 0.5f;
        break;
    default:  // HUE
        corr = 0.2f * corrections[k].x;
  }

  const int neg = corr < 0.0f;
  corr = fabs(corr);
  corr = corr < 2e-3f ? 0.0f : corr;

  float4 pout = (float4)(fmax(0.0f, neg ? val - corr : val),
                         fmax(0.0f, val - corr),
                         fmax(0.0f, neg ? val : val - corr),
                         0.0f);


  if(mode == BRIGHTNESS)
  {
    if(scharr[k] > 0.1f)
    {
      pout.x = pout.z = 0.0f;
      pout.y = scharr[k];
    }
  }
  write_imagef(dev_out, (int2)(col, row), pout);
}

__kernel void draw_weight(__write_only image2d_t dev_out,
                          global float *weights,
                          const float bright_shift,
                          const float sat_shift,
                          const int mode,
                          const int width,
                          const int height)
{
  const int col = get_global_id(0);

  if(col >= width) return;

  const float eps = 0.5f / (float)height;
  const float shift = (mode == SATURATION_GRAD) ? sat_shift : bright_shift;
  const float4 mark = (float4)( 0.0f, 1.0f, 0.0f, 0.0f);
  for(int i = 0; i < 16; i++)
  {
    const float pos = (float)(16*col +i) / (float)(16*width);
    const float weight = _get_satweight(pos - shift, weights);
    if(weight > eps && weight < 1.0f - eps)
    {
      const int row = (int)((1.0f - weight) * (float)(height-1));
      write_imagef(dev_out, (int2)(col, row), mark);
    }
  }
}

__kernel void process_data(global float2 *uv,
                           global float *Lscharr,
                           global float *saturation,
                           global float2 *corrections,
                           global float *b_corrections,
                           global float4 *pixout,
                           global float *LUT_saturation,
                           global float *LUT_hue,
                           global float *LUT_brightness,
                           const float white,
                           const float gradient_amp,
                           const int guiding,
                           const int width,
                           const int height)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(col >= width || row >= height) return;

  const int k = mad24(row, width, col);

  const float4 JCH = dt_UCS_LUV_to_JCH(Lscharr[k], white, uv[k]);
  const float4 HSB = dt_UCS_JCH_to_HSB(JCH);

  const float hue = HSB.x;
  const float sat = HSB.y;
  pixout[k].x = hue;
  pixout[k].y = sat;
  pixout[k].z = HSB.z;

  if(guiding)
  {
    const int kk = mad24(clamp(row, 1, height - 2), width, clamp(col, 1, width - 2));

    const float kscharr = fmax(0.0f, scharr_gradient(saturation, kk, width) - 0.02f);
    Lscharr[k] = gradient_amp * kscharr * kscharr;
  }

  if(JCH.y > NORM_MIN)
  {
    corrections[k].x = lookup_gamut(LUT_hue, hue);
    corrections[k].y = lookup_gamut(LUT_saturation, hue);
    b_corrections[k] = sat * (lookup_gamut(LUT_brightness, hue) - 1.0f);
  }
  else
  {
    corrections[k].x = 0.0f;
    corrections[k].y = 1.0f;
    b_corrections[k] = 0.0f;
  }
}

/*
 * Fused small-radius Gaussian blur for the guided filter buffers.
 *
 * The generic recursive blur (dt_gaussian_mean_blur_cl: gaussian_column_* +
 * gaussian_transpose_*, two column sweeps and two transposes per blur) costs
 * 14 buffer passes per blur and is memory bound.  The guided filter only needs
 * small sigmas (0.05 .. ~1.0 px with the default radii), where the recursive
 * filter's impulse response is the symmetric kernel
 *   w[0] = a0, w[1] = a1 - b1 * w[0], w[d] = -b1 * w[d-1] - b2 * w[d-2],
 * truncating it below 1e-7 gives the same result to float precision.
 *
 * Each work-group blurs one 16x16 output tile: the input tile plus a halo of
 * `radius` pixels is staged once in local memory, filtered horizontally into a
 * second local buffer and then vertically into the output, so every pixel is
 * read and written only once (host side keeps the radii within the local
 * memory budget and falls back to the recursive blur above that).
 */
#define CE_BLUR_TILE 16

__kernel void ce_blur_1c(global const float *in,
                         global float *out,
                         const int width,
                         const int height,
                         const int radius,
                         const float a0,
                         const float a1,
                         const float b1,
                         const float b2,
                         local float *tile,
                         local float *hbuf)
{
  const int lx = get_local_id(0);
  const int ly = get_local_id(1);
  const int tid = mad24(ly, CE_BLUR_TILE, lx);
  const int tile_w = CE_BLUR_TILE + 2 * radius;
  const int x0 = (int)get_group_id(0) * CE_BLUR_TILE - radius;
  const int y0 = (int)get_group_id(1) * CE_BLUR_TILE - radius;

  for(int i = tid; i < tile_w * tile_w; i += CE_BLUR_TILE * CE_BLUR_TILE)
  {
    const int tx = i % tile_w;
    const int ty = i / tile_w;
    const int px = clamp(x0 + tx, 0, width - 1);
    const int py = clamp(y0 + ty, 0, height - 1);
    tile[i] = in[mad24(py, width, px)];
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  for(int r = ly; r < tile_w; r += CE_BLUR_TILE)
  {
    const int base = r * tile_w + radius + lx;
    float acc = a0 * tile[base];
    float wp = a0;
    float wc = a1 - b1 * a0;
    for(int d = 1; d <= radius; d++)
    {
      if(d > 1)
      {
        const float wn = -b1 * wc - b2 * wp;
        wp = wc;
        wc = wn;
      }
      acc += wc * (tile[base - d] + tile[base + d]);
    }
    hbuf[r * (CE_BLUR_TILE + 1) + lx] = acc;
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  const int ox = (int)get_group_id(0) * CE_BLUR_TILE + lx;
  const int oy = (int)get_group_id(1) * CE_BLUR_TILE + ly;
  if(ox >= width || oy >= height) return;

  const int col = ly + radius;
  float acc = a0 * hbuf[col * (CE_BLUR_TILE + 1) + lx];
  float wp = a0;
  float wc = a1 - b1 * a0;
  for(int d = 1; d <= radius; d++)
  {
    if(d > 1)
    {
      const float wn = -b1 * wc - b2 * wp;
      wp = wc;
      wc = wn;
    }
    acc += wc * (hbuf[(col - d) * (CE_BLUR_TILE + 1) + lx] + hbuf[(col + d) * (CE_BLUR_TILE + 1) + lx]);
  }
  out[mad24(oy, width, ox)] = acc;
}

__kernel void ce_blur_2c(global const float2 *in,
                         global float2 *out,
                         const int width,
                         const int height,
                         const int radius,
                         const float a0,
                         const float a1,
                         const float b1,
                         const float b2,
                         local float2 *tile,
                         local float2 *hbuf)
{
  const int lx = get_local_id(0);
  const int ly = get_local_id(1);
  const int tid = mad24(ly, CE_BLUR_TILE, lx);
  const int tile_w = CE_BLUR_TILE + 2 * radius;
  const int x0 = (int)get_group_id(0) * CE_BLUR_TILE - radius;
  const int y0 = (int)get_group_id(1) * CE_BLUR_TILE - radius;

  for(int i = tid; i < tile_w * tile_w; i += CE_BLUR_TILE * CE_BLUR_TILE)
  {
    const int tx = i % tile_w;
    const int ty = i / tile_w;
    const int px = clamp(x0 + tx, 0, width - 1);
    const int py = clamp(y0 + ty, 0, height - 1);
    tile[i] = in[mad24(py, width, px)];
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  for(int r = ly; r < tile_w; r += CE_BLUR_TILE)
  {
    const int base = r * tile_w + radius + lx;
    float2 acc = a0 * tile[base];
    float wp = a0;
    float wc = a1 - b1 * a0;
    for(int d = 1; d <= radius; d++)
    {
      if(d > 1)
      {
        const float wn = -b1 * wc - b2 * wp;
        wp = wc;
        wc = wn;
      }
      acc += wc * (tile[base - d] + tile[base + d]);
    }
    hbuf[r * (CE_BLUR_TILE + 1) + lx] = acc;
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  const int ox = (int)get_group_id(0) * CE_BLUR_TILE + lx;
  const int oy = (int)get_group_id(1) * CE_BLUR_TILE + ly;
  if(ox >= width || oy >= height) return;

  const int col = ly + radius;
  float2 acc = a0 * hbuf[col * (CE_BLUR_TILE + 1) + lx];
  float wp = a0;
  float wc = a1 - b1 * a0;
  for(int d = 1; d <= radius; d++)
  {
    if(d > 1)
    {
      const float wn = -b1 * wc - b2 * wp;
      wp = wc;
      wc = wn;
    }
    acc += wc * (hbuf[(col - d) * (CE_BLUR_TILE + 1) + lx] + hbuf[(col + d) * (CE_BLUR_TILE + 1) + lx]);
  }
  out[mad24(oy, width, ox)] = acc;
}

__kernel void ce_blur_4c(global const float4 *in,
                         global float4 *out,
                         const int width,
                         const int height,
                         const int radius,
                         const float a0,
                         const float a1,
                         const float b1,
                         const float b2,
                         local float4 *tile,
                         local float4 *hbuf)
{
  const int lx = get_local_id(0);
  const int ly = get_local_id(1);
  const int tid = mad24(ly, CE_BLUR_TILE, lx);
  const int tile_w = CE_BLUR_TILE + 2 * radius;
  const int x0 = (int)get_group_id(0) * CE_BLUR_TILE - radius;
  const int y0 = (int)get_group_id(1) * CE_BLUR_TILE - radius;

  for(int i = tid; i < tile_w * tile_w; i += CE_BLUR_TILE * CE_BLUR_TILE)
  {
    const int tx = i % tile_w;
    const int ty = i / tile_w;
    const int px = clamp(x0 + tx, 0, width - 1);
    const int py = clamp(y0 + ty, 0, height - 1);
    tile[i] = in[mad24(py, width, px)];
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  for(int r = ly; r < tile_w; r += CE_BLUR_TILE)
  {
    const int base = r * tile_w + radius + lx;
    float4 acc = a0 * tile[base];
    float wp = a0;
    float wc = a1 - b1 * a0;
    for(int d = 1; d <= radius; d++)
    {
      if(d > 1)
      {
        const float wn = -b1 * wc - b2 * wp;
        wp = wc;
        wc = wn;
      }
      acc += wc * (tile[base - d] + tile[base + d]);
    }
    hbuf[r * (CE_BLUR_TILE + 1) + lx] = acc;
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  const int ox = (int)get_group_id(0) * CE_BLUR_TILE + lx;
  const int oy = (int)get_group_id(1) * CE_BLUR_TILE + ly;
  if(ox >= width || oy >= height) return;

  const int col = ly + radius;
  float4 acc = a0 * hbuf[col * (CE_BLUR_TILE + 1) + lx];
  float wp = a0;
  float wc = a1 - b1 * a0;
  for(int d = 1; d <= radius; d++)
  {
    if(d > 1)
    {
      const float wn = -b1 * wc - b2 * wp;
      wp = wc;
      wc = wn;
    }
    acc += wc * (hbuf[(col - d) * (CE_BLUR_TILE + 1) + lx] + hbuf[(col + d) * (CE_BLUR_TILE + 1) + lx]);
  }
  out[mad24(oy, width, ox)] = acc;
}

/*
 * 2x2-output variants for the 1- and 2-channel buffers. Each work-group of
 * 16x16 threads covers a 32x32 output tile, halving the halo overhead in
 * global reads and local-memory traffic compared to the 16x16 tile kernels
 * above (the 4-channel kernel keeps the 16x16 tile because its local buffers
 * would exceed the 32KB limit).
 */
__kernel void ce_blur_1c_2x2(global const float *in,
                             global float *out,
                             const int width,
                             const int height,
                             const int radius,
                             const float a0,
                             const float a1,
                             const float b1,
                             const float b2,
                             local float *tile,
                             local float *hbuf)
{
  const int lx = get_local_id(0);
  const int ly = get_local_id(1);
  const int tid = mad24(ly, CE_BLUR_TILE, lx);
  const int tile_w = 32 + 2 * radius;
  const int gx = (int)get_group_id(0);
  const int gy = (int)get_group_id(1);
  const int x0 = gx * 32 - radius;
  const int y0 = gy * 32 - radius;

  for(int i = tid; i < tile_w * tile_w; i += CE_BLUR_TILE * CE_BLUR_TILE)
  {
    const int tx = i % tile_w;
    const int ty = i / tile_w;
    const int px = clamp(x0 + tx, 0, width - 1);
    const int py = clamp(y0 + ty, 0, height - 1);
    tile[i] = in[mad24(py, width, px)];
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  for(int r = ly; r < tile_w; r += CE_BLUR_TILE)
  {
    for(int c = lx; c < 32; c += CE_BLUR_TILE)
    {
      const int base = r * tile_w + radius + c;
      float acc = a0 * tile[base];
      float wp = a0;
      float wc = a1 - b1 * a0;
      for(int d = 1; d <= radius; d++)
      {
        if(d > 1)
        {
          const float wn = -b1 * wc - b2 * wp;
          wp = wc;
          wc = wn;
        }
        acc += wc * (tile[base - d] + tile[base + d]);
      }
      hbuf[r * 32 + c] = acc;
    }
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  for(int oy = ly; oy < 32; oy += CE_BLUR_TILE)
  {
    const int py = gy * 32 + oy;
    const int col = oy + radius;
    for(int ox = lx; ox < 32; ox += CE_BLUR_TILE)
    {
      const int px = gx * 32 + ox;
      if(px >= width || py >= height) continue;
      float acc = a0 * hbuf[col * 32 + ox];
      float wp = a0;
      float wc = a1 - b1 * a0;
      for(int d = 1; d <= radius; d++)
      {
        if(d > 1)
        {
          const float wn = -b1 * wc - b2 * wp;
          wp = wc;
          wc = wn;
        }
        acc += wc * (hbuf[(col - d) * 32 + ox] + hbuf[(col + d) * 32 + ox]);
      }
      out[mad24(py, width, px)] = acc;
    }
  }
}

__kernel void ce_blur_2c_2x2(global const float2 *in,
                             global float2 *out,
                             const int width,
                             const int height,
                             const int radius,
                             const float a0,
                             const float a1,
                             const float b1,
                             const float b2,
                             local float2 *tile,
                             local float2 *hbuf)
{
  const int lx = get_local_id(0);
  const int ly = get_local_id(1);
  const int tid = mad24(ly, CE_BLUR_TILE, lx);
  const int tile_w = 32 + 2 * radius;
  const int gx = (int)get_group_id(0);
  const int gy = (int)get_group_id(1);
  const int x0 = gx * 32 - radius;
  const int y0 = gy * 32 - radius;

  for(int i = tid; i < tile_w * tile_w; i += CE_BLUR_TILE * CE_BLUR_TILE)
  {
    const int tx = i % tile_w;
    const int ty = i / tile_w;
    const int px = clamp(x0 + tx, 0, width - 1);
    const int py = clamp(y0 + ty, 0, height - 1);
    tile[i] = in[mad24(py, width, px)];
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  for(int r = ly; r < tile_w; r += CE_BLUR_TILE)
  {
    for(int c = lx; c < 32; c += CE_BLUR_TILE)
    {
      const int base = r * tile_w + radius + c;
      float2 acc = a0 * tile[base];
      float wp = a0;
      float wc = a1 - b1 * a0;
      for(int d = 1; d <= radius; d++)
      {
        if(d > 1)
        {
          const float wn = -b1 * wc - b2 * wp;
          wp = wc;
          wc = wn;
        }
        acc += wc * (tile[base - d] + tile[base + d]);
      }
      hbuf[r * 32 + c] = acc;
    }
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  for(int oy = ly; oy < 32; oy += CE_BLUR_TILE)
  {
    const int py = gy * 32 + oy;
    const int col = oy + radius;
    for(int ox = lx; ox < 32; ox += CE_BLUR_TILE)
    {
      const int px = gx * 32 + ox;
      if(px >= width || py >= height) continue;
      float2 acc = a0 * hbuf[col * 32 + ox];
      float wp = a0;
      float wc = a1 - b1 * a0;
      for(int d = 1; d <= radius; d++)
      {
        if(d > 1)
        {
          const float wn = -b1 * wc - b2 * wp;
          wp = wc;
          wc = wn;
        }
        acc += wc * (hbuf[(col - d) * 32 + ox] + hbuf[(col + d) * 32 + ox]);
      }
      out[mad24(py, width, px)] = acc;
    }
  }
}

// apply_prefilter and process_data fused: the prefiltered UV is written back
// once and used directly for the UCS/HSB conversion and LUT lookups.
__kernel void process_data_prefilter(global float2 *uv,
                                     global float *saturation,
                                     global float *Lscharr,
                                     global float4 *a,
                                     global float2 *b,
                                     global float *weights,
                                     global float *LUT_saturation,
                                     global float *LUT_hue,
                                     global float *LUT_brightness,
                                     global float2 *corrections,
                                     global float *b_corrections,
                                     global float4 *pixout,
                                     const float sat_shift,
                                     const float white,
                                     const float gradient_amp,
                                     const int guiding,
                                     const int width,
                                     const int height)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(col >= width || row >= height) return;

  const int k = mad24(row, width, col);

  const float2 UV = uv[k];
  const float2 cv = (float2)(a[k].x * UV.x + a[k].y * UV.y + b[k].x,
                             a[k].z * UV.x + a[k].w * UV.y + b[k].y);
  const float satweight = _get_satweight(saturation[k] - sat_shift, weights);
  const float2 UVn = (float2)(dt_mix(UV.x, cv.x, satweight),
                              dt_mix(UV.y, cv.y, satweight));
  uv[k] = UVn;

  const float4 JCH = dt_UCS_LUV_to_JCH(Lscharr[k], white, UVn);
  const float4 HSB = dt_UCS_JCH_to_HSB(JCH);

  const float hue = HSB.x;
  const float sat = HSB.y;
  pixout[k].x = hue;
  pixout[k].y = sat;
  pixout[k].z = HSB.z;

  if(guiding)
  {
    const int kk = mad24(clamp(row, 1, height - 2), width, clamp(col, 1, width - 2));

    const float kscharr = fmax(0.0f, scharr_gradient(saturation, kk, width) - 0.02f);
    Lscharr[k] = gradient_amp * kscharr * kscharr;
  }

  if(JCH.y > NORM_MIN)
  {
    corrections[k].x = lookup_gamut(LUT_hue, hue);
    corrections[k].y = lookup_gamut(LUT_saturation, hue);
    b_corrections[k] = sat * (lookup_gamut(LUT_brightness, hue) - 1.0f);
  }
  else
  {
    corrections[k].x = 0.0f;
    corrections[k].y = 1.0f;
    b_corrections[k] = 0.0f;
  }
}

// apply_guided and write_output fused for the normal (non mask/visual) path:
// the guided saturation/brightness corrections stay in registers and are
// applied directly before the gamut mapping and RGB conversion.
__kernel void apply_guided_write_output(__write_only image2d_t dev_out,
                                        global float2 *uv,
                                        global float *saturation,
                                        global float *scharr,
                                        global float4 *a,
                                        global float2 *b,
                                        global float2 *corrections,
                                        global float *weights,
                                        const float sat_shift,
                                        const float bright_shift,
                                        global float4 *pixout,
                                        global float4 *mat,
                                        global float *gamut_LUT,
                                        const float white,
                                        const int width,
                                        const int height)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(col >= width || row >= height) return;

  const float4 M[3] = { mat[0], mat[1], mat[2] };
  const int k = mad24(row, width, col);

  const float2 UV = uv[k];
  const float2 CV = { a[k].x * UV.x + a[k].y * UV.y + b[k].x,
                      a[k].z * UV.x + a[k].w * UV.y + b[k].y };
  const float corr_y = 1.0f + (CV.x - 1.0f) * _get_satweight(saturation[k] - sat_shift, weights);
  const float gradient_weight = 1.0f - clipf(scharr[k]);
  const float bcorr = CV.y * gradient_weight * _get_satweight(saturation[k] - bright_shift, weights);

  float4 pout = pixout[k];
  pout.x += corrections[k].x;
  pout.y = fmax(0.0f, pout.y * (1.0f + SAT_EFFECT * (corr_y - 1.0f)));
  pout.z = fmax(0.0f, pout.z * (1.0f + BRIGHT_EFFECT * bcorr));

  pout.y = gamut_map_HSB(pout, gamut_LUT, white);
  const float4 XYZ_D65 = dt_UCS_HSB_to_XYZ(pout, white);
  const float4 rgb = matrix_dot(XYZ_D65, M);
  write_imagef(dev_out, (int2)(col, row), rgb);
}
