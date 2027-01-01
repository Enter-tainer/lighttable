/*
    This file is part of darktable,
    Copyright (C) 2020-2026 darktable developers.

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

#include "common.h"
#pragma OPENCL FP_CONTRACT OFF

/** Correct index into "half-width" cl_mem buffers if the buffer has an odd width
    is not a simple idx-full / 2!
*/

static inline int _half_idx(const int row, const int col, const int w)
{
  return mad24(row, (w + 1) / 2, col / 2);
}

// Populate cfa and rgb data by normalized input
__kernel void rcd_populate (__read_only image2d_t in, global float *cfa, global float *rgb0, global float *rgb1, global float *rgb2, const int w, const int height, const unsigned int filters, const float scale)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(col >= w || row >= height) return;
  const float val = scale * fmax(0.0f, Areadsingle(in, col, row));
  const int c0 = FC(row, 0, filters);
  const int c1 = FC(row, 1, filters);
  global float *p0 = (c0 == GREEN) ? rgb1 : (c0 == BLUE) ? rgb2 : rgb0;
  global float *p1 = (c1 == GREEN) ? rgb1 : (c1 == BLUE) ? rgb2 : rgb0;
  const int idx = mad24(row, w, col);
  cfa[idx] = p0[idx] = p1[idx] = val;
}

// Write back-normalized data in rgb channels to output
__kernel void rcd_write_output (__write_only image2d_t out, global float *rgb0, global float *rgb1, global float *rgb2, const int w, const int height, const float scale, const int border)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(!(col >= border && col < w - border && row >= border && row < height - border)) return;
  const int idx = mad24(row, w, col);

  write_imagef(out, (int2)(col, row), fmax(0.0f, (float4)(scale * rgb0[idx], scale * rgb1[idx], scale * rgb2[idx], 0.0f)));
}

#define eps 1e-5f              // Tolerance to avoid dividing by zero
#define epssq 1e-10f

static inline float rcd_vdiff_local(local const float *buf, const int stride)
{
  return fsquare(buf[-3 * stride] - buf[-stride] - buf[stride] + buf[3 * stride] - 3.0f *(buf[-2 * stride] + buf[2 * stride]) + 6.0f * buf[0]);
}

static inline float rcd_hdiff_local(local const float *buf)
{
  return fsquare(buf[-3] - buf[-1] - buf[1] + buf[3] - 3.0f *(buf[-2] + buf[2]) + 6.0f * buf[0]);
}

// Step 0 + 1.1 + 1.2: populate the raw planes and derive the directional
// discrimination locally from one raw tile, so we neither materialise two
// full-frame high-pass buffers nor read the raw image a second time in a
// separate populate pass.
// helpers and rcd_step_1 from ansel code @aurelienpierre
__kernel void rcd_step_1(__read_only image2d_t in, global float *cfa, global float *rgb0, global float *rgb1, global float *rgb2,
                         global float *VH_dir, const int w, const int height, const unsigned int filters, const float scale,
                         local float *buffer)
{
  const int xlsz = get_local_size(0);
  const int ylsz = get_local_size(1);
  const int xlid = get_local_id(0);
  const int ylid = get_local_id(1);
  const int xgid = get_group_id(0);
  const int ygid = get_group_id(1);
  const int l = mad24(ylid, xlsz, xlid);
  const int lsz = mul24(xlsz, ylsz);
  const int stride = xlsz + 8;
  const int maxbuf = mul24(stride, ylsz + 8);
  const int xul = mul24(xgid, xlsz) - 2;
  const int yul = mul24(ygid, ylsz) - 2;

  for(int n = 0; n <= maxbuf / lsz; n++)
  {
    const int bufidx = mad24(n, lsz, l);
    if(bufidx >= maxbuf) continue;
    const int xx = clamp(xul + bufidx % stride, 0, w - 1);
    const int yy = clamp(yul + bufidx / stride, 0, height - 1);
    buffer[bufidx] = scale * fmax(0.0f, Areadsingle(in, xx, yy));
  }

  barrier(CLK_LOCAL_MEM_FENCE);

  // write the normalized raw data of the tile owned by this work group
  const int own_col = get_global_id(0);
  const int own_row = get_global_id(1);
  if(own_col < w && own_row < height)
  {
    const float val = buffer[(ylid + 2) * stride + xlid + 2];
    const int idx = mad24(own_row, w, own_col);
    const int color = FC(own_row, own_col, filters);
    global float *p = (color == GREEN) ? rgb1 : (color == BLUE) ? rgb2 : rgb0;
    cfa[idx] = p[idx] = val;
  }

  const int col = 2 + get_global_id(0);
  const int row = 2 + get_global_id(1);
  if((row > height - 3) || (col > w - 3)) return;
  const int idx = mad24(row, w, col);
  local const float *buf = buffer + mad24(ylid + 4, stride, xlid + 4);

  const float V_Stat = fmax(epssq, rcd_vdiff_local(buf - stride, stride)
                                  + rcd_vdiff_local(buf, stride)
                                  + rcd_vdiff_local(buf + stride, stride));
  const float H_Stat = fmax(epssq, rcd_hdiff_local(buf - 1)
                                  + rcd_hdiff_local(buf)
                                  + rcd_hdiff_local(buf + 1));
  VH_dir[idx] = (row < 4 || row > height - 5 || col < 4 || col > w - 5)
                ? 0.0f : precise_div(V_Stat, V_Stat + H_Stat);
}

// see comments in cpu code
static inline float _cardinal_eps(const float grad)
{
  const float flat_end = eps + 1e-4f;
  const float edge_start = eps + 1e-3f;
  const float t = precise_div(grad - flat_end, edge_start - flat_end);
  const float u = t < 0.0f ? 0.0f : t > 1.0f ? 1.0f : t;
  return eps * (1.0f - u * u * (3.0f - 2.0f * u));
}

// Step 2 + 3: Low pass filter and green interpolation at blue and red CFA
// positions, tiled on the raw CFA in local memory so the low pass does not
// have to be written to and read back from global memory.
// Local layout (floats): cfa 24x40, lpf 20x18, VH_dir 18x34.
#define RCD_S3_CW 40
#define RCD_S3_CH 24
#define RCD_S3_LW 18
#define RCD_S3_LH 20
#define RCD_S3_VW 34
#define RCD_S3_VH 18

__kernel void rcd_step_3(global float *cfa, global float *rgb1, global float *VH_Dir, const int w, const int height, const unsigned int filters, local float *tile)
{
  local float *lcfa = tile;
  local float *llpf = lcfa + RCD_S3_CW * RCD_S3_CH;
  local float *lvh  = llpf + RCD_S3_LW * RCD_S3_LH;

  const int lx = get_local_id(0);
  const int ly = get_local_id(1);
  const int lid = mad24(ly, 16, lx);
  const int h0 = get_group_id(0) * 16;
  const int r0 = 4 + get_group_id(1) * 16;

  // raw CFA window around the output tile
  for(int t = lid; t < RCD_S3_CW * RCD_S3_CH; t += 256)
  {
    const int ry = t / RCD_S3_CW;
    const int rx = t - ry * RCD_S3_CW;
    const int gy = clamp(r0 - 4 + ry, 0, height - 1);
    const int gx = clamp(2 * h0 + rx, 0, w - 1);
    lcfa[t] = cfa[mad24(gy, w, gx)];
  }
  // directional field window
  for(int t = lid; t < RCD_S3_VW * RCD_S3_VH; t += 256)
  {
    const int ry = t / RCD_S3_VW;
    const int rx = t - ry * RCD_S3_VW;
    const int gy = clamp(r0 - 1 + ry, 0, height - 1);
    const int gx = clamp(2 * h0 + 3 + rx, 0, w - 1);
    lvh[t] = VH_Dir[mad24(gy, w, gx)];
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  // step 2: low pass filter at the non-green positions
  for(int t = lid; t < RCD_S3_LW * RCD_S3_LH; t += 256)
  {
    const int lr = t / RCD_S3_LW;
    const int lc = t - lr * RCD_S3_LW;
    const int row = r0 - 2 + lr;
    const int p = FC(row, 0, filters) & 1;
    const int idx = (lr + 2) * RCD_S3_CW + 2 * lc + 2 + p;
    llpf[t] = lcfa[idx]
      + 0.5f * (lcfa[idx - RCD_S3_CW    ] + lcfa[idx + RCD_S3_CW    ] + lcfa[idx          - 1] + lcfa[idx          + 1])
      + 0.25f * (lcfa[idx - RCD_S3_CW - 1] + lcfa[idx - RCD_S3_CW + 1] + lcfa[idx + RCD_S3_CW - 1] + lcfa[idx + RCD_S3_CW + 1]);
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  const int row = 4 + get_global_id(1);
  const int h = get_global_id(0);
  const int p = FC(row, 0, filters) & 1;
  const int col = 4 + p + 2 * h;
  if((col > w - 5) || (row > height - 5)) return;
  const int idx = mad24(row, w, col);

  // step 3: green at red and blue positions
  const int vrow = ly + 1;
  const int vcol = 1 + p + 2 * lx;
  const float VH_Central_Value   = lvh[vrow * RCD_S3_VW + vcol];
  const float VH_Neighbourhood_Value = 0.25f * (lvh[(vrow - 1) * RCD_S3_VW + vcol - 1] + lvh[(vrow - 1) * RCD_S3_VW + vcol + 1]
                                               + lvh[(vrow + 1) * RCD_S3_VW + vcol - 1] + lvh[(vrow + 1) * RCD_S3_VW + vcol + 1]);
  const float VH_Disc = (fabs(0.5f - VH_Central_Value) < fabs(0.5f - VH_Neighbourhood_Value)) ? VH_Neighbourhood_Value : VH_Central_Value;

  const int cidx = (ly + 4) * RCD_S3_CW + 4 + p + 2 * lx;
  const float cfai = lcfa[cidx];
  // Cardinal gradients
  const float N_Grad = eps + fabs(lcfa[cidx - RCD_S3_CW] - lcfa[cidx + RCD_S3_CW]) + fabs(cfai - lcfa[cidx - 2 * RCD_S3_CW]) + fabs(lcfa[cidx - RCD_S3_CW] - lcfa[cidx - 3 * RCD_S3_CW]) + fabs(lcfa[cidx - 2 * RCD_S3_CW] - lcfa[cidx - 4 * RCD_S3_CW]);
  const float S_Grad = eps + fabs(lcfa[cidx + RCD_S3_CW] - lcfa[cidx - RCD_S3_CW]) + fabs(cfai - lcfa[cidx + 2 * RCD_S3_CW]) + fabs(lcfa[cidx + RCD_S3_CW] - lcfa[cidx + 3 * RCD_S3_CW]) + fabs(lcfa[cidx + 2 * RCD_S3_CW] - lcfa[cidx + 4 * RCD_S3_CW]);
  const float W_Grad = eps + fabs(lcfa[cidx - 1] - lcfa[cidx + 1]) + fabs(cfai - lcfa[cidx - 2]) + fabs(lcfa[cidx - 1] - lcfa[cidx - 3]) + fabs(lcfa[cidx - 2] - lcfa[cidx - 4]);
  const float E_Grad = eps + fabs(lcfa[cidx + 1] - lcfa[cidx - 1]) + fabs(cfai - lcfa[cidx + 2]) + fabs(lcfa[cidx + 1] - lcfa[cidx + 3]) + fabs(lcfa[cidx + 2] - lcfa[cidx + 4]);

  const int lidx = (ly + 2) * RCD_S3_LW + lx + 1;
  const float lfpi = llpf[lidx];
  // Cardinal pixel estimations
  const float cardinal_eps = _cardinal_eps(fmax(fmax(fmax(N_Grad, S_Grad), W_Grad), E_Grad));
  const float N_Est = precise_div(lcfa[cidx - RCD_S3_CW] * (lfpi + lfpi + cardinal_eps), eps + lfpi + llpf[lidx - 2 * RCD_S3_LW]);
  const float S_Est = precise_div(lcfa[cidx + RCD_S3_CW] * (lfpi + lfpi + cardinal_eps), eps + lfpi + llpf[lidx + 2 * RCD_S3_LW]);
  const float W_Est = precise_div(lcfa[cidx - 1] * (lfpi + lfpi + cardinal_eps), eps + lfpi + llpf[lidx - 1]);
  const float E_Est = precise_div(lcfa[cidx + 1] * (lfpi + lfpi + cardinal_eps), eps + lfpi + llpf[lidx + 1]);

  // Vertical and horizontal estimations
  const float V_Est = precise_div(S_Grad * N_Est + N_Grad * S_Est, N_Grad + S_Grad);
  const float H_Est = precise_div(W_Grad * E_Est + E_Grad * W_Est, E_Grad + W_Grad);

  // G@B and G@R interpolation
  rgb1[idx] = dt_mix(V_Est, H_Est, clipf(VH_Disc));
}
#undef RCD_S3_CW
#undef RCD_S3_CH
#undef RCD_S3_LW
#undef RCD_S3_LH
#undef RCD_S3_VW
#undef RCD_S3_VH

// Step 4.0 + 4.1: diagonals color difference high pass filter and local
// discrimination strength, tiled on the raw CFA in local memory so the
// p_diff/q_diff planes are not materialised in global memory.
// Local layout (floats): cfa 24x41, p_diff 18x18, q_diff 18x18.
#define RCD_S41_CW 41
#define RCD_S41_CH 24
#define RCD_S41_PW 18
#define RCD_S41_PH 18

__kernel void rcd_step_4_1(global float *cfa, global float *PQ_dir, const int w, const int height, const unsigned int filters, local float *tile)
{
  local float *lcfa = tile;
  local float *lp = lcfa + RCD_S41_CW * RCD_S41_CH;
  local float *lq = lp + RCD_S41_PW * RCD_S41_PH;

  const int lx = get_local_id(0);
  const int ly = get_local_id(1);
  const int lid = mad24(ly, 16, lx);
  const int j0 = get_group_id(0) * 16;
  const int r0 = get_group_id(1) * 16;
  const int c0 = 2 * j0 - 4;

  for(int t = lid; t < RCD_S41_CW * RCD_S41_CH; t += 256)
  {
    const int ry = t / RCD_S41_CW;
    const int rx = t - ry * RCD_S41_CW;
    const int gy = clamp(r0 - 4 + ry, 0, height - 1);
    const int gx = clamp(c0 + rx, 0, w - 1);
    lcfa[t] = cfa[mad24(gy, w, gx)];
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  for(int t = lid; t < RCD_S41_PW * RCD_S41_PH; t += 256)
  {
    const int er = t / RCD_S41_PW;
    const int ec = t - er * RCD_S41_PW;
    const int idx = (er + 3) * RCD_S41_CW + 2 * ec + 3;
    const int w2 = 2 * RCD_S41_CW;
    const int w3 = 3 * RCD_S41_CW;
    lp[t] = fsquare((lcfa[idx - w3 - 3] - lcfa[idx - RCD_S41_CW - 1] - lcfa[idx + RCD_S41_CW + 1] + lcfa[idx + w3 + 3]) - 3.0f * (lcfa[idx - w2 - 2] + lcfa[idx + w2 + 2]) + 6.0f * lcfa[idx]);
    lq[t] = fsquare((lcfa[idx - w3 + 3] - lcfa[idx - RCD_S41_CW + 1] - lcfa[idx + RCD_S41_CW - 1] + lcfa[idx + w3 - 3]) - 3.0f * (lcfa[idx - w2 + 2] + lcfa[idx + w2 - 2]) + 6.0f * lcfa[idx]);
  }
  barrier(CLK_LOCAL_MEM_FENCE);

  const int j = get_global_id(0);
  const int row = get_global_id(1);
  const int hw = (w + 1) / 2;
  if(row >= 4 && row <= height - 5 && j >= 1 && j <= hw - 3)
  {
    const int p = FC(row, 0, filters) & 1;
    const int jm = lx + p;
    const int j0l = lx + 1;
    const float P_Stat = fmax(epssq, lp[ly * RCD_S41_PW + jm] + lp[(ly + 1) * RCD_S41_PW + j0l] + lp[(ly + 2) * RCD_S41_PW + jm + 1]);
    const float Q_Stat = fmax(epssq, lq[ly * RCD_S41_PW + jm + 1] + lq[(ly + 1) * RCD_S41_PW + j0l] + lq[(ly + 2) * RCD_S41_PW + jm]);
    PQ_dir[mad24(row, hw, j)] = precise_div(P_Stat, P_Stat + Q_Stat);
  }
}
#undef RCD_S41_CW
#undef RCD_S41_CH
#undef RCD_S41_PW
#undef RCD_S41_PH

// Step 4.2: Populate the red and blue channels at blue and red CFA positions
__kernel void rcd_step_4_2(global float *PQ_dir, global float *rgb0, global float *rgb1, global float *rgb2, const int w, const int height, const unsigned int filters)
{
  const int row = 4 + get_global_id(1);
  const int col = 4 + (FC(row, 0, filters) & 1) + 2 * get_global_id(0);
  if((col > w - 5) || (row > height - 5)) return;

  const int color = 2 - FC(row, col, filters);

  global float *rgbc = rgb0;
  if(color == GREEN) rgbc = rgb1;
  else if(color == BLUE) rgbc = rgb2;

  const int idx = mad24(row, w, col);
  const int pqidx = _half_idx(row, col, w);
  const int pqidx2 = _half_idx(row - 1, col - 1, w);
  const int pqidx3 = _half_idx(row + 1, col - 1, w);
  const int w2 = 2 * w;
  const int w3 = 3 * w;

  const float PQ_Central_Value   = PQ_dir[pqidx];
  const float PQ_Neighbourhood_Value = 0.25f * (PQ_dir[pqidx2] + PQ_dir[pqidx2 + 1] + PQ_dir[pqidx3] + PQ_dir[pqidx3 + 1]);
  const float PQ_Disc = (fabs(0.5f - PQ_Central_Value) < fabs(0.5f - PQ_Neighbourhood_Value)) ? PQ_Neighbourhood_Value : PQ_Central_Value;

  const float NW_Grad = eps + fabs(rgbc[idx - w - 1] - rgbc[idx + w + 1]) + fabs(rgbc[idx - w - 1] - rgbc[idx - w3 - 3]) + fabs(rgb1[idx] - rgb1[idx - w2 - 2]);
  const float NE_Grad = eps + fabs(rgbc[idx - w + 1] - rgbc[idx + w - 1]) + fabs(rgbc[idx - w + 1] - rgbc[idx - w3 + 3]) + fabs(rgb1[idx] - rgb1[idx - w2 + 2]);
  const float SW_Grad = eps + fabs(rgbc[idx - w + 1] - rgbc[idx + w - 1]) + fabs(rgbc[idx + w - 1] - rgbc[idx + w3 - 3]) + fabs(rgb1[idx] - rgb1[idx + w2 - 2]);
  const float SE_Grad = eps + fabs(rgbc[idx - w - 1] - rgbc[idx + w + 1]) + fabs(rgbc[idx + w + 1] - rgbc[idx + w3 + 3]) + fabs(rgb1[idx] - rgb1[idx + w2 + 2]);

  const float NW_Est = rgbc[idx - w - 1] - rgb1[idx - w - 1];
  const float NE_Est = rgbc[idx - w + 1] - rgb1[idx - w + 1];
  const float SW_Est = rgbc[idx + w - 1] - rgb1[idx + w - 1];
  const float SE_Est = rgbc[idx + w + 1] - rgb1[idx + w + 1];

  const float P_Est = precise_div(NW_Grad * SE_Est + SE_Grad * NW_Est, NW_Grad + SE_Grad);
  const float Q_Est = precise_div(NE_Grad * SW_Est + SW_Grad * NE_Est, NE_Grad + SW_Grad);

  rgbc[idx]= rgb1[idx] + dt_mix(P_Est, Q_Est, clipf(PQ_Disc));
}

// Step 4.3: Populate the red and blue channels at green CFA positions
__kernel void rcd_step_4_3(global float *VH_dir, global float *rgb0, global float *rgb1, global float *rgb2, const int w, const int height, const unsigned int filters)
{
  const int row = 4 + get_global_id(1);
  const int col = 4 + (FC(row, 1, filters) & 1) + 2 * get_global_id(0);
  if((col > w - 5) || (row > height - 5)) return;

  const int idx = mad24(row, w, col);
  const int w2 = 2 * w;
  const int w3 = 3 * w;

  // Refined vertical and horizontal local discrimination
  const float VH_Central_Value   = VH_dir[idx];
  const float VH_Neighbourhood_Value = 0.25f * (VH_dir[idx - w - 1] + VH_dir[idx - w + 1] + VH_dir[idx + w - 1] + VH_dir[idx + w + 1]);
  const float VH_Disc = (fabs(0.5f - VH_Central_Value) < fabs(0.5f - VH_Neighbourhood_Value)) ? VH_Neighbourhood_Value : VH_Central_Value;

  const float rgbi1 = rgb1[idx];
  const float N1 = eps + fabs(rgbi1 - rgb1[idx - w2]);
  const float S1 = eps + fabs(rgbi1 - rgb1[idx + w2]);
  const float W1 = eps + fabs(rgbi1 - rgb1[idx -  2]);
  const float E1 = eps + fabs(rgbi1 - rgb1[idx +  2]);

  const float rgb1mw1 = rgb1[idx - w];
  const float rgb1pw1 = rgb1[idx + w];
  const float rgb1m1 =  rgb1[idx - 1];
  const float rgb1p1 =  rgb1[idx + 1];


  for(int c = 0; c <= 2; c += 2)
  {
    global float *rgbc = (c == RED) ? rgb0 : rgb2;

    const float SNabs = fabs(rgbc[idx - w] - rgbc[idx + w]);
    const float EWabs = fabs(rgbc[idx - 1] - rgbc[idx + 1]);

    // Cardinal gradients
    const float N_Grad = N1 + SNabs + fabs(rgbc[idx - w] - rgbc[idx - w3]);
    const float S_Grad = S1 + SNabs + fabs(rgbc[idx + w] - rgbc[idx + w3]);
    const float W_Grad = W1 + EWabs + fabs(rgbc[idx - 1] - rgbc[idx -  3]);
    const float E_Grad = E1 + EWabs + fabs(rgbc[idx + 1] - rgbc[idx +  3]);

    // Cardinal colour differences
    const float N_Est = rgbc[idx - w] - rgb1mw1;
    const float S_Est = rgbc[idx + w] - rgb1pw1;
    const float W_Est = rgbc[idx - 1] - rgb1m1;
    const float E_Est = rgbc[idx + 1] - rgb1p1;

    // Vertical and horizontal estimations
    const float V_Est = precise_div(N_Grad * S_Est + S_Grad * N_Est, N_Grad + S_Grad);
    const float H_Est = precise_div(E_Grad * W_Est + W_Grad * E_Est, E_Grad + W_Grad);

    // R@G and B@G interpolation
    rgbc[idx] = rgb1[idx] + dt_mix(V_Est, H_Est, clipf(VH_Disc));
  }
}

#undef eps
#undef epssq

// Some demosaicers only consume a narrow border from PPG; interpolate the
// three outermost photosites over a compact index of border pixels instead
// of launching one work item per image pixel that mostly returns at once.
__kernel void border_interpolate_rcd(read_only image2d_t in, write_only image2d_t out, const int width, const int height, const unsigned int filters)
{
  const int t = get_global_id(0);
  const int count = 6 * width + 6 * (height - 6);
  if(t >= count) return;

  int x, y;
  if(t < 3 * width)
  {
    y = t / width;
    x = t - y * width;
  }
  else if(t < 6 * width)
  {
    const int u = t - 3 * width;
    y = height - 3 + u / width;
    x = u % width;
  }
  else
  {
    const int u = t - 6 * width;
    const int row = u / 6;
    const int side = u - row * 6;
    y = 3 + row;
    x = (side < 3) ? side : width - 3 + (side - 3);
  }

  float4 o = (float4)(0.0f);
  float sum[4] = { 0.0f };
  int countpx[4] = { 0 };

  for(int j = y - 1; j <= y + 1; j++) for(int i = x - 1; i <= x + 1; i++)
  {
    if(j >= 0 && i >= 0 && j < height && i < width)
    {
      const int f = FC(j, i, filters);
      sum[f] += Areadsingle(in, i, j);
      countpx[f]++;
    }
  }

  const float v = fmax(0.0f, Areadsingle(in, x, y));
  o.x = countpx[0] > 0 ? fp32_div(sum[0], (float)countpx[0]) : v;
  o.y = countpx[1] + countpx[3] > 0 ? fp32_div(sum[1] + sum[3], (float)(countpx[1] + countpx[3])) : v;
  o.z = countpx[2] > 0 ? fp32_div(sum[2], (float)countpx[2]) : v;

  const int f = FC(y, x, filters);

  if     (f == 0) o.x = v;
  else if(f == 1) o.y = v;
  else if(f == 2) o.z = v;
  else            o.y = v;

  write_imagef(out, (int2)(x, y), fmax(0.0f, o));
}

__kernel void write_blended_dual(__read_only image2d_t high,
                                 __read_only image2d_t low,
                                 __write_only image2d_t out,
                                 const int w,
                                 const int height,
                                 global float *mask,
                                 const int showmask)
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if((col >= w) || (row >= height)) return;

  const float4 high_val = Areadpixel(high, col, row);
  const float4 low_val = Areadpixel(low, col, row);
  const float blender = clipf(mask[mad24(row, w, col)]);
  float4 data = dt_mix4(low_val, high_val, blender);
  data.w = showmask ? blender : 0.0f;
  write_imagef(out, (int2)(col, row), data);
}


kernel void demosaic_box3(read_only image2d_t in,
                          write_only image2d_t out,
                          const int width,
                          const int height,
                          const unsigned int filters,
                          global const unsigned char (*const xtrans)[6])
{
  const int col = get_global_id(0);
  const int row = get_global_id(1);
  if(col >= width || row >= height) return;
  float sum[3] = { 0.0f, 0.0f, 0.0f };
  float cnt[3] = { 0.0f, 0.0f, 0.0f };
  for(int y = row-1; y < row+2; y++)
  {
    for(int x = col-1; x < col+2; x++)
    {
      if(x >= 0 && y >= 0 && x < width && y < height)
      {
        const int color = fcol(y, x, filters, xtrans);
        sum[color] += fmax(0.0f, Areadsingle(in, x, y));
        cnt[color] += 1.0f;
      }
    }
  }
  const float4 rgb = { fp32_div(sum[0], fmax(1.0f, cnt[0])), fp32_div(sum[1], fmax(1.0f, cnt[1])), fp32_div(sum[2], fmax(1.0f, cnt[2])), 0.0f};
  write_imagef(out, (int2)(col, row), rgb);
}

